//! A real fault in a child, never a caught language panic in the parent.
const builtin = @import("builtin");
const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const Again = @import("Again.zig");
const Runtime = @import("../Runtime.zig");

noinline fn recurse(depth: usize) usize {
    var frame: [2048]u8 = undefined;
    const bytes: *volatile [2048]u8 = &frame;
    for (0..frame.len) |i| bytes[i] = @truncate(depth + i);
    if (depth == 0) return bytes[0];
    return recurse(depth - 1) + bytes[17];
}
fn overflow() usize {
    return recurse(256);
}

const name = "R1 guard overflow terminates the isolated child";
const variable = "REACTOR_OVERFLOW_CHILD";
test "R1 guard overflow terminates the isolated child" {
    if (builtin.sanitize_thread) return error.SkipZigTest;
    if (try Again.is(variable)) {
        if (builtin.target.os.tag != .windows) {
            const action: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
            std.posix.sigaction(.SEGV, &action, null);
            std.posix.sigaction(.BUS, &action, null);
        }
        var r: Runtime = undefined;
        try r.init(testing.allocator, .{ .workers = 0, .stack_size = .fromRaw(64 << 10), .max_tasks = 2, .offload = .none });
        defer r.deinit();
        var future = try r.io().concurrent(overflow, .{});
        var buffer: [32]u8 = undefined;
        var out = Io.File.stdout().writerStreaming(testing.io, &buffer);
        try out.interface.writeAll("overflow armed\n");
        try out.interface.flush();
        _ = future.await(r.io());
        return error.GuardDidNotFault;
    }
    var again: Again = try .init(name, variable);
    defer again.deinit();
    var child = try std.process.spawn(testing.io, .{ .argv = &.{again.path}, .environ_map = &again.environ, .stdin = .ignore, .stdout = .pipe, .stderr = .ignore });
    errdefer child.kill(testing.io);
    var read_buffer: [256]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(testing.io, &read_buffer);
    try testing.expectEqualStrings("overflow armed", try reader.interface.takeDelimiterExclusive('\n'));
    const term = try child.wait(testing.io);
    if (builtin.target.os.tag == .windows) {
        try testing.expect(term == .exited and (term.exited == 5 or term.exited == 253));
    } else {
        try testing.expect(term == .signal and (term.signal == .SEGV or term.signal == .BUS));
    }
}
