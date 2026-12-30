//! Datagrams by path, on std's `Io.Threaded` and on a runtime of each
//! backend: whole and in order, the sender's path, control data, what does not
//! fit, what is refused, and a receive ended by a cancel and by its time.
const builtin = @import("builtin");
const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const UnixAddress = Io.net.UnixAddress;

const reactor = @import("reactor.zig");
const net = reactor.net;
const backends = @import("testing/backends.zig");
const control = @import("testing/control.zig");
const unix_sockets = @import("testing/unix.zig");

const os = builtin.target.os.tag;

const soon: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };

/// A socket at a path of its own, both gone after the test.
const Bound = struct {
    tmp: testing.TmpDir,
    path: []u8,
    socket: net.OwnedUnixDatagrams,

    fn init(io: Io) !Bound {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const path = try unix_sockets.path(&tmp, "d");
        errdefer testing.allocator.free(path);
        return .{ .tmp = tmp, .path = path, .socket = try net.bindUnixDatagrams(io, &.{ .path = path }) };
    }

    fn deinit(b: *Bound, io: Io) void {
        b.socket.deinit(io);
        testing.allocator.free(b.path);
        b.tmp.cleanup();
    }

    fn address(b: *const Bound) UnixAddress {
        return .{ .path = b.path };
    }
};

fn answersByPath(io: Io) anyerror!void {
    var a: Bound = try .init(io);
    defer a.deinit(io);
    var b: Bound = try .init(io);
    defer b.deinit(io);
    var buffer: [16]u8 = undefined;
    // Kept apart, the empty one too, in the order sent.
    for ([_][]const u8{ "first", "", "third" }) |text| try a.socket.borrow().send(io, &b.address(), text, &.{});
    for ([_][]const u8{ "first", "", "third" }) |text| {
        const got = try b.socket.borrow().receive(io, &buffer, &.{}, soon);
        try testing.expectEqualStrings(text, buffer[0..got.data_len]);
        try testing.expect(!got.truncated);
        const from = got.from() orelse return error.NoSender;
        try testing.expectEqualStrings(a.path, from.path);
        try b.socket.borrow().send(io, &from, "back", &.{});
        const back = try a.socket.borrow().receive(io, &buffer, &.{}, soon);
        try testing.expectEqualStrings("back", buffer[0..back.data_len]);
    }
    // One with no path of its own is heard, and is no one to answer.
    var nameless = try net.bindUnixDatagrams(io, null);
    defer nameless.deinit(io);
    try nameless.borrow().send(io, &a.address(), "longer than its room", &.{});
    const cut = try a.socket.borrow().receive(io, buffer[0..6], &.{}, soon);
    try testing.expectEqualStrings("longer", buffer[0..cut.data_len]);
    try testing.expect(cut.truncated);
    try testing.expect(cut.from() == null);
    // What was cut is gone.
    try testing.expectError(error.Timeout, a.socket.borrow().receive(io, &buffer, &.{}, .{ .duration = .{ .raw = .zero, .clock = .awake } }));
}

test "Unix datagrams come whole and in order, with the path a reply goes to, and one cut says so" {
    if (comptime os == .windows) return error.SkipZigTest;
    try backends.onEach(answersByPath);
}

fn passesDescriptor(io: Io) anyerror!void {
    const rights: net.ControlKind = .{ .level = std.posix.SOL.SOCKET, .type = 1 }; // SCM_RIGHTS
    var a: Bound = try .init(io);
    defer a.deinit(io);
    var room: [64]u8 align(8) = undefined;
    const mine = a.socket.borrow().handle;
    try a.socket.borrow().send(io, &a.address(), "take it", control.put(&room, rights, std.mem.asBytes(&mine)));
    var buffer: [16]u8 = undefined;
    var control_room: [64]u8 align(8) = undefined;
    const got = try a.socket.borrow().receive(io, &buffer, &control_room, soon);
    try testing.expectEqualStrings("take it", buffer[0..got.data_len]);
    try testing.expect(!got.control_truncated);
    const payload = control.find(control_room[0..got.control_len], rights) orelse return error.NoDescriptor;
    const passed = std.mem.bytesToValue(std.posix.fd_t, payload[0..@sizeOf(std.posix.fd_t)]);
    defer (Io.File{ .handle = passed, .flags = .{ .nonblocking = false } }).close(io);
    try testing.expect(passed != mine);
    try testing.expectEqual(@as(?bool, true), net.isUnix(io, passed));
}

test "a descriptor goes with a Unix datagram as control data" {
    if (comptime os == .windows) return error.SkipZigTest;
    try backends.onEach(passesDescriptor);
}

fn namesRefusals(io: Io) anyerror!void {
    var a: Bound = try .init(io);
    defer a.deinit(io);
    try testing.expectError(error.AddressInUse, net.bindUnixDatagrams(io, &a.address()));
    const long: [200]u8 = @splat('p');
    try testing.expectError(error.NameTooLong, net.bindUnixDatagrams(io, &.{ .path = &long }));
    try testing.expectError(error.NameTooLong, a.socket.borrow().send(io, &.{ .path = &long }, "x", &.{}));

    // Nothing at the path; then one left by a socket that is gone.
    const other = try unix_sockets.path(&a.tmp, "o");
    defer testing.allocator.free(other);
    const there: UnixAddress = .{ .path = other };
    try testing.expectError(error.FileNotFound, a.socket.borrow().send(io, &there, "x", &.{}));
    var gone = try net.bindUnixDatagrams(io, &there);
    gone.deinit(io);
    try testing.expectError(error.ConnectionRefused, a.socket.borrow().send(io, &there, "x", &.{}));

    // A full queue is told at once, and takes one more after a receive.
    const kilobyte: [1024]u8 = @splat('k');
    for (0..100_000) |_| {
        a.socket.borrow().send(io, &a.address(), &kilobyte, &.{}) catch |err| {
            try testing.expectEqual(error.WouldBlock, err);
            break;
        };
    } else return error.NeverFull;
    var buffer: [1024]u8 = undefined;
    const got = try a.socket.borrow().receive(io, &buffer, &.{}, soon);
    try testing.expectEqual(kilobyte.len, got.data_len);
    try a.socket.borrow().send(io, &a.address(), "x", &.{});
}

test "a Unix datagram that cannot go names why, a full queue included" {
    if (comptime os == .windows) return error.SkipZigTest;
    try backends.onEach(namesRefusals);
}

fn receiveOne(io: Io, socket: net.UnixDatagrams, buffer: []u8) net.ReceiveUnixDatagramError!usize {
    return (try socket.receive(io, buffer, &.{}, .none)).data_len;
}

fn endsAWait(io: Io) anyerror!void {
    var a: Bound = try .init(io);
    defer a.deinit(io);
    const socket = a.socket.borrow().*;
    var buffer: [16]u8 = undefined;
    try testing.expectError(error.Timeout, socket.receive(io, &buffer, &.{}, .{ .duration = .{ .raw = .fromMilliseconds(5), .clock = .awake } }));
    var canceled = try io.concurrent(receiveOne, .{ io, socket, &buffer });
    try io.sleep(.fromMilliseconds(2), .awake);
    try testing.expectError(error.Canceled, canceled.cancel(io));
    var waiting = try io.concurrent(receiveOne, .{ io, socket, &buffer });
    try io.sleep(.fromMilliseconds(2), .awake);
    try socket.send(io, &a.address(), "late", &.{});
    try testing.expectEqualStrings("late", buffer[0..try waiting.await(io)]);
}

test "a Unix datagram's receive ends by its time, by a cancel, and by a datagram that comes late" {
    if (comptime os == .windows) return error.SkipZigTest;
    try backends.onEach(endsAWait);
}

test "an abstract name is a Unix datagram socket's address whole, on Linux" {
    if (comptime os != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var name: [1 + tmp.sub_path.len]u8 = undefined;
    name[0] = 0;
    @memcpy(name[1..], &tmp.sub_path);
    var a = try net.bindUnixDatagrams(io, &.{ .path = &name });
    defer a.deinit(io);
    try a.borrow().send(io, &.{ .path = &name }, "to itself", &.{});
    var buffer: [16]u8 = undefined;
    const got = try a.borrow().receive(io, &buffer, &.{}, soon);
    try testing.expectEqualStrings("to itself", buffer[0..got.data_len]);
    try testing.expectEqualSlices(u8, &name, got.from().?.path);
}

test "Windows has no Unix datagram socket, and says so" {
    if (comptime os != .windows) return error.SkipZigTest;
    try testing.expectError(error.SocketModeUnsupported, net.bindUnixDatagrams(testing.io, null));
}
