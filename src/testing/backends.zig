//! One test on every `Io` the system has: std's `Io.Threaded`, and a task of
//! a runtime of each backend.
const builtin = @import("builtin");
const std = @import("std");
const testing = std.testing;
const reactor = @import("../reactor.zig");

const all: []const reactor.Runtime.Backend = switch (builtin.target.os.tag) {
    .linux => &.{ .io_uring, .epoll },
    .windows => &.{.iocp},
    else => &.{.kqueue},
};

/// Runs `check` on each; a backend this machine has not is passed over.
pub fn onEach(comptime check: fn (std.Io) anyerror!void) !void {
    try check(testing.io);
    try onRuntimes(check);
}

/// Runs `check` on the runtimes alone.
pub fn onRuntimes(comptime check: fn (std.Io) anyerror!void) !void {
    for (all) |backend| {
        var runtime: reactor.Runtime = undefined;
        // The default stack: on Windows a stack trace, printed where a check
        // meets an unexpected status, ends the program on a smaller one.
        runtime.init(testing.allocator, .{ .max_tasks = 64, .offload = .none, .backend = backend }) catch |err| switch (err) {
            error.BackendUnavailable => continue,
            else => return err,
        };
        defer runtime.deinit();
        var task = try runtime.io().concurrent(check, .{runtime.io()});
        try task.await(runtime.io());
    }
}
