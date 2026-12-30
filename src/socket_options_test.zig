//! Socket options through `net.connect`, `net.listen` and `net.setOptions`,
//! read back from the kernel, on std's `Io.Threaded` and on a runtime of
//! each backend the system has; a refusal named; a fixed local port shared
//! by `reuse_address`.
const builtin = @import("builtin");
const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const IpAddress = Io.net.IpAddress;

const reactor = @import("reactor.zig");
const net = reactor.net;
const sys = @import("sys/options.zig");
const datagram = @import("testing/datagram.zig");

const small: reactor.Runtime.Options = .{ .max_tasks = 64, .stack_size = .fromRaw(256 << 10), .offload = .none };

const backends: []const reactor.Runtime.Backend = switch (builtin.target.os.tag) {
    .linux => &.{ .io_uring, .epoll },
    .windows => &.{.iocp},
    else => &.{.kqueue},
};

fn ms(n: i64) Io.Timeout {
    return .{ .duration = .{ .raw = .fromMilliseconds(n), .clock = .awake } };
}

const asked: net.SocketOptions = .{
    .nodelay = true,
    .keepalive = .{ .on = .{ .idle = .literal(30), .interval = .literal(5), .count = .literal(4) } },
    .send_buffer = .fromRaw(96 << 10),
    .receive_buffer = .fromRaw(96 << 10),
    // Windows has no traffic class to set (see `SocketOptions`).
    .traffic_class = if (builtin.target.os.tag == .windows) null else 0x20,
};

/// What `asked` reads back as on `handle`, all but the send buffer on a
/// Windows listener, which has none of its own (`net.send_buffer_when_connected`).
/// A buffer reads back at least its size: Linux doubles it.
fn expectAsked(handle: Io.net.Socket.Handle, role: enum { listener, connection }) !void {
    try testing.expect(try sys.get(handle, sys.nodelay) != 0);
    try testing.expect(try sys.get(handle, sys.keepalive) != 0);
    try testing.expectEqual(@as(c_int, 30), try sys.get(handle, sys.keep_idle));
    try testing.expectEqual(@as(c_int, 5), try sys.get(handle, sys.keep_interval));
    try testing.expectEqual(@as(c_int, 4), try sys.get(handle, sys.keep_count));
    if (role == .connection or !net.send_buffer_when_connected) try testing.expect(try sys.get(handle, sys.send_buffer) >= 96 << 10);
    try testing.expect(try sys.get(handle, sys.receive_buffer) >= 96 << 10);
    if (builtin.target.os.tag != .windows) try testing.expectEqual(@as(c_int, 0x20), try sys.get(handle, sys.tos));
}

/// A connect and a listen with every option, each read back; an accepted
/// connection given its own by `setOptions`.
fn everyOption(io: Io) !void {
    // Windows drops a listener's send buffer, so asking for one is refused.
    var listener_asks = asked;
    if (net.send_buffer_when_connected) {
        try testing.expectError(error.OptionUnsupported, net.listen(io, &.{ .ip4 = .loopback(0) }, .{ .socket = asked }));
        listener_asks.send_buffer = null;
    }
    var server = try net.listen(io, &.{ .ip4 = .loopback(0) }, .{ .reuse_address = true, .socket = listener_asks });
    defer server.deinit(io);
    try expectAsked(server.borrow().socket.handle, .listener);
    var connected = try net.connect(io, &server.borrow().socket.address, .{ .socket = asked, .timeout = ms(5000) });
    defer connected.stream.deinit(io);
    try expectAsked(connected.stream.borrow().socket.handle, .connection);
    try testing.expect(connected.stream.borrow().socket.address.getPort() != 0);
    const accepted = try server.borrowMut().accept(io);
    defer accepted.close(io);
    try net.setOptions(io, accepted.socket, .{ .nodelay = false, .keepalive = .off, .send_buffer = .fromRaw(96 << 10) });
    try testing.expectEqual(@as(c_int, 0), try sys.get(accepted.socket.handle, sys.nodelay));
    try testing.expectEqual(@as(c_int, 0), try sys.get(accepted.socket.handle, sys.keepalive));
    try testing.expect(try sys.get(accepted.socket.handle, sys.send_buffer) >= 96 << 10);
}

test "a connect and a listen set every option before they connect and listen, on Threaded" {
    try everyOption(testing.io);
}

test "a connect and a listen set every option before they connect and listen, on every backend" {
    for (backends) |backend| {
        var options = small;
        options.backend = backend;
        var r: reactor.Runtime = undefined;
        r.init(testing.allocator, options) catch |err| switch (err) {
            error.BackendUnavailable => continue,
            else => return err,
        };
        defer r.deinit();
        var task = try r.io().concurrent(everyOption, .{r.io()});
        try task.await(r.io());
    }
}

test "IPv6 takes its traffic class as IPV6_TCLASS" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var server = (IpAddress{ .ip6 = .loopback(0) }).listen(io, .{}) catch |err| switch (err) {
        error.AddressUnavailable, error.AddressFamilyUnsupported => return error.SkipZigTest,
        else => return err,
    };
    defer server.deinit(io);
    var connected = try net.connect(io, &server.socket.address, .{ .socket = .{ .traffic_class = 0x48 } });
    defer connected.stream.deinit(io);
    try testing.expectEqual(@as(c_int, 0x48), try sys.get(connected.stream.borrow().socket.handle, sys.tclass));
}

test "an option the system has none of is OptionUnsupported, and fails the connect" {
    const io = testing.io;
    var server = try (IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer server.deinit(io);
    const stream = try server.socket.address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    try testing.expectError(error.OptionUnsupported, sys.set(stream.socket.handle, .{ .level = sys.keepalive.?.level, .name = 0x7ff0 }, 1));
    if (builtin.target.os.tag == .windows) {
        try testing.expectError(error.OptionUnsupported, net.setOptions(io, stream.socket, .{ .traffic_class = 0x20 }));
        try testing.expectError(error.OptionUnsupported, net.connect(io, &server.socket.address, .{ .socket = .{ .traffic_class = 0x20 } }));
    }
}

test "an option of TCP's is OptionUnsupported on a Unix socket, which takes its buffers" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest; // AFD's answer for a Unix socket is the driver's own, and no page of its says which
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [64]u8 = undefined;
    const address = try Io.net.UnixAddress.init(try std.mem.print(&buffer, ".zig-cache/tmp/{s}/o.sock", .{&tmp.sub_path}));
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const stream = try address.connect(io);
    defer stream.close(io);
    try testing.expectError(error.OptionUnsupported, net.setOptions(io, stream.socket, .{ .nodelay = true }));
    try net.setOptions(io, stream.socket, .{ .send_buffer = .fromRaw(32 << 10), .receive_buffer = .fromRaw(32 << 10) });
}

test "a fixed local port binds twice with reuse_address, and is AddressUnavailable without it" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest; // Windows shares a port only with SO_REUSEADDR set by each, and refuses a second active bind to one port and peer
    const io = testing.io;
    var first_server = try (IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer first_server.deinit(io);
    var second_server = try (IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer second_server.deinit(io);
    var first = try net.connect(io, &first_server.socket.address, .{ .local_address = .{ .ip4 = .loopback(0) }, .reuse_address = true });
    defer first.stream.deinit(io);
    const port = first.stream.borrow().socket.address.getPort();
    var local: IpAddress = .{ .ip4 = .loopback(port) };
    var second = try net.connect(io, &second_server.socket.address, .{ .local_address = local, .reuse_address = true });
    defer second.stream.deinit(io);
    try testing.expectEqual(port, second.stream.borrow().socket.address.getPort());
    local = .{ .ip4 = .loopback(port) };
    try testing.expectError(error.AddressUnavailable, net.connect(io, &second_server.socket.address, .{ .local_address = local }));
}

/// A second connection between one port and one peer.
fn connectsTwice(io: Io) !void {
    var server = try (IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer server.deinit(io);
    var first = try net.connect(io, &server.socket.address, .{ .local_address = .{ .ip4 = .loopback(0) }, .reuse_address = true });
    defer first.stream.deinit(io);
    const local: IpAddress = .{ .ip4 = .loopback(first.stream.borrow().socket.address.getPort()) };
    try testing.expectError(error.AddressUnavailable, net.connect(io, &server.socket.address, .{ .local_address = local, .reuse_address = true }));
}

test "a fixed local port already connected to the peer is AddressUnavailable, on Threaded and on a runtime" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest; // Windows refuses the bind itself
    try connectsTwice(testing.io);
    for (backends) |backend| {
        var runtime: reactor.Runtime = undefined;
        var options = small;
        options.backend = backend;
        runtime.init(testing.allocator, options) catch |err| switch (err) {
            error.BackendUnavailable => continue,
            else => |e| return e,
        };
        defer runtime.deinit();
        var task = try runtime.io().concurrent(connectsTwice, .{runtime.io()});
        try task.await(runtime.io());
    }
}

test "Windows' refusals of a connect have the names POSIX's have" {
    const refused = @import("sys/dial.zig").refused;
    try testing.expectEqual(error.Timeout, refused(.IO_TIMEOUT));
    try testing.expectEqual(error.HostUnreachable, refused(.HOST_UNREACHABLE));
    try testing.expectEqual(error.NetworkUnreachable, refused(.NETWORK_UNREACHABLE));
    try testing.expectEqual(error.AddressUnavailable, refused(.ADDRESS_ALREADY_EXISTS));
    try testing.expectEqual(error.ConnectionRefused, refused(.CONNECTION_REFUSED));
    try testing.expectEqual(error.ConnectionResetByPeer, refused(.CONNECTION_RESET));
    try testing.expectEqual(error.AccessDenied, refused(.ACCESS_DENIED));
    try testing.expectEqual(error.AccessDenied, refused(.NETWORK_ACCESS_DENIED));
    try testing.expectEqual(error.AddressUnavailable, refused(.INVALID_ADDRESS_COMPONENT));
    try testing.expectEqual(error.AddressFamilyUnsupported, refused(.PROTOCOL_NOT_SUPPORTED));
}

test "a firewall's refusal of a connect is AccessDenied, and of a Unix socket's PermissionDenied" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest; // Windows' statuses are above
    const dial = @import("sys/dial.zig");
    try testing.expectEqual(error.AccessDenied, dial.refusedPosix(.PERM));
    try testing.expectEqual(error.AccessDenied, dial.refusedPosix(.ACCES));
    try testing.expectEqual(error.AddressUnavailable, dial.refusedPosix(.ADDRNOTAVAIL));
    try testing.expectEqual(error.AddressFamilyUnsupported, dial.refusedPosix(.AFNOSUPPORT));
    try testing.expectEqual(error.PermissionDenied, dial.refusedUnix(.PERM));
    try testing.expectEqual(error.AccessDenied, dial.refusedUnix(.ACCES));
    try testing.expectEqual(error.FileNotFound, dial.refusedUnix(.NOENT));
}

test "on Darwin and the BSDs a socket given its options never raises SIGPIPE, an accepted one once it is given them" {
    if (sys.no_sigpipe == null) return error.SkipZigTest;
    const io = testing.io;
    var server = try (IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer server.deinit(io);
    var connected = try net.connect(io, &server.socket.address, .{ .socket = .{ .nodelay = true } });
    defer connected.stream.deinit(io);
    try testing.expect(try sys.get(connected.stream.borrow().socket.handle, sys.no_sigpipe) != 0);
    const accepted = try server.accept(io);
    defer accepted.close(io);
    try testing.expectEqual(@as(c_int, 0), try sys.get(accepted.socket.handle, sys.no_sigpipe));
    try net.setOptions(io, accepted.socket, .{});
    try testing.expect(try sys.get(accepted.socket.handle, sys.no_sigpipe) != 0);
}

test "a connect asking only for nodelay and keepalive goes through the Io's own connect, and one asking for a buffer does not" {
    const Counting = struct {
        var connects: std.atomic.Value(u32) = .init(0);
        fn connect(userdata: ?*anyopaque, address: *const IpAddress, options: IpAddress.ConnectOptions) IpAddress.ConnectError!Io.net.Socket {
            _ = userdata;
            _ = connects.fetchAdd(1, .monotonic);
            return testing.io.vtable.netConnectIp(testing.io.userdata, address, options);
        }
    };
    const Layer = @import("shakedown").Layer(u8, .{ .netConnectIp = Counting.connect });
    var layer: Layer = .init(testing.io, 0);
    const io = layer.io();
    var server = try (IpAddress{ .ip4 = .loopback(0) }).listen(testing.io, .{});
    defer server.deinit(testing.io);
    var light = try net.connect(io, &server.socket.address, .{ .socket = .{ .nodelay = true, .keepalive = .{ .on = .{ .idle = .literal(30) } } } });
    defer light.stream.deinit(testing.io);
    try testing.expectEqual(@as(u32, 1), Counting.connects.load(.monotonic));
    try testing.expect(try sys.get(light.stream.borrow().socket.handle, sys.nodelay) != 0);
    try testing.expectEqual(@as(c_int, 30), try sys.get(light.stream.borrow().socket.handle, sys.keep_idle));
    var buffered = try net.connect(io, &server.socket.address, .{ .socket = .{ .nodelay = true, .receive_buffer = .fromRaw(96 << 10) } });
    defer buffered.stream.deinit(testing.io);
    try testing.expectEqual(@as(u32, 1), Counting.connects.load(.monotonic));
}

/// The loopback interface: its index is 1 on every system reactor runs on.
const loopback: Io.net.Interface = .{ .index = 1 };

fn listenedTwice(io: Io, address: IpAddress, first_asks: net.ListenOptions, second_asks: net.ListenOptions) !void {
    var first = try net.listen(io, &address, first_asks);
    defer first.deinit(io);
    var second = try net.listen(io, &first.borrow().socket.address, second_asks);
    second.deinit(io);
}

test "a listener's port is shared by share_port, and by reuse_address only where share_port does not refuse it" {
    const io = testing.io;
    const address: IpAddress = .{ .ip4 = .loopback(0) };
    try listenedTwice(io, address, .{ .share_port = true }, .{ .share_port = true });
    try listenedTwice(io, address, .{ .reuse_address = true }, .{ .reuse_address = true });
    try testing.expectError(error.AddressInUse, listenedTwice(io, address, .{ .reuse_address = true, .share_port = false }, .{ .reuse_address = true, .share_port = false }));
    try testing.expectError(error.AddressInUse, listenedTwice(io, address, .{ .share_port = false }, .{ .share_port = false }));
    // With no word on it the port is as the Io has it, and std's Threaded shares every one on Windows.
    if (builtin.target.os.tag != .windows) try testing.expectError(error.AddressInUse, listenedTwice(io, address, .{}, .{}));
    // Nor does the second get in by asking to share: Windows names that its own way.
    const refused = if (builtin.target.os.tag == .windows) error.AccessDenied else error.AddressInUse;
    try testing.expectError(refused, listenedTwice(io, address, .{ .reuse_address = true, .share_port = false }, .{ .reuse_address = true, .share_port = true }));
}

test "a listener that shares no port binds again at once after its connections" {
    const io = testing.io;
    const asks: net.ListenOptions = .{ .reuse_address = true, .share_port = false };
    var first = try net.listen(io, &.{ .ip4 = .loopback(0) }, asks);
    const address = first.borrow().socket.address;
    {
        defer first.deinit(io);
        var connected = try net.connect(io, &address, .{});
        defer connected.stream.deinit(io);
        // Closed here first, the connection waits out its time on this port.
        const accepted = try first.borrowMut().accept(io);
        accepted.close(io);
    }
    var second = try net.listen(io, &address, asks);
    second.deinit(io);
}

test "an IPv6 listener with ip6_only leaves the port to an IPv4 one, and hears no IPv4" {
    const io = testing.io;
    // The system gives a port nobody has over IPv6; over IPv4 somebody may.
    for (0..32) |_| {
        var six = net.listen(io, &.{ .ip6 = .unspecified(0) }, .{ .ip6_only = true }) catch |err| switch (err) {
            error.AddressUnavailable, error.AddressFamilyUnsupported => return error.SkipZigTest,
            else => return err,
        };
        defer six.deinit(io);
        const port = six.borrow().socket.address.getPort();
        try testing.expect(try sys.get(six.borrow().socket.handle, sys.ip6_only) != 0);
        var four = net.listen(io, &.{ .ip4 = .unspecified(port) }, .{}) catch |err| switch (err) {
            error.AddressInUse => continue,
            else => return err,
        };
        defer four.deinit(io);
        var connected = try net.connect(io, &.{ .ip4 = .loopback(port) }, .{ .timeout = ms(5000) });
        defer connected.stream.deinit(io);
        const accepted = try four.borrowMut().accept(io);
        accepted.close(io);
        return;
    }
    return error.TestUnexpectedResult;
}

test "an IPv6 listener without ip6_only takes IPv4's connections too" {
    const io = testing.io;
    var both = net.listen(io, &.{ .ip6 = .unspecified(0) }, .{ .ip6_only = false }) catch |err| switch (err) {
        error.AddressUnavailable, error.AddressFamilyUnsupported => return error.SkipZigTest,
        else => return err,
    };
    defer both.deinit(io);
    var connected = try net.connect(io, &.{ .ip4 = .loopback(both.borrow().socket.address.getPort()) }, .{ .timeout = ms(5000) });
    defer connected.stream.deinit(io);
    const accepted = try both.borrowMut().accept(io);
    accepted.close(io);
}

test "ip6_only is OptionUnsupported at an IPv4 address" {
    const io = testing.io;
    try testing.expectError(error.OptionUnsupported, net.listen(io, &.{ .ip4 = .loopback(0) }, .{ .ip6_only = true }));
    if (builtin.target.os.tag == .windows) try testing.expectError(error.OptionUnsupported, net.bind(io, &.{ .ip4 = .loopback(0) }, .{ .ip6_only = true }));
}

fn boundIp6Only(io: Io) anyerror!void {
    const socket = (IpAddress{ .ip6 = .unspecified(0) }).bind(io, .{ .mode = .dgram, .ip6_only = true }) catch |err| switch (err) {
        error.AddressUnavailable, error.AddressFamilyUnsupported => return error.SkipZigTest,
        else => return err,
    };
    defer socket.close(io);
    try testing.expect(try sys.get(socket.handle, sys.ip6_only) != 0);
    const other = try (IpAddress{ .ip6 = .unspecified(0) }).bind(io, .{ .mode = .dgram, .ip6_only = false });
    defer other.close(io);
    try testing.expectEqual(@as(c_int, 0), try sys.get(other.handle, sys.ip6_only));
}

test "a runtime's own bind keeps ip6_only" {
    const each = @import("testing/backends.zig");
    try each.onRuntimes(boundIp6Only);
}

test "a time to live is set on a listener, a connection and a datagram socket" {
    const io = testing.io;
    const asks: net.SocketOptions = .{ .ttl = .literal(7) };
    var server = try net.listen(io, &.{ .ip4 = .loopback(0) }, .{ .socket = asks });
    defer server.deinit(io);
    try testing.expectEqual(@as(c_int, 7), try sys.get(server.borrow().socket.handle, sys.ttl4));
    var connected = try net.connect(io, &server.borrow().socket.address, .{ .socket = asks });
    defer connected.stream.deinit(io);
    try testing.expectEqual(@as(c_int, 7), try sys.get(connected.stream.borrow().socket.handle, sys.ttl4));
    var socket = net.bind(io, &.{ .ip6 = .loopback(0) }, .{ .socket = asks }) catch |err| switch (err) {
        error.AddressUnavailable, error.AddressFamilyUnsupported => return,
        else => return err,
    };
    defer socket.deinit(io);
    try testing.expectEqual(@as(c_int, 7), try sys.get(socket.borrow().handle, sys.ttl6));
}

/// Whether a listener restricted to `interface` takes a connection made on
/// this machine's loopback.
fn takesLoopback(io: Io, interface: Io.net.Interface) !bool {
    var server = try net.listen(io, &.{ .ip4 = .unspecified(0) }, .{ .interface = interface });
    defer server.deinit(io);
    var connected = net.connect(io, &.{ .ip4 = .loopback(server.borrow().socket.address.getPort()) }, .{ .timeout = ms(500) }) catch |err| switch (err) {
        error.Timeout, error.ConnectionRefused => return false,
        else => return err,
    };
    connected.stream.deinit(io);
    return true;
}

test "a listener on one interface takes its connections and no other's" {
    const io = testing.io;
    if (builtin.target.os.tag != .linux and !builtin.target.os.tag.isDarwin()) {
        try testing.expectError(error.OptionUnsupported, net.listen(io, &.{ .ip4 = .unspecified(0) }, .{ .interface = loopback }));
        return;
    }
    try testing.expect(try takesLoopback(io, loopback));
    // Another interface that is there: the first of the few that machines have.
    for (2..64) |index| {
        const other = takesLoopback(io, .{ .index = @intCast(index) }) catch |err| switch (err) {
            error.AddressUnavailable => continue,
            else => return err,
        };
        return testing.expect(!other);
    }
}

fn hearsLoopback(io: Io, interface: Io.net.Interface) !bool {
    var socket = try net.bind(io, &.{ .ip4 = .unspecified(0) }, .{ .interface = interface });
    defer socket.deinit(io);
    const sender = try (IpAddress{ .ip4 = .loopback(0) }).bind(io, .{ .mode = .dgram });
    defer sender.close(io);
    try sender.send(io, &.{ .ip4 = .loopback(socket.borrow().address.getPort()) }, "said");
    var buffer: [8]u8 = undefined;
    return try datagram.receive(io, socket.borrow(), &buffer, 500) != null;
}

test "a datagram socket on one interface hears it, and on Linux and Windows no other" {
    const io = testing.io;
    if (builtin.target.os.tag == .freebsd or builtin.target.os.tag == .netbsd) {
        try testing.expectError(error.OptionUnsupported, net.bind(io, &.{ .ip4 = .unspecified(0) }, .{ .interface = loopback }));
        return;
    }
    try testing.expect(try hearsLoopback(io, loopback));
    if (builtin.target.os.tag.isDarwin()) return; // macOS hears every interface
    for (2..64) |index| {
        const other = hearsLoopback(io, .{ .index = @intCast(index) }) catch |err| switch (err) {
            error.AddressUnavailable, error.OptionUnsupported => continue,
            else => return err,
        };
        return testing.expect(!other);
    }
}
