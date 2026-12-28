//! One test of this binary run again in a process of its own, for what ends
//! the process it happens in. The test asks `is` which of the two it is.
const builtin = @import("builtin");
const std = @import("std");
const testing = std.testing;
const order = @import("preflight_order");

const Again = @This();

path: [:0]u8,
environ: std.process.Environ.Map,

/// Whether this is the process started for the test that names `variable`.
pub fn is(variable: []const u8) !bool {
    return testing.environ.contains(testing.allocator, variable);
}

/// The command and the environment that run the test whose name ends in
/// `name`, and no other, with `variable` set. It is preflight's own
/// assignment of a shard, so the child is the same binary.
pub fn init(name: []const u8, variable: []const u8) !Again {
    const gpa = testing.allocator;
    const path = try std.process.executablePathAlloc(testing.io, gpa);
    errdefer gpa.free(path);
    var environ = try testing.environ.createMap(gpa);
    errdefer environ.deinit();
    try environ.put(variable, "1");
    const names = try gpa.alloc([]const u8, builtin.test_functions.len);
    defer gpa.free(names);
    var target: ?usize = null;
    for (builtin.test_functions, names, 0..) |test_fn, *slot, i| {
        slot.* = test_fn.name;
        if (std.mem.endsWith(u8, test_fn.name, name)) target = i;
    }
    const wanted = target orelse return error.NoSuchTest;
    const selected = for (0..names.len) |i| {
        const indices = try order.assign(gpa, names, .{ .index = i, .count = names.len });
        defer gpa.free(indices);
        if (std.mem.findScalar(usize, indices, wanted) != null) break i;
    } else return error.TestNotAssigned;
    var buffer: [64]u8 = undefined;
    try environ.put("PREFLIGHT_SHARD", try std.mem.print(&buffer, "{d}/{d}", .{ selected + 1, names.len }));
    return .{ .path = path, .environ = environ };
}

pub fn deinit(again: *Again) void {
    testing.allocator.free(again.path);
    again.environ.deinit();
    again.* = undefined;
}
