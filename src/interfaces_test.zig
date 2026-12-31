//! The machine's own interfaces, held against what else says of them.
const builtin = @import("builtin");
const std = @import("std");
const testing = std.testing;
const Io = std.Io;

const reactor = @import("reactor.zig");
const net = reactor.net;
const Runtime = reactor.Runtime;
const Scheduler = @import("Scheduler.zig");

/// The loopback interface with its address, each number the name's own, and
/// an address of the link alone naming its interface once, beside its bytes.
fn check(io: Io) !void {
    var list = try net.interfaces(io, testing.allocator);
    defer list.deinit(testing.allocator);
    var loopback = false;
    for (list.items) |*each| {
        try testing.expect(each.name.len > 0);
        if (builtin.target.os.tag != .windows) {
            const name: Io.net.Interface.Name = try .fromSlice(each.name);
            try testing.expectEqual(each.interface, try name.resolve(io));
        }
        for (each.addresses) |*at| switch (at.address) {
            .ip4 => |ip| {
                try testing.expect(at.prefix <= 32);
                if (each.loopback and std.mem.eql(u8, &ip.bytes, &.{ 127, 0, 0, 1 })) {
                    try testing.expectEqual(8, at.prefix);
                    try testing.expect(each.up);
                    loopback = true;
                }
            },
            .ip6 => |ip| {
                try testing.expect(at.prefix <= 128);
                const of_link = ip.bytes[0] == 0xfe and ip.bytes[1] & 0xc0 == 0x80;
                try testing.expectEqual(if (of_link) each.interface.index else 0, ip.interface.index);
                if (of_link) try testing.expectEqual([2]u8{ 0, 0 }, ip.bytes[2..4].*);
            },
        };
    }
    try testing.expect(loopback);
}

test "the machine's interfaces are listed on Threaded and on a runtime" {
    try check(testing.io);
    if (!Scheduler.supported) return;
    var r: Runtime = undefined;
    r.init(testing.allocator, .{ .workers = 1, .max_tasks = 8 }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => |e| return e,
    };
    defer r.deinit();
    const io = r.io();
    try check(io);
    var task = try io.concurrent(asTask, .{io});
    try task.await(io);
}

fn asTask(io: Io) anyerror!void {
    return check(io);
}

fn listed(gpa: std.mem.Allocator) !void {
    var list = try net.interfaces(testing.io, gpa);
    list.deinit(gpa);
}

test "a list that finds no memory leaves none behind" {
    try testing.checkAllAllocationFailures(testing.allocator, listed, .{});
}
