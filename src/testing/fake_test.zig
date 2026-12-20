//! The fake backend's own rules, as the scheduler's tests rely on them.
const std = @import("std");
const Fake = @import("Fake.zig");
const op = @import("../backend.zig").op;
const clock = @import("../clock.zig");

test "an idle fake refuses by name what it would never complete, unless it parks, and a seeded one takes all" {
    var virtual: clock.Virtual = .{};
    var seeded = Fake.init(std.testing.allocator, .{ .seeded = .{ .seed = 1, .virtual = &virtual } });
    defer seeded.deinit();
    var idle = Fake.init(std.testing.allocator, .idle);
    defer idle.deinit();
    const connect: op.Kind = .{ .connect = undefined };
    const read: op.Kind = .{ .io = .{ .net_read = undefined } };
    try std.testing.expectEqualStrings("connect", idle.refuses(connect).?);
    try std.testing.expectEqualStrings("net_read", idle.refuses(read).?);
    idle.parks = true;
    try std.testing.expectEqual(@as(?[]const u8, null), idle.refuses(connect));
    try std.testing.expectEqual(@as(?[]const u8, null), seeded.refuses(connect));
}
