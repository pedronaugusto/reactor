//! Multicast groups and `net.bind` on the loopback interface, on std's
//! `Io.Threaded` and on a runtime of each backend the system has.
const builtin = @import("builtin");
const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const IpAddress = Io.net.IpAddress;

const reactor = @import("reactor.zig");
const net = reactor.net;
const backends = @import("testing/backends.zig");
const datagram = @import("testing/datagram.zig");

const os = builtin.target.os.tag;

/// The loopback interface: its index is 1 on every system reactor runs on.
const loopback: Io.net.Interface = .{ .index = 1 };
/// No machine has as many.
const nowhere: Io.net.Interface = .{ .index = 0x00fffff0 };

fn group4(comptime last: u8) IpAddress {
    return .{ .ip4 = .{ .bytes = .{ 239, 255, 77, last }, .port = 0 } };
}

fn at(address: IpAddress, port: u16) IpAddress {
    var to = address;
    to.setPort(port);
    return to;
}

fn expectHears(io: Io, socket: *const Io.net.Socket, said: []const u8) !void {
    var buffer: [16]u8 = undefined;
    const heard = try datagram.receive(io, socket, &buffer, 5000) orelse return error.HeardNothing;
    try testing.expectEqualStrings(said, heard);
}

/// Nothing waits for `socket`: a datagram sent to it after everything else
/// is the next it hears.
fn expectHeardNothing(io: Io, socket: *const Io.net.Socket) !void {
    const sender = try (IpAddress{ .ip4 = .loopback(0) }).bind(io, .{ .mode = .dgram });
    defer sender.close(io);
    try sender.send(io, &at(.{ .ip4 = .loopback(0) }, socket.address.getPort()), "last");
    try expectHears(io, socket, "last");
}

/// A socket that hears groups on a port of its own.
fn hearer(io: Io) !net.owned.Socket {
    return net.bind(io, &.{ .ip4 = .unspecified(0) }, .{ .socket = .{ .multicast = .{ .loopback = true } } });
}

/// One that sends to groups of this machine alone.
fn speaker(io: Io) !net.owned.Socket {
    return net.bind(io, &.{ .ip4 = .unspecified(0) }, .{ .socket = .{ .multicast = .{ .interface = loopback, .ttl = 0, .loopback = true } } });
}

fn joinsAndLeaves(io: Io) anyerror!void {
    var hears = try hearer(io);
    defer hears.deinit(io);
    var speaks = try speaker(io);
    defer speaks.deinit(io);
    const socket = hears.borrow();
    const port = socket.address.getPort();
    const group: net.Group = .{ .address = group4(1), .interface = loopback };
    try net.joinGroup(io, socket.*, group);
    try testing.expectError(error.AlreadyJoined, net.joinGroup(io, socket.*, group));
    try speaks.borrow().send(io, &at(group4(1), port), "one");
    try expectHears(io, socket, "one");
    try net.leaveGroup(io, socket.*, group);
    try testing.expectError(error.NotJoined, net.leaveGroup(io, socket.*, group));
    try speaks.borrow().send(io, &at(group4(1), port), "two");
    try expectHeardNothing(io, socket);
}

test "a socket hears the group it joined, and not once it left" {
    try backends.onEach(joinsAndLeaves);
}

fn oneSource(io: Io) anyerror!void {
    if (os == .netbsd) return error.SkipZigTest; // NetBSD has no single sources
    var right = try hearer(io);
    defer right.deinit(io);
    var wrong = try hearer(io);
    defer wrong.deinit(io);
    var speaks = try net.bind(io, &.{ .ip4 = .loopback(0) }, .{ .socket = .{ .multicast = .{ .interface = loopback, .ttl = 0, .loopback = true } } });
    defer speaks.deinit(io);
    const address: IpAddress = .{ .ip4 = .{ .bytes = .{ 232, 1, 77, 1 }, .port = 0 } };
    const from: IpAddress = .{ .ip4 = .loopback(0) };
    const group: net.Group = .{ .address = address, .source = from, .interface = loopback };
    try net.joinGroup(io, right.borrow().*, group);
    try net.joinGroup(io, wrong.borrow().*, .{ .address = address, .source = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 9 }, .port = 0 } }, .interface = loopback });
    try testing.expectError(error.AlreadyJoined, net.joinGroup(io, right.borrow().*, group));
    for ([_]*net.owned.Socket{ &right, &wrong }) |socket| try speaks.borrow().send(io, &at(address, socket.borrow().address.getPort()), "from");
    try expectHears(io, right.borrow(), "from");
    try expectHeardNothing(io, wrong.borrow());
    try testing.expectError(error.NotJoined, net.leaveGroup(io, wrong.borrow().*, group));
    try net.leaveGroup(io, right.borrow().*, group);
    try speaks.borrow().send(io, &at(address, right.borrow().address.getPort()), "after");
    try expectHeardNothing(io, right.borrow());
}

test "a group joined for one source is heard from it alone" {
    try backends.onEach(oneSource);
}

test "a socket that joined hears no group another socket joined" {
    const io = testing.io;
    var first = try net.bind(io, &.{ .ip4 = .unspecified(0) }, .{ .share_port = true, .socket = .{ .multicast = .{ .loopback = true } } });
    defer first.deinit(io);
    const port = first.borrow().address.getPort();
    var second = try net.bind(io, &.{ .ip4 = .unspecified(port) }, .{ .share_port = true, .socket = .{ .multicast = .{ .loopback = true } } });
    defer second.deinit(io);
    var speaks = try speaker(io);
    defer speaks.deinit(io);
    try net.joinGroup(io, first.borrow().*, .{ .address = group4(2), .interface = loopback });
    try net.joinGroup(io, second.borrow().*, .{ .address = group4(3), .interface = loopback });
    try speaks.borrow().send(io, &at(group4(2), port), "first");
    try speaks.borrow().send(io, &at(group4(3), port), "second");
    try expectHears(io, first.borrow(), "first");
    try expectHears(io, second.borrow(), "second");
}

test "every socket that shares a port and joined a group hears it" {
    const io = testing.io;
    var first = try net.bind(io, &.{ .ip4 = .unspecified(0) }, .{ .share_port = true, .socket = .{ .multicast = .{ .loopback = true } } });
    defer first.deinit(io);
    const port = first.borrow().address.getPort();
    try testing.expectError(error.AddressInUse, net.bind(io, &.{ .ip4 = .unspecified(port) }, .{}));
    var second = try net.bind(io, &.{ .ip4 = .unspecified(port) }, .{ .share_port = true, .socket = .{ .multicast = .{ .loopback = true } } });
    defer second.deinit(io);
    var speaks = try speaker(io);
    defer speaks.deinit(io);
    for ([_]*net.owned.Socket{ &first, &second }) |socket| try net.joinGroup(io, socket.borrow().*, .{ .address = group4(4), .interface = loopback });
    try speaks.borrow().send(io, &at(group4(4), port), "all");
    for ([_]*net.owned.Socket{ &first, &second }) |socket| try expectHears(io, socket.borrow(), "all");
}

/// Whether an IPv6 group of `interface` alone is joined there and heard;
/// false where the interface is not there or carries no IPv6 group.
fn hearsSix(io: Io, interface: Io.net.Interface) !bool {
    var hears = net.bind(io, &.{ .ip6 = .unspecified(0) }, .{ .ip6_only = true, .socket = .{ .multicast = .{ .loopback = true } } }) catch |err| switch (err) {
        error.AddressUnavailable, error.AddressFamilyUnsupported => return error.SkipZigTest,
        else => return err,
    };
    defer hears.deinit(io);
    // macOS picks no source for a group on its loopback interface.
    const from: IpAddress = .{ .ip6 = if (interface.index == loopback.index) .loopback(0) else .unspecified(0) };
    var speaks = try net.bind(io, &from, .{ .socket = .{ .ttl = .literal(3), .multicast = .{ .ttl = 0, .loopback = true } } });
    defer speaks.deinit(io);
    net.setOptions(io, speaks.borrow().*, .{ .multicast = .{ .interface = interface } }) catch |err| switch (err) {
        error.AddressUnavailable => return false,
        else => return err,
    };
    // ff01::/16 stays on the interface.
    var bytes: [16]u8 = @splat(0);
    bytes[0..2].* = .{ 0xff, 0x01 };
    bytes[14..16].* = .{ 0x77, 0x01 };
    const group: net.Group = .{ .address = .{ .ip6 = .{ .bytes = bytes, .port = 0, .interface = interface } }, .interface = interface };
    net.joinGroup(io, hears.borrow().*, group) catch |err| switch (err) {
        error.InterfaceUnavailable => return false,
        else => return err,
    };
    speaks.borrow().send(io, &at(group.address, hears.borrow().address.getPort()), "six") catch |err| switch (err) {
        // Linux has no route to a group by its loopback interface.
        error.NetworkUnreachable, error.HostUnreachable => return false,
        else => return err,
    };
    try expectHears(io, hears.borrow(), "six");
    try net.leaveGroup(io, hears.borrow().*, group);
    return true;
}

test "an IPv6 group is joined and heard" {
    // The loopback interface comes first; where it carries no group, the first of the others that does.
    for (1..64) |index| if (try hearsSix(testing.io, .{ .index = @intCast(index) })) return;
    return error.SkipZigTest;
}

test "what is no group, not the socket's family or on no interface is refused by its name" {
    const io = testing.io;
    var hears = try hearer(io);
    defer hears.deinit(io);
    const socket = hears.borrow().*;
    try testing.expectError(error.NotMulticast, net.joinGroup(io, socket, .{ .address = .{ .ip4 = .loopback(0) } }));
    var six: [16]u8 = @splat(0);
    six[0..2].* = .{ 0xff, 0x01 };
    const ip6: IpAddress = .{ .ip6 = .{ .bytes = six, .port = 0 } };
    try testing.expectError(error.AddressFamilyUnsupported, net.joinGroup(io, socket, .{ .address = ip6 }));
    try testing.expectError(error.AddressFamilyUnsupported, net.joinGroup(io, socket, .{ .address = group4(5), .source = ip6 }));
    try testing.expectError(error.InterfaceUnavailable, net.joinGroup(io, socket, .{ .address = group4(5), .interface = nowhere }));
    if (os != .netbsd) try testing.expectError(error.InterfaceUnavailable, net.joinGroup(io, socket, .{ .address = group4(5), .source = .{ .ip4 = .loopback(0) }, .interface = nowhere }));
    try testing.expectError(error.AddressUnavailable, net.setOptions(io, socket, .{ .multicast = .{ .interface = nowhere } }));
}

test "a stream socket has no groups" {
    if (os != .windows and !os.isDarwin()) return error.SkipZigTest; // Linux lets it join
    const io = testing.io;
    var server = try net.listen(io, &.{ .ip4 = .loopback(0) }, .{});
    defer server.deinit(io);
    const socket = server.borrow().socket;
    const group: net.Group = .{ .address = group4(7), .interface = loopback };
    try testing.expectError(error.OptionUnsupported, net.joinGroup(io, socket, group));
    try testing.expectError(error.OptionUnsupported, net.leaveGroup(io, socket, group));
}

fn wholeOrOne(io: Io) anyerror!void {
    if (os == .netbsd) return error.SkipZigTest; // NetBSD has no single sources
    var hears = try hearer(io);
    defer hears.deinit(io);
    var speaks = try net.bind(io, &.{ .ip4 = .loopback(0) }, .{ .socket = .{ .multicast = .{ .interface = loopback, .ttl = 0, .loopback = true } } });
    defer speaks.deinit(io);
    const socket = hears.borrow().*;
    const to = at(group4(6), socket.address.getPort());
    const whole: net.Group = .{ .address = group4(6), .interface = loopback };
    var one = whole;
    one.source = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 9 }, .port = 0 } };
    try net.joinGroup(io, socket, whole);
    // Neither refusal narrows what the socket hears.
    try testing.expectError(error.AlreadyJoined, net.joinGroup(io, socket, one));
    try speaks.borrow().send(io, &to, "joined");
    try expectHears(io, &socket, "joined");
    try testing.expectError(error.NotJoined, net.leaveGroup(io, socket, one));
    try speaks.borrow().send(io, &to, "still");
    try expectHears(io, &socket, "still");
    try net.leaveGroup(io, socket, whole);
    try net.joinGroup(io, socket, one);
    try testing.expectError(error.AlreadyJoined, net.joinGroup(io, socket, whole));
    try speaks.borrow().send(io, &to, "other");
    try expectHeardNothing(io, &socket);
    // Left with no source named, all of the group's sources end.
    try net.leaveGroup(io, socket, whole);
    try testing.expectError(error.NotJoined, net.leaveGroup(io, socket, one));
}

test "a group joined whole takes no single source, and one joined for a source is not joined whole" {
    try backends.onEach(wholeOrOne);
}

test "the interface multicast goes out by is given back to the system" {
    const io = testing.io;
    const chosen: net.SocketOptions = .{ .multicast = .{ .interface = loopback } };
    const none: net.SocketOptions = .{ .multicast = .{ .interface = .none } };
    var four = try net.bind(io, &.{ .ip4 = .loopback(0) }, .{});
    defer four.deinit(io);
    for ([_]net.SocketOptions{ none, chosen, none }) |options| try net.setOptions(io, four.borrow().*, options);
    var six = net.bind(io, &.{ .ip6 = .loopback(0) }, .{}) catch |err| switch (err) {
        error.AddressUnavailable, error.AddressFamilyUnsupported => return error.SkipZigTest,
        else => return err,
    };
    defer six.deinit(io);
    for ([_]net.SocketOptions{ none, chosen }) |options| try net.setOptions(io, six.borrow().*, options);
    if (os.isDarwin()) {
        try testing.expectError(error.OptionUnsupported, net.setOptions(io, six.borrow().*, none));
    } else try net.setOptions(io, six.borrow().*, none);
}
