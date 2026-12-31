//! A connected pair of Unix sockets and a place for one's path, for a test.
const builtin = @import("builtin");
const std = @import("std");
const testing = std.testing;
const net = std.Io.net;
const reactor = @import("../reactor.zig");

const is_windows = builtin.target.os.tag == .windows;

/// The path of `name` in the test's `tmp`, short enough for a socket's
/// address. The caller's to free.
pub fn path(tmp: *testing.TmpDir, name: []const u8) ![]u8 {
    const gpa = testing.allocator;
    if (!is_windows) return gpa.print(".zig-cache/tmp/{s}/{s}", .{ &tmp.sub_path, name });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(root);
    std.mem.replaceScalar(u8, root, '\\', '/');
    return gpa.print("{s}/{s}", .{ root, name });
}

/// A connected Unix pair, the accepted end first, neither bound to a port.
/// Made on a thread of std's `Io`, for a caller that is a runtime's task: std
/// holds each path in buffers of 32 Ki UTF-16 units on Windows, several to a
/// call, and makes a directory, resolves it and listens here.
pub fn pair() ![2]net.Stream {
    var making = try testing.io.concurrent(make, .{});
    return making.await(testing.io);
}

fn make() anyerror![2]net.Stream {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const at = try path(&tmp, "s");
    defer testing.allocator.free(at);
    const address = try net.UnixAddress.init(at);
    // Windows opens std's Unix listener only in a process that has made a
    // Unix socket through Winsock, as this refused connect does.
    if (is_windows) if (reactor.net.connectUnix(io, &address)) |made| {
        var stream = made;
        stream.deinit(io);
        return error.TestUnexpectedResult;
    } else |_| {}; // nothing listens yet: refused, by whichever name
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
