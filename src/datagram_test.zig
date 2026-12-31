//! Datagram sockets on loopback, on std's `Io.Threaded` and on a runtime of
//! each backend the system has: what each datagram says of itself, what the
//! system took of what was asked, control data both ways, cut and refused,
//! one send cut into many datagrams, many received by one call, and a receive
//! ended by a cancel and by a close.
const builtin = @import("builtin");
const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const IpAddress = Io.net.IpAddress;

const Meeting = @import("testing/Meeting.zig");
const reactor = @import("reactor.zig");
const net = reactor.net;
const backends = @import("testing/backends.zig");
const datagram = @import("testing/datagram.zig");
const control = @import("testing/control.zig");
const sys_options = @import("sys/options.zig");
const sys_datagram = @import("sys/datagram.zig");

const os = builtin.target.os.tag;

const everything: net.DatagramOptions = .{ .marks = true, .coalesced = true, .unfragmented = true, .local_address = true, .time = true };

const loopback4: IpAddress = .{ .ip4 = .loopback(0) };
const loopback6: IpAddress = .{ .ip6 = .loopback(0) };

/// Whether `io` is a runtime of reactor's, not std's own `Io`.
fn onRuntime(io: Io) bool {
    return io.vtable != testing.io.vtable;
}

/// A socket on loopback; null where the machine has no IPv6 to bind.
fn bindLoopback(io: Io, address: IpAddress, options: net.DatagramOptions) !?net.Datagrams {
    const bound = net.bindDatagrams(io, &address, options) catch |err| {
        if (address == .ip6) switch (err) {
            error.AddressUnavailable, error.AddressFamilyUnsupported => return null,
            else => {},
        };
        return err;
    };
    return bound;
}

/// What this system is known to take of `everything`; on Windows the two that
/// its version decides are left as `took` has them.
fn known(io: Io, family: IpAddress.Family, took: net.DatagramsTook) net.DatagramsTook {
    if (os.isDarwin() or os == .freebsd) return .{ .marks = true, .unfragmented = true, .local_address = true, .time = true };
    return switch (os) {
        .linux => .{ .marks = true, .coalesced = true, .unfragmented = true, .local_address = true, .time = true, .segments = 64 },
        .netbsd => .{ .marks = family == .ip6, .unfragmented = family == .ip6, .local_address = true, .time = true },
        .windows => if (onRuntime(io))
            .{ .marks = true, .coalesced = took.coalesced, .unfragmented = true, .local_address = true, .time = took.time, .segments = took.segments }
        else
            .{ .unfragmented = true },
        else => took,
    };
}

fn answersForEach(io: Io) anyerror!void {
    for ([_]IpAddress{ loopback4, loopback6 }) |address| {
        var bound = try bindLoopback(io, address, everything) orelse return;
        defer bound.socket.deinit(io);
        try testing.expectEqual(known(io, address, bound.took), bound.took);
        // Nothing asked, nothing taken; what a send may be cut into is said all the same.
        var plain = try bindLoopback(io, address, .{}) orelse return;
        defer plain.socket.deinit(io);
        try testing.expectEqual(net.DatagramsTook{ .segments = bound.took.segments }, plain.took);
        // What was refused cost nothing: the socket hears.
        try plain.socket.borrow().send(io, &bound.socket.borrow().address, "still");
        const room = try testing.allocator.alloc(u8, 65_535);
        defer testing.allocator.free(room);
        const heard = try datagram.receive(io, bound.socket.borrow(), room, 5000) orelse return error.HeardNothing;
        try testing.expectEqualStrings("still", heard);
    }
}

test "a datagram socket says which of the things asked the system took, and hears without the rest" {
    try backends.onEach(answersForEach);
}

test "a socket of another kind refuses each of the internet's options, and none is an error" {
    // Windows' sockets are asked by Winsock alone, and bound by it.
    if (comptime os != .linux and !os.isDarwin()) return error.SkipZigTest;
    const sys_socket = @import("sys/socket.zig");
    const handle = try sys_socket.open(std.posix.AF.UNIX, .dgram, null, .blocking);
    defer sys_socket.close(handle);
    for ([_]IpAddress.Family{ .ip4, .ip6 }) |family| {
        const took = sys_datagram.ask(handle, family, family == .ip6, .{ .marks = true, .coalesced = true, .unfragmented = true, .local_address = true }, .plain);
        try testing.expectEqual(net.DatagramsTook{}, took);
    }
}

test "an unfragmented socket has the system's option for it" {
    var bound = try net.bindDatagrams(testing.io, &loopback4, .{ .unfragmented = true });
    defer bound.socket.deinit(testing.io);
    if (!bound.took.unfragmented) return error.SkipZigTest; // the system has none for IPv4
    const whole: sys_options.Option = switch (os) {
        .linux => .{ .level = 0, .name = 10 },
        .freebsd => .{ .level = 0, .name = 67 },
        .windows => .{ .level = 0, .name = 14 },
        else => .{ .level = 0, .name = 28 },
    };
    const value = try sys_options.get(bound.socket.borrow().handle, whole);
    if (os == .linux) try testing.expectEqual(@as(c_int, 3), value) else try testing.expect(value != 0);
}

/// The control message that sends with `mark`, in `room`.
fn marked(room: []align(8) u8, address: IpAddress, mark: u8) ![]const u8 {
    const kind = (if (address == .ip4) net.control.mark4 else net.control.mark6) orelse return error.SkipZigTest; // the system sends no mark by a control message
    if (os == .freebsd and address == .ip4) return control.put(room, kind, &.{mark});
    const int: c_int = mark;
    return control.put(room, kind, std.mem.asBytes(&int));
}

/// Checks that `message` came to loopback, and when: not an hour from now,
/// where the clock is the wall's.
fn expectArrival(io: Io, message: *const Io.net.IncomingMessage, address: IpAddress, took: net.DatagramsTook) !void {
    if (took.local_address) switch (address) {
        .ip4 => |a| {
            const payload = control.find(message.control, net.control.local4.?) orelse return error.NoLocalAddress;
            // `in_pktinfo` ends in the datagram's address; Windows and the BSDs begin with it.
            const at: usize = if (os == .linux or os.isDarwin()) 8 else 0;
            try testing.expectEqualSlices(u8, &a.bytes, payload[at..][0..4]);
        },
        .ip6 => |a| {
            const payload = control.find(message.control, net.control.local6.?) orelse return error.NoLocalAddress;
            try testing.expectEqualSlices(u8, &a.bytes, payload[0..16]);
            try testing.expect(std.mem.bytesToValue(u32, payload[16..20]) != 0);
        },
    };
    if (took.time) {
        const payload = control.find(message.control, net.control.time.?) orelse return error.NoTime;
        // Windows takes the time as a datagram leaves the adapter, and what goes over loopback passes none.
        if (os == .windows) return testing.expectEqual(@as(usize, 8), payload.len);
        const first = std.mem.bytesToValue(i64, payload[0..8]);
        const now = Io.Clock.real.now(io).toSeconds();
        try testing.expect(@abs(now - first) < 3600);
    }
}

fn saysOfItself(io: Io) anyerror!void {
    for ([_]IpAddress{ loopback4, loopback6 }) |address| {
        var hears = try bindLoopback(io, address, everything) orelse return;
        defer hears.socket.deinit(io);
        // Windows has no option for a mark, only the control message.
        const class: net.SocketOptions = if (os == .windows) .{} else .{ .traffic_class = 2 };
        var speaks = try bindLoopback(io, address, .{ .bind = .{ .socket = class } }) orelse return;
        defer speaks.socket.deinit(io);
        var mark_room: [64]u8 align(8) = undefined;
        const by_message = os == .windows and onRuntime(io);
        var out: Io.net.OutgoingMessage = .{ .address = &hears.socket.borrow().address, .data_ptr = "here", .data_len = 4, .control = if (by_message) try marked(&mark_room, address, 2) else &.{} };
        try sendOne(io, speaks.socket.borrow(), &out);

        const room = try testing.allocator.alloc(u8, 65_535);
        defer testing.allocator.free(room);
        var control_room: [512]u8 align(8) = undefined;
        var messages: [1]Io.net.IncomingMessage = .{.init};
        messages[0].control = &control_room;
        try testing.expectEqual(@as(?usize, 1), try datagram.receiveMany(io, hears.socket.borrow(), &messages, room, 5000));
        errdefer std.debug.print("heard at {f}, asked for {any}\nfrom {f}, sent from {f}, {any}\ncontrol data {x}\n", .{ hears.socket.borrow().address, hears.took, messages[0].from, speaks.socket.borrow().address, messages[0].flags, messages[0].control });
        try testing.expectEqualStrings("here", messages[0].data);
        try testing.expect(!messages[0].flags.ctrunc);
        try testing.expect(messages[0].from.eql(&speaks.socket.borrow().address));
        if (hears.took.marks) {
            const kind = if (address == .ip4) net.control.received_mark4.? else net.control.received_mark6.?;
            const payload = control.find(messages[0].control, kind) orelse return error.NoMark;
            try testing.expectEqual(@as(u32, 2), try control.number(payload) & 3);
        }
        try expectArrival(io, &messages[0], address, hears.took);
    }
}

test "a datagram says its mark, the address it came to and when, on IPv4 and on IPv6" {
    try backends.onEach(saysOfItself);
}

fn sendOne(io: Io, socket: *const Io.net.Socket, message: *Io.net.OutgoingMessage) !void {
    const failed, const count = socket.sendManyTimeout(io, message[0..1], .{}, .none);
    if (failed) |err| return err;
    try testing.expectEqual(@as(usize, 1), count);
}

fn sendOneInBatch(io: Io, socket: *const Io.net.Socket, message: *Io.net.OutgoingMessage) !void {
    var storage: [1]Io.Operation.Storage = undefined;
    var batch: Io.Batch = .init(&storage);
    batch.addAt(0, .{ .net_send = .{ .socket_handle = socket.handle, .messages = message[0..1], .flags = .{} } });
    try batch.awaitConcurrent(io, .none);
    const failed, const count = batch.next().?.result.net_send;
    if (failed) |err| return err;
    try testing.expectEqual(@as(usize, 1), count);
}

fn receiveOneInBatch(io: Io, socket: *const Io.net.Socket, message: *Io.net.IncomingMessage, buffer: []u8) !void {
    var storage: [1]Io.Operation.Storage = undefined;
    var batch: Io.Batch = .init(&storage);
    batch.addAt(0, .{ .net_receive = .{ .socket_handle = socket.handle, .message_buffer = message[0..1], .data_buffer = buffer, .flags = .{} } });
    try batch.awaitConcurrent(io, .none);
    const failed, const count = batch.next().?.result.net_receive;
    if (failed) |err| return err;
    try testing.expectEqual(@as(usize, 1), count);
}

fn marksOneSend(io: Io) anyerror!void {
    for ([_]IpAddress{ loopback4, loopback6 }) |address| {
        var hears = try bindLoopback(io, address, .{ .marks = true }) orelse return;
        defer hears.socket.deinit(io);
        var speaks = try bindLoopback(io, address, .{}) orelse return;
        defer speaks.socket.deinit(io);
        inline for (.{ sendOne, sendOneInBatch }, [_]u8{ 1, 2 }) |sendBy, mark| {
            var mark_room: [64]u8 align(8) = undefined;
            var out: Io.net.OutgoingMessage = .{ .address = &hears.socket.borrow().address, .data_ptr = "mark", .data_len = 4, .control = try marked(&mark_room, address, mark) };
            errdefer std.debug.print("mark {d} to {f}\n", .{ mark, hears.socket.borrow().address });
            try sendBy(io, speaks.socket.borrow(), &out);
            var buffer: [16]u8 = undefined;
            var control_room: [128]u8 align(8) = undefined;
            var in: Io.net.IncomingMessage = .init;
            in.control = &control_room;
            try receiveOneInBatch(io, hears.socket.borrow(), &in, &buffer);
            try testing.expectEqualStrings("mark", in.data);
            const kind = if (address == .ip4) net.control.received_mark4.? else net.control.received_mark6.?;
            const payload = control.find(in.control, kind) orelse return error.NoMark;
            try testing.expectEqual(@as(u32, mark), try control.number(payload) & 3);
        }
    }
}

test "a mark given with one datagram goes out with it, in an operation and in a batch, and comes back in a batch" {
    try backends.onRuntimes(marksOneSend);
}

fn segmentSize(room: []align(8) u8, size: u16) []const u8 {
    const wide: u32 = size;
    return control.put(room, net.control.segment.?, if (os == .windows) std.mem.asBytes(&wide) else std.mem.asBytes(&size));
}

fn cutsOneSend(io: Io) anyerror!void {
    var plain = try net.bindDatagrams(io, &loopback4, .{});
    defer plain.socket.deinit(io);
    var joins = try net.bindDatagrams(io, &loopback4, .{ .coalesced = true });
    defer joins.socket.deinit(io);
    if (plain.took.segments < 2) return error.SkipZigTest; // the system cuts no send
    var bytes: [250]u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = @truncate(i);
    const room = try testing.allocator.alloc(u8, 65_535);
    defer testing.allocator.free(room);
    var size_room: [64]u8 align(8) = undefined;
    inline for (.{ sendOne, sendOneInBatch }) |sendBy| {
        var out: Io.net.OutgoingMessage = .{ .address = &plain.socket.borrow().address, .data_ptr = &bytes, .data_len = bytes.len, .control = segmentSize(&size_room, 100) };
        try sendBy(io, joins.socket.borrow(), &out);
        try testing.expectEqual(bytes.len, out.data_len);
        for ([_][]const u8{ bytes[0..100], bytes[100..200], bytes[200..] }) |piece| {
            const heard = try datagram.receive(io, plain.socket.borrow(), room, 5000) orelse return error.HeardNothing;
            try testing.expectEqualSlices(u8, piece, heard);
        }
        if (joins.took.coalesced) {
            out = .{ .address = &joins.socket.borrow().address, .data_ptr = &bytes, .data_len = bytes.len, .control = segmentSize(&size_room, 100) };
            try sendBy(io, plain.socket.borrow(), &out);
            try expectJoined(io, joins.socket.borrow(), room, &bytes);
        }
    }
}

/// Reads `bytes`, sent in datagrams of 100, however the system joined them:
/// a read longer than one datagram says how long each was.
fn expectJoined(io: Io, socket: *const Io.net.Socket, room: []u8, bytes: []const u8) !void {
    var got: usize = 0;
    while (got < bytes.len) {
        var control_room: [128]u8 align(8) = undefined;
        var messages: [1]Io.net.IncomingMessage = .{.init};
        messages[0].control = &control_room;
        _ = try datagram.receiveMany(io, socket, &messages, room, 5000) orelse return error.HeardNothing;
        const data = messages[0].data;
        try testing.expect(data.len > 0);
        try testing.expect(data.len <= bytes.len - got);
        try testing.expectEqualSlices(u8, bytes[got..][0..data.len], data);
        if (data.len > 100) {
            const payload = control.find(messages[0].control, net.control.coalesced.?) orelse return error.NoSize;
            try testing.expectEqual(@as(u32, 100), try control.number(payload));
        }
        got += data.len;
    }
}

test "one buffer sent as many datagrams comes as them, or as one read that says their size" {
    try backends.onRuntimes(cutsOneSend);
}

fn refusesTheTwo(io: Io) anyerror!void {
    var hears = try net.bindDatagrams(io, &loopback4, .{});
    defer hears.socket.deinit(io);
    if (hears.took.segments < 2) return error.SkipZigTest; // the system cuts no send
    var full = try net.bindDatagrams(io, &loopback4, .{});
    defer full.socket.deinit(io);
    const bytes: [2000]u8 = @splat('x');
    var room: [64]u8 align(8) = undefined;
    inline for (.{ sendOne, sendOneInBatch }) |sendBy| {
        var out: Io.net.OutgoingMessage = .{ .address = &full.socket.borrow().address, .data_ptr = &bytes, .data_len = hears.took.segments, .control = segmentSize(&room, 1) };
        try sendBy(io, hears.socket.borrow(), &out);
        // More segments than Linux takes. Windows documents no such limit,
        // but that it refuses to send the mark of a full path.
        const no = if (os == .windows) try marked(&room, loopback4, 3) else segmentSize(&room, 1);
        out = .{ .address = &hears.socket.borrow().address, .data_ptr = &bytes, .data_len = bytes.len, .control = no };
        try testing.expectError(error.MessageOversize, sendBy(io, hears.socket.borrow(), &out));
    }
    try hears.socket.borrow().send(io, &hears.socket.borrow().address, "after");
    var buffer: [16]u8 = undefined;
    try testing.expectEqualStrings("after", try datagram.receive(io, hears.socket.borrow(), &buffer, 5000) orelse return error.HeardNothing);
}

test "a send is cut into as many datagrams as said, one with control data the system refuses is named, and the next goes" {
    try backends.onRuntimes(refusesTheTwo);
}

fn refusesControlUnasked(io: Io) anyerror!void {
    var bound = try net.bind(io, &loopback4, .{});
    defer bound.deinit(io);
    var mark_room: [64]u8 align(8) = undefined;
    inline for (.{ sendOne, sendOneInBatch }) |sendBy| {
        var out: Io.net.OutgoingMessage = .{ .address = &bound.borrow().address, .data_ptr = "lost", .data_len = 4, .control = try marked(&mark_room, loopback4, 1) };
        try testing.expectError(error.MessageOversize, sendBy(io, bound.borrow(), &out));
    }
    try bound.borrow().send(io, &bound.borrow().address, "here");
    var buffer: [16]u8 = undefined;
    var control_room: [128]u8 align(8) = undefined;
    var in: Io.net.IncomingMessage = .init;
    in.control = &control_room;
    try receiveOneInBatch(io, bound.borrow(), &in, &buffer);
    try testing.expectEqualStrings("here", in.data);
    try testing.expectEqual(@as(usize, 0), in.control.len);
}

test "on Windows a socket not bound for control data refuses it on a send, and hears without it" {
    // Elsewhere every socket carries it.
    if (comptime os != .windows) return error.SkipZigTest;
    try backends.onRuntimes(refusesControlUnasked);
}

/// Everybody on the network, where nothing is sent without leave.
const everybody: IpAddress = .{ .ip4 = .{ .bytes = @splat(255), .port = 9 } };

/// Sends `message` second in one call, after one its own socket hears: the
/// first goes, and the error is the second's.
fn sendSecond(io: Io, socket: *const Io.net.Socket, message: *Io.net.OutgoingMessage) !void {
    const own: IpAddress = .{ .ip4 = .loopback(socket.address.getPort()) };
    var messages: [2]Io.net.OutgoingMessage = .{ .{ .address = &own, .data_ptr = "first", .data_len = 5 }, message.* };
    const failed, const count = socket.sendManyTimeout(io, &messages, .{}, .none);
    // Where the second goes too, both do.
    try testing.expectEqual(@as(usize, if (failed == null) 2 else 1), count);
    if (failed) |err| return err;
}

/// What becomes of a send without control data: refused as one with it, or
/// sent.
const Bare = enum { refused, sent };

/// Whether a send that answered `said`, null for one that went, did as it
/// should: failed with one of `names`, or went.
fn asExpected(said: ?anyerror, names: []const Io.net.Socket.SendError, wanted: Bare) bool {
    const err = said orelse return wanted == .sent;
    if (wanted == .sent) return false;
    for (names) |name| {
        if (err == name) return true;
    }
    return false;
}

/// Sends to `address` from a socket at `from`, singly, in a batch and second
/// of two, without control data and with it: each fails with one of `names`,
/// but those without control data as `bare` says. All six are told if one
/// does not.
fn expectNamed(io: Io, from: IpAddress, address: IpAddress, names: []const Io.net.Socket.SendError, bare: Bare) !void {
    var bound = try net.bindDatagrams(io, &from, .{});
    defer bound.socket.deinit(io);
    var mark_room: [64]u8 align(8) = undefined;
    const mark = marked(&mark_room, loopback4, 1) catch |err| switch (err) {
        error.SkipZigTest => "", // no mark to give there: without control data alone
    };
    var said: [2][3]?anyerror = undefined;
    for ([_][]const u8{ "", mark }, &said) |given, *answers| {
        inline for (.{ sendOne, sendOneInBatch, sendSecond }, answers) |sendBy, *answer| {
            var out: Io.net.OutgoingMessage = .{ .address = &address, .data_ptr = "lost", .data_len = 4, .control = given };
            answer.* = if (sendBy(io, bound.socket.borrow(), &out)) |_| null else |err| err;
        }
    }
    var good = true;
    for (said, [_]Bare{ bare, if (mark.len == 0) bare else .refused }) |answers, wanted| {
        for (answers) |answer| good = good and asExpected(answer, names, wanted);
    }
    if (good) return;
    for (said, [_][]const u8{ "without control data", "with it" }) |answers, given| {
        for (answers, [_][]const u8{ "alone", "in a batch", "second of two" }) |answer, how| {
            std.debug.print("to {f} {s}, {s}: {s}\n", .{ address, given, how, if (answer) |err| @errorName(err) else "sent" });
        }
    }
    return error.TestUnexpectedResult;
}

fn namesABroadcast(io: Io) anyerror!void {
    // Linux broadcasts on loopback from an address there, so nothing hangs on
    // the machine's network. Elsewhere one without a way out says that first.
    // Windows' driver has no such rule, and Winsock, which sends what has
    // control data, has.
    if (os == .linux) return expectNamed(io, loopback4, everybody, &.{error.AccessDenied}, .refused);
    try expectNamed(io, .{ .ip4 = .unspecified(0) }, everybody, &.{ error.AccessDenied, error.NetworkUnreachable, error.HostUnreachable }, if (os == .windows) .sent else .refused);
}

test "a broadcast without the option for it is AccessDenied, alone, in a batch, after another, and with control data" {
    try backends.onRuntimes(namesABroadcast);
}

fn namesAnotherFamily(io: Io) anyerror!void {
    try expectNamed(io, loopback4, .{ .ip6 = .loopback(9) }, &.{error.AddressFamilyUnsupported}, .refused);
}

test "a datagram from an IPv4 socket to an IPv6 address is AddressFamilyUnsupported" {
    // Linux looks at the family first; others may at the address's length.
    if (comptime os != .linux) return error.SkipZigTest;
    try backends.onRuntimes(namesAnotherFamily);
}

fn namesAnUnusableAddress(io: Io) anyerror!void {
    // An address kept for documentation (RFC 5737), which nobody has.
    const outside: IpAddress = .{ .ip4 = .{ .bytes = .{ 192, 0, 2, 1 }, .port = 9 } };
    try expectNamed(io, loopback4, outside, &.{ error.NetworkUnreachable, error.HostUnreachable }, .refused);
}

test "a datagram that cannot leave from its socket's address is NetworkUnreachable" {
    // Darwin says `EADDRNOTAVAIL` of a loopback address on another interface.
    if (comptime !os.isDarwin()) return error.SkipZigTest;
    try backends.onRuntimes(namesAnUnusableAddress);
}

test "what a system says of a send has one name, with control data and without" {
    if (comptime os == .windows) return error.SkipZigTest; // Windows' statuses have their own, in `iocp_test.zig`
    const Said = struct { std.posix.E, Io.net.Socket.SendError };
    for ([_][]const u8{ "", "control" }) |given| {
        const message: Io.net.OutgoingMessage = .{ .address = &everybody, .data_ptr = "", .data_len = 0, .control = given };
        for ([_]Said{
            .{ .PERM, error.AccessDenied },
            .{ .ACCES, error.AccessDenied },
            .{ .ADDRNOTAVAIL, error.NetworkUnreachable },
            .{ .NETUNREACH, error.NetworkUnreachable },
            .{ .HOSTUNREACH, error.HostUnreachable },
            .{ .AFNOSUPPORT, error.AddressFamilyUnsupported },
            .{ .MSGSIZE, error.MessageOversize },
        }) |said| try testing.expectEqual(said[1], sys_datagram.refused(&message, said[0]));
    }
    const message: Io.net.OutgoingMessage = .{ .address = &everybody, .data_ptr = "", .data_len = 0, .control = "control" };
    for ([_]std.posix.E{ .INVAL, .IO, .NOPROTOOPT, .OPNOTSUPP }) |e| try testing.expectEqual(error.MessageOversize, sys_datagram.refused(&message, e));
}

fn connectsToEverybody(io: Io) anyerror!void {
    try testing.expectError(error.AccessDenied, net.connect(io, &everybody, .{ .mode = .dgram, .local_address = loopback4 }));
}

test "a datagram socket's connect to a broadcast address without the option for it is AccessDenied" {
    // Other systems connect one, and refuse what is sent on it.
    if (comptime os != .linux) return error.SkipZigTest;
    try backends.onEach(connectsToEverybody);
}

fn saysControlWasCut(io: Io) anyerror!void {
    var hears = try net.bindDatagrams(io, &loopback4, .{ .local_address = true });
    defer hears.socket.deinit(io);
    if (!hears.took.local_address) return error.SkipZigTest; // no control data comes
    const socket = hears.socket.borrow();
    for (0..2) |round| {
        try socket.send(io, &socket.address, "whole");
        var buffer: [16]u8 = undefined;
        // Room for a header at most, never for an address after it.
        var control_room: [16]u8 align(8) = undefined;
        var messages: [1]Io.net.IncomingMessage = .{.init};
        messages[0].control = &control_room;
        if (round == 0) {
            _ = try datagram.receiveMany(io, socket, &messages, &buffer, 5000) orelse return error.HeardNothing;
        } else try receiveOneInBatch(io, socket, &messages[0], &buffer);
        try testing.expectEqualStrings("whole", messages[0].data);
        try testing.expect(messages[0].flags.ctrunc);
        try testing.expect(!messages[0].flags.trunc);
        try testing.expect(messages[0].control.len <= control_room.len);
    }
}

test "control data longer than its room is told, and the datagram is whole" {
    try backends.onRuntimes(saysControlWasCut);
}

fn takeWaiting(io: Io, socket: *const Io.net.Socket, messages: []Io.net.IncomingMessage, room: []u8) !usize {
    const failed, const count = (try io.operate(.{ .net_receive = .{ .socket_handle = socket.handle, .message_buffer = messages, .data_buffer = room, .flags = .{} } })).net_receive;
    if (failed) |err| return err;
    return count;
}

const several = 5;

fn receivesSeveral(io: Io) anyerror!void {
    var hears = try net.bindDatagrams(io, &loopback4, .{ .local_address = true });
    defer hears.socket.deinit(io);
    const socket = hears.socket.borrow();
    const room = try testing.allocator.alloc(u8, 8 * 65_535);
    defer testing.allocator.free(room);
    // With room for each whole, in an operation of its own and in a batch
    // under a deadline, and with room for one alone.
    const Round = struct { len: usize, timed: bool };
    for ([_]Round{ .{ .len = room.len, .timed = false }, .{ .len = room.len, .timed = true }, .{ .len = 65_535, .timed = true } }) |round| {
        for (0..several) |i| {
            const text: [3]u8 = .{ 'n', 'o', '0' + @as(u8, @intCast(i)) };
            try socket.send(io, &socket.address, &text);
        }
        var got: usize = 0;
        var calls: usize = 0;
        while (got < several) : (calls += 1) {
            var control_room: [8][64]u8 align(8) = undefined;
            var messages: [8]Io.net.IncomingMessage = @splat(.init);
            for (&messages, &control_room) |*m, *c| m.control = c;
            const count = if (round.timed) try datagram.receiveMany(io, socket, &messages, room[0..round.len], 5000) orelse return error.HeardNothing else try takeWaiting(io, socket, &messages, room[0..round.len]);
            for (messages[0..count]) |*m| {
                try testing.expectEqualStrings(&.{ 'n', 'o', '0' + @as(u8, @intCast(got)) }, m.data);
                try expectArrival(io, m, loopback4, hears.took);
                got += 1;
            }
        }
        // All of them waited, and Linux has a call for that.
        const once = os == .linux and onRuntime(io) and round.len == room.len;
        try testing.expectEqual(@as(usize, if (once) 1 else several), calls);
    }
}

test "the datagrams that wait come in one call where the system has one, each whole and with its own control data" {
    try backends.onEach(receivesSeveral);
}

fn waitForSeveral(io: Io, socket: *const Io.net.Socket, room: []u8) !usize {
    var control_room: [2][64]u8 align(8) = undefined;
    var messages: [2]Io.net.IncomingMessage = .{ .init, .init };
    for (&messages, &control_room) |*m, *c| m.control = c;
    const count = try takeWaiting(io, socket, &messages, room);
    try testing.expectEqualStrings("late", messages[0].data);
    return count;
}

fn endsAWait(io: Io) anyerror!void {
    const room = try testing.allocator.alloc(u8, 2 * 65_535);
    defer testing.allocator.free(room);
    var bound = try net.bindDatagrams(io, &loopback4, everything);
    const handle = bound.socket.borrow();
    {
        errdefer bound.socket.deinit(io);
        var canceled = try io.concurrent(waitForSeveral, .{ io, handle, room });
        try io.sleep(.fromMilliseconds(2), .awake);
        try testing.expectError(error.Canceled, canceled.cancel(io));
        // The socket goes on, and a receive that waits is given what comes.
        var waiting = try io.concurrent(waitForSeveral, .{ io, handle, room });
        try io.sleep(.fromMilliseconds(2), .awake);
        try handle.send(io, &handle.address, "late");
        try testing.expectEqual(@as(usize, 1), try waiting.await(io));
    }
    const socket = handle.*;
    var ended = try io.concurrent(waitForSeveral, .{ io, &socket, room });
    try io.sleep(.fromMilliseconds(2), .awake);
    bound.socket.deinit(io);
    try testing.expectError(error.SocketUnconnected, ended.await(io));
}

test "a receive with room for control data and for several ends by a cancel, a datagram, and its socket's close" {
    try backends.onRuntimes(endsAWait);
}

/// Runs `check` on a runtime of two workers, where two tasks are in one socket's calls at the same time.
fn onTwoWorkers(comptime check: fn (Io) anyerror!void) !void {
    var runtime: reactor.Runtime = undefined;
    try runtime.init(testing.allocator, .{ .workers = 2, .max_tasks = 16, .offload = .none });
    defer runtime.deinit();
    var task = try runtime.io().concurrent(check, .{runtime.io()});
    try task.await(runtime.io());
}

/// Starts `run` twice, on two threads at once, and ends with both.
fn twice(io: Io, comptime run: anytype, args: anytype) anyerror!void {
    var meeting: Meeting = .{};
    const all = .{ io, &meeting } ++ args;
    var one = try io.concurrent(run, all);
    defer one.cancel(io) catch {};
    var other = io.concurrent(run, all) catch |err| {
        meeting.callOff();
        return err;
    };
    defer other.cancel(io) catch {};
    try one.await(io);
    try other.await(io);
}

fn sendWithoutWait(io: Io, meeting: *Meeting, from: *const Io.net.Socket, to: *const IpAddress) anyerror!void {
    meeting.meet();
    for (0..20_000) |_| {
        var messages: [1]Io.net.OutgoingMessage = .{.{ .address = to, .data_ptr = "now", .data_len = 3 }};
        const sent = try io.operateTimeout(.{ .net_send = .{ .socket_handle = from.handle, .messages = &messages, .flags = .{} } }, .{ .duration = .{ .raw = .zero, .clock = .awake } });
        try testing.expectEqual(.{ null, 1 }, sent.net_send);
    }
}

fn twoSendWithoutWait(io: Io) anyerror!void {
    var heard = try net.bindDatagrams(io, &loopback4, .{});
    defer heard.socket.deinit(io);
    var shared = try net.bindDatagrams(io, &loopback4, .{});
    defer shared.socket.deinit(io);
    const to = &heard.socket.borrow().address;
    try twice(io, sendWithoutWait, .{ shared.socket.borrow(), to });
}

test "a socket with room takes each datagram of two tasks that send at once, without a wait" {
    // Elsewhere a datagram on its way to the other socket still takes room of the sender's.
    if (!os.isDarwin()) return error.SkipZigTest;
    try onTwoWorkers(twoSendWithoutWait);
}

/// FreeBSD keeps 256 packets of its loopback, whoever sent them, and drops the
/// next: a flood there takes the datagrams of the tests beside this one.
const many = if (os == .freebsd) 100 else 20_000;

fn sendMany(io: Io, meeting: *Meeting, from: *const Io.net.Socket, to: *const IpAddress) anyerror!void {
    meeting.meet();
    for (0..many) |_| try from.send(io, to, "each");
}

fn twoSend(io: Io) anyerror!void {
    var heard = try net.bindDatagrams(io, &loopback4, .{});
    defer heard.socket.deinit(io);
    var shared = try net.bindDatagrams(io, &loopback4, .{});
    defer shared.socket.deinit(io);
    const to = &heard.socket.borrow().address;
    try twice(io, sendMany, .{ shared.socket.borrow(), to });
}

test "two tasks that send on one socket at once both end" {
    try onTwoWorkers(twoSend);
}

fn sendFirst(io: Io, meeting: *Meeting, from: *const Io.net.Socket, to: *const IpAddress) anyerror!void {
    meeting.meet();
    try from.send(io, to, "first");
}

fn twoSendFirst(io: Io) anyerror!void {
    var heard = try net.bindDatagrams(io, &loopback4, .{});
    defer heard.socket.deinit(io);
    const to = &heard.socket.borrow().address;
    for (0..500) |_| {
        var shared = try net.bindDatagrams(io, &loopback4, .{});
        defer shared.socket.deinit(io);
        try twice(io, sendFirst, .{ shared.socket.borrow(), to });
    }
}

test "a new socket's first two calls may be made by two tasks at once" {
    try onTwoWorkers(twoSendFirst);
}

const share = 50;

fn takeShare(io: Io, meeting: *Meeting, socket: *const Io.net.Socket) anyerror!void {
    meeting.meet();
    var room: [16]u8 = undefined;
    for (0..share) |_| {
        var messages: [1]Io.net.IncomingMessage = .{.init};
        const operation: Io.Operation = .{ .net_receive = .{ .socket_handle = socket.handle, .message_buffer = &messages, .data_buffer = &room, .flags = .{} } };
        const failed, const count = (io.operateTimeout(operation, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }) catch |err| switch (err) {
            // A datagram may be dropped on its way; one that is there is never left.
            error.Timeout => return if (net.peek(io, socket.handle) == .readable) error.LeftWaiting else {},
            else => return err,
        }).net_receive;
        if (failed) |err| return err;
        try testing.expectEqual(1, count);
        try testing.expectEqualStrings("waits", messages[0].data);
    }
}

fn twoReceive(io: Io) anyerror!void {
    for (0..200) |_| {
        var from = try net.bindDatagrams(io, &loopback4, .{});
        defer from.socket.deinit(io);
        var shared = try net.bindDatagrams(io, &loopback4, .{});
        defer shared.socket.deinit(io);
        for (0..2 * share) |_| try from.socket.borrow().send(io, &shared.socket.borrow().address, "waits");
        try twice(io, takeShare, .{shared.socket.borrow()});
    }
}

test "no datagram is left in a socket that two tasks receive from at once" {
    try onTwoWorkers(twoReceive);
}
