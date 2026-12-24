//! The readiness backend's descriptor table.
const builtin = @import("builtin");
const std = @import("std");
const testing = std.testing;
const posix = std.posix;

const closes = @import("closes.zig");
const records = @import("records.zig");

test "records are found, freed and found again across a full table" {
    // Descriptors are handles there, and no readiness backend runs.
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;
    const W = struct {
        const Self = @This();
        prev: ?*Self = null,
        next: ?*Self = null,
    };
    var t = try records.Records(W).init(testing.allocator, 16);
    defer t.deinit(testing.allocator);
    var indices: [16]u32 = undefined;
    for (&indices, 0..) |*index, fd| index.* = t.insert(@intCast(fd * 7)).?;
    try testing.expectEqual(@as(?u32, null), t.insert(1000));
    for (indices, 0..) |index, fd| try testing.expectEqual(@as(?u32, index), t.find(@intCast(fd * 7)));
    for (indices, 0..) |index, fd| if (fd % 2 == 0) t.remove(index);
    for (indices, 0..) |index, fd| {
        const found = t.find(@intCast(fd * 7));
        if (fd % 2 == 0) try testing.expectEqual(@as(?u32, null), found) else try testing.expectEqual(@as(?u32, index), found);
    }
    const again = t.insert(14).?;
    try testing.expect(t.at(again).generation > 1);
    try testing.expectEqual(@as(?u32, again), t.find(14));
}

test "a table with far more room than it uses finds every descriptor as it fills and empties" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;
    const W = struct {
        const Self = @This();
        prev: ?*Self = null,
        next: ?*Self = null,
    };
    var t = try records.Records(W).init(testing.allocator, 1 << 20);
    defer t.deinit(testing.allocator);
    try testing.expectEqual(@as(?u32, null), t.idleOne());
    // Descriptors come and go as the slots in use double several times.
    const n = 1000;
    var indices: [n]u32 = undefined;
    for (&indices, 0..) |*index, fd| {
        index.* = t.insert(@intCast(fd)).?;
        if (fd % 3 == 2) t.remove(indices[fd - 1]);
    }
    for (indices, 0..) |index, fd| {
        const kept = fd % 3 != 1;
        try testing.expectEqual(@as(?u32, if (kept) index else null), t.find(@intCast(fd)));
    }
    try testing.expect(t.used < n);
    try testing.expect(t.at(t.idleOne().?).in_use);
}

test "a descriptor's close moves its own epoch and no other's, however far apart their numbers" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;
    // Numbers this process does not have open, whose low bits agree.
    const low = 40_000;
    const numbers = [_]posix.fd_t{ low, low + 4096, low + closes.chunk_len, low + 16 * closes.chunk_len, std.math.maxInt(posix.fd_t) - (closes.chunk_len - 1) + low };
    // Nothing is kept of a number no loop has registered.
    closes.bump(numbers[4]);
    try testing.expectEqual(closes.Epoch.fromRaw(0), closes.epoch(numbers[4]));
    var before: [numbers.len]closes.Epoch = undefined;
    for (numbers, &before) |fd, *epoch| {
        try closes.reserve(fd);
        epoch.* = closes.epoch(fd);
    }
    for (numbers, 0..) |closed, i| {
        closes.bump(closed);
        try testing.expect(closes.epoch(closed) != before[i]);
        before[i] = closes.epoch(closed);
        for (numbers, before) |fd, epoch| try testing.expectEqual(epoch, closes.epoch(fd));
    }
    // A number no descriptor has: nothing to keep.
    try closes.reserve(-1);
    closes.bump(-1);
    try testing.expectEqual(closes.Epoch.fromRaw(0), closes.epoch(-1));
}
