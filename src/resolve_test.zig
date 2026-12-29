//! Bounded DNS parsing and a local resolver: no external DNS or config changes.
const builtin = @import("builtin");
const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const stub = @import("ops/resolve.zig");
const shakedown = @import("shakedown");
const reactor = @import("reactor.zig");
const sys_socket = @import("sys/socket.zig");
const afd = @import("sys/afd.zig");

fn response(buffer: []u8, query: []const u8, count: u16) []u8 {
    const header_len = query.len - 11;
    @memcpy(buffer[0..header_len], query[0..header_len]);
    buffer[2] = 0x81;
    buffer[3] = 0x80;
    std.mem.writeInt(u16, buffer[6..8], count, .big);
    buffer[11] = 0;
    var i = header_len;
    for (0..count) |n| {
        @memcpy(buffer[i..][0..12], &[_]u8{ 0xc0, 12, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4 });
        @memcpy(buffer[i + 12 ..][0..4], &[_]u8{ 127, 0, 0, @as(u8, @intCast(n % 255)) });
        i += 16;
    }
    return buffer[0..i];
}

test "DNS keeps a bounded answer and validates its id and question" {
    var query_buffer: [288]u8 = undefined;
    const query = try stub.makeQuery(&query_buffer, "bounded.example", 1, 123);
    var packet: [4096]u8 = undefined;
    const reply = response(&packet, query, 100);
    try testing.expect(stub.matches(reply, query));
    var addresses: [16]Io.net.IpAddress = undefined;
    try testing.expectEqual(@as(usize, 16), try stub.answers(reply, "bounded.example", 1, 80, &addresses));
    try testing.expectEqual(@as(u16, 80), addresses[0].getPort());
    reply[0] ^= 1;
    try testing.expect(!stub.matches(reply, query));
    reply[0] ^= 1;
    reply[13] ^= 1;
    try testing.expect(!stub.matches(reply, query));
}

test "DNS rejects compression loops and unrelated answer owners" {
    var qbuf: [288]u8 = undefined;
    const q = try stub.makeQuery(&qbuf, "wanted.example", 1, 10);
    var packet: [512]u8 = undefined;
    const reply = response(&packet, q, 1);
    const answer = q.len - 11;
    reply[answer + 1] = @intCast(answer); // self-referential compression pointer
    var addresses: [1]Io.net.IpAddress = undefined;
    try testing.expectError(error.InvalidPacket, stub.answers(reply, "wanted.example", 1, 80, &addresses));
    reply[answer + 1] = 12;
    try testing.expectError(error.UnknownHostName, stub.answers(reply, "other.example", 1, 80, &addresses));
}

test "a reply's response code is named as std names a lookup's failure: NXDOMAIN and NODATA no such name, the rest the server's" {
    var qbuf: [288]u8 = undefined;
    const q = try stub.makeQuery(&qbuf, "named.example", 1, 11);
    var packet: [512]u8 = undefined;
    var addresses: [1]Io.net.IpAddress = undefined;
    // NODATA: the name is there, with no record of the family.
    try testing.expectError(error.UnknownHostName, stub.answers(response(&packet, q, 0), "named.example", 1, 80, &addresses));
    const reply = response(&packet, q, 1);
    reply[3] = 0x83; // NXDOMAIN
    try testing.expectError(error.UnknownHostName, stub.answers(reply, "named.example", 1, 80, &addresses));
    for ([_]u8{ 1, 2, 4, 5 }) |code| { // FORMERR, SERVFAIL, NOTIMP, REFUSED
        reply[3] = 0x80 | code;
        try testing.expectError(error.NameServerFailure, stub.answers(reply, "named.example", 1, 80, &addresses));
    }
}

test "getaddrinfo's and Winsock's codes are named as std names a lookup's failure" {
    const getaddrinfo = @import("sys/getaddrinfo.zig");
    if (getaddrinfo.available) {
        try testing.expectEqual(error.UnknownHostName, getaddrinfo.failure(.NONAME));
        try testing.expectEqual(error.NameServerFailure, getaddrinfo.failure(.AGAIN));
        try testing.expectEqual(error.NameServerFailure, getaddrinfo.failure(.FAIL));
        try testing.expectEqual(error.SystemResources, getaddrinfo.failure(.MEMORY));
        inline for (.{ "NODATA", "ADDRFAMILY" }) |name| {
            if (@hasField(std.c.EAI, name)) try testing.expectEqual(error.UnknownHostName, getaddrinfo.failure(@field(std.c.EAI, name)));
        }
    }
    if (@import("builtin").target.os.tag == .windows) {
        const windows = @import("sys/lookup_windows.zig");
        try testing.expectEqual(error.UnknownHostName, windows.failure(11001)); // WSAHOST_NOT_FOUND
        try testing.expectEqual(error.UnknownHostName, windows.failure(11004)); // WSANO_DATA
        try testing.expectEqual(error.NameServerFailure, windows.failure(11002)); // WSATRY_AGAIN
        try testing.expectEqual(error.NameServerFailure, windows.failure(11003)); // WSANO_RECOVERY
        try testing.expectEqual(error.SystemResources, windows.failure(10055)); // WSAENOBUFS
    }
}

test "Winsock's canonical name is taken where it fits the caller's buffer, and is none where it does not" {
    const lookup_windows = @import("sys/lookup_windows.zig");
    var buffer: [254]u8 = undefined;
    const name = std.unicode.utf8ToUtf16LeStringLiteral("canonical.example");
    try testing.expectEqualStrings("canonical.example", lookup_windows.canonicalIn(&buffer, name).?.bytes);
    const long: [300]u16 = @splat('a');
    try testing.expect(lookup_windows.canonicalIn(&buffer, &long) == null);
    // Three bytes of UTF-8 each: more than fit, though their number does.
    const wide: [100]u16 = @splat(0x4e2d);
    try testing.expect(lookup_windows.canonicalIn(&buffer, &wide) == null);
    try testing.expect(lookup_windows.canonicalIn(&buffer, &.{}) == null);
}

test "resolv.conf absent means the local server; there but unreadable, or a cancel, is said so" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const FaultIo = shakedown.FaultIo;
    for ([_]struct { fault: anyerror, want: anyerror }{
        .{ .fault = error.AccessDenied, .want = error.DetectingNetworkConfigurationFailed },
        .{ .fault = error.Canceled, .want = error.Canceled },
    }) |case| {
        const faults = try FaultIo.init(testing.allocator, testing.io, .{ .plan = &.{
            .{ .at = .{ .nth = .{ .call = .dirOpenFile, .n = 1 } }, .fault = if (case.fault == error.Canceled) .cancel else .{ .fail = case.fault } },
        } });
        defer faults.deinit();
        try testing.expectError(case.want, stub.Config.read(faults.io()));
    }
    const absent = try FaultIo.init(testing.allocator, testing.io, .{ .plan = &.{
        .{ .at = .{ .nth = .{ .call = .dirOpenFile, .n = 1 } }, .fault = .{ .fail = error.FileNotFound } },
    } });
    defer absent.deinit();
    const config = try stub.Config.read(absent.io());
    try testing.expectEqual(@as(usize, 1), config.server_count);
    try testing.expectEqual(@as(u16, 53), config.servers[0].getPort());
}

test "DNS configuration honors bounds search and rotation" {
    var config: stub.Config = .{};
    config.line("nameserver 127.0.0.1");
    config.line("nameserver ::1");
    config.line("nameserver 127.0.0.2");
    config.line("nameserver 127.0.0.3");
    config.line("search example.test local.test");
    config.line("options ndots:3 timeout:0 attempts:0 rotate");
    try testing.expectEqual(@as(usize, 3), config.server_count);
    try testing.expectEqualStrings("example.test local.test", config.search[0..config.search_len]);
    try testing.expectEqual(@as(u8, 3), config.ndots.raw());
    try testing.expectEqual(@as(u8, 1), config.attempts.raw());
    try testing.expectEqual(@as(u8, 1), config.timeout.raw());
    config.line("options ndots:40 timeout:200 attempts:99");
    try testing.expectEqual(@as(u8, 15), config.ndots.raw());
    try testing.expectEqual(@as(u8, 10), config.attempts.raw());
    try testing.expectEqual(@as(u8, 60), config.timeout.raw());
    try testing.expect(config.rotate);
}

fn serve(io: Io, socket: Io.net.Socket) !void {
    var query: [512]u8 = undefined;
    const message = try socket.receive(io, &query);
    var packet: [512]u8 = undefined;
    const reply = response(&packet, message.data, 3);
    // A mismatched id must be ignored while the valid answer remains pending.
    reply[0] ^= 1;
    try socket.send(io, &message.from, reply);
    reply[0] ^= 1;
    try socket.send(io, &message.from, reply);
}

test "DNS queries a local server and ignores a mismatched reply" {
    const io = testing.io;
    const socket = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).bind(io, .{ .mode = .dgram });
    defer socket.close(io);
    var config: stub.Config = .{};
    config.servers[0] = socket.address;
    config.server_count = 1;
    var server = try io.concurrent(serve, .{ io, socket });
    defer server.cancel(io) catch {};
    var addresses: [2]Io.net.IpAddress = undefined;
    try testing.expectEqual(@as(usize, 2), try stub.query(io, "local.example", 80, .ip4, &addresses, &config));
    try server.await(io);
}

test "DNS follows as many compression pointers for a name as it can have labels, and no more" {
    var qbuf: [288]u8 = undefined;
    const q = try stub.makeQuery(&qbuf, "wanted.example", 1, 10);
    var packet: [512]u8 = undefined;
    const reply = response(&packet, q, 1);
    // The answer's owner points past the answer, to pointers each to the next
    // and the last to the question's name: with its own, `pointers` in all.
    const chain = reply.len;
    const owner = q.len - 11;
    std.mem.writeInt(u16, packet[owner..][0..2], @intCast(0xc000 | chain), .big);
    for ([_]usize{ 127, 128 }) |pointers| {
        for (1..pointers) |i| {
            const at = chain + 2 * (i - 1);
            const next = if (i == pointers - 1) 12 else at + 2;
            std.mem.writeInt(u16, packet[at..][0..2], @intCast(0xc000 | next), .big);
        }
        var addresses: [1]Io.net.IpAddress = undefined;
        const found = stub.answers(packet[0 .. chain + 2 * (pointers - 1)], "wanted.example", 1, 80, &addresses);
        if (pointers == 127) try testing.expectEqual(1, try found) else try testing.expectError(error.InvalidPacket, found);
    }
}

test "DNS rejects reserved label encodings" {
    var qbuf: [288]u8 = undefined;
    const q = try stub.makeQuery(&qbuf, "wanted.example", 1, 10);
    var packet: [512]u8 = undefined;
    const reply = response(&packet, q, 1);
    reply[q.len - 11] = 0x40;
    var addresses: [1]Io.net.IpAddress = undefined;
    try testing.expectError(error.InvalidPacket, stub.answers(reply, "wanted.example", 1, 80, &addresses));
}

fn cnameResponse(buffer: []u8, query: []const u8, target: []const u8) ![]u8 {
    const header_len = query.len - 11;
    @memcpy(buffer[0..header_len], query[0..header_len]);
    buffer[2] = 0x81;
    buffer[3] = 0x80;
    std.mem.writeInt(u16, buffer[6..8], 1, .big);
    buffer[11] = 0;
    var encoded: [288]u8 = undefined;
    const target_query = try stub.makeQuery(&encoded, target, 1, 0);
    const name_len = target_query.len - 27;
    @memcpy(buffer[header_len..][0..12], &[_]u8{ 0xc0, 12, 0, 5, 0, 1, 0, 0, 0, 60, 0, 0 });
    std.mem.writeInt(u16, buffer[header_len + 10 ..][0..2], @intCast(name_len), .big);
    @memcpy(buffer[header_len + 12 ..][0..name_len], target_query[12..][0..name_len]);
    return buffer[0 .. header_len + 12 + name_len];
}

fn serveCname(io: Io, socket: Io.net.Socket, target: []const u8) !void {
    var query: [512]u8 = undefined;
    var packet: [512]u8 = undefined;
    const first = try socket.receive(io, &query);
    try socket.send(io, &first.from, try cnameResponse(&packet, first.data, target));
    const second = try socket.receive(io, &query);
    var expected: [288]u8 = undefined;
    const q = try stub.makeQuery(&expected, target, 1, std.mem.readInt(u16, second.data[0..2], .big));
    try testing.expectEqualSlices(u8, q, second.data);
    try socket.send(io, &second.from, response(&packet, second.data, 2));
}

test "DNS follows a CNAME-only reply and retains the canonical name" {
    const io = testing.io;
    const socket = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).bind(io, .{ .mode = .dgram });
    defer socket.close(io);
    var config: stub.Config = .{};
    config.servers[0] = socket.address;
    config.server_count = 1;
    // An alias may name what is no host name: its addresses are the lookup's
    // all the same, and there is no canonical name to give.
    for ([_][]const u8{ "canonical.example", "a_b.cdn.example" }, [_][]const u8{ "canonical.example", "" }) |target, want| {
        var server = try io.concurrent(serveCname, .{ io, socket, target });
        defer server.cancel(io) catch {};
        var addresses: [2]Io.net.IpAddress = undefined;
        var canonical: stub.Name = .{};
        try testing.expectEqual(@as(usize, 2), try stub.queryNamed(io, "alias.example", 80, .ip4, &addresses, &config, &canonical));
        try testing.expectEqualStrings(want, canonical.bytes[0..canonical.len]);
        try server.await(io);
    }
}

/// `query`'s question answered with `records`, `count` of them, as they stand.
fn answered(buffer: []u8, query: []const u8, count: u16, records: []const u8) []u8 {
    const header = response(buffer, query, 0);
    std.mem.writeInt(u16, buffer[6..8], count, .big);
    @memcpy(buffer[header.len..][0..records.len], records);
    return buffer[0 .. header.len + records.len];
}

test "DNS finds the address behind an alias with an underscore in its name, in one reply" {
    var qbuf: [288]u8 = undefined;
    const q = try stub.makeQuery(&qbuf, "www.example", 1, 10);
    var packet: [512]u8 = undefined;
    // The question's "example" is at 16; the alias's name follows its record's
    // twelve bytes, and the address is that name's.
    const alias_at: u8 = @intCast(q.len - 11 + 12);
    const records = [_]u8{ 0xc0, 12, 0, 5, 0, 1, 0, 0, 0, 60, 0, 10 } ++ "\x03a_b\x03cdn".* ++ [_]u8{ 0xc0, 16 } ++
        [_]u8{ 0xc0, alias_at, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 192, 0, 2, 4 };
    const reply = answered(&packet, q, 2, &records);
    var addresses: [2]Io.net.IpAddress = undefined;
    try testing.expectEqual(1, try stub.answers(reply, "www.example", 1, 80, &addresses));
    try testing.expectEqual([4]u8{ 192, 0, 2, 4 }, addresses[0].ip4.bytes);
}

test "DNS tells a dot inside a label from one between two" {
    var qbuf: [288]u8 = undefined;
    const q = try stub.makeQuery(&qbuf, "w.x.example", 1, 10);
    var packet: [512]u8 = undefined;
    const record = "\x03w.x\x07example\x00".* ++ [_]u8{ 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 192, 0, 2, 4 };
    var addresses: [1]Io.net.IpAddress = undefined;
    try testing.expectError(error.UnknownHostName, stub.answers(answered(&packet, q, 1, &record), "w.x.example", 1, 80, &addresses));
}

test "DNS takes a name of 255 bytes, its lengths and the root counted, and none longer" {
    var qbuf: [288]u8 = undefined;
    // 127 labels of one letter are 254 bytes, and the root's one more.
    var text: [254]u8 = undefined;
    for (&text, 0..) |*c, i| c.* = if (i % 2 == 0) 'a' else '.';
    const longest = text[0..253];
    const q = try stub.makeQuery(&qbuf, longest, 1, 10);
    try testing.expectEqual(12 + 255 + 4 + 11, q.len);
    var packet: [512]u8 = undefined;
    var addresses: [1]Io.net.IpAddress = undefined;
    try testing.expectEqual(1, try stub.answers(response(&packet, q, 1), longest, 1, 80, &addresses));
    text[253] = 'a';
    try testing.expectError(error.InvalidPacket, stub.makeQuery(&qbuf, &text, 1, 10));
}

fn serveTruncated(io: Io, socket: Io.net.Socket) !void {
    var query: [512]u8 = undefined;
    const message = try socket.receive(io, &query);
    var packet: [512]u8 = undefined;
    const reply = response(&packet, message.data, 0);
    reply[2] |= 2;
    try socket.send(io, &message.from, reply);
}

fn serveTcp(io: Io, server: *Io.net.Server) !void {
    const stream = try server.accept(io);
    defer stream.close(io);
    var storage: [512]u8 = undefined;
    var reader = stream.reader(io, &storage);
    var prefix: [2]u8 = undefined;
    try reader.interface.readSliceAll(&prefix);
    const len = std.mem.readInt(u16, &prefix, .big);
    if (len > 512) return error.TestUnexpectedResult;
    var query: [512]u8 = undefined;
    try reader.interface.readSliceAll(query[0..len]);
    var packet: [512]u8 = undefined;
    const reply = response(&packet, query[0..len], 2);
    std.mem.writeInt(u16, &prefix, @intCast(reply.len), .big);
    var output: [512]u8 = undefined;
    var writer = stream.writer(io, &output);
    try writer.interface.writeAll(&prefix);
    try writer.interface.writeAll(reply);
    try writer.interface.flush();
}

/// A TCP listener and a UDP socket on one loopback port, as a name server
/// answers on. The system picks the TCP port; the same UDP port may be
/// someone else's, in use or held to itself or kept back by the system,
/// and then another is tried.
fn bothOnOnePort(io: Io) !struct { Io.net.Server, Io.net.Socket } {
    var tries: u32 = 0;
    while (true) : (tries += 1) {
        var server = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{ .reuse_address = true });
        const udp = bindDatagram(io, &server.socket.address) catch |err| {
            server.deinit(io);
            if ((err == error.AddressInUse or err == error.AccessDenied) and tries < 64) continue;
            return err;
        };
        return .{ server, udp };
    }
}

/// A datagram socket bound to `address`. On Windows through reactor's own
/// bind, which names a port another socket holds `AddressInUse` and one the
/// system keeps back `AccessDenied`, where std 0.17's, under `testing.io`,
/// calls both `Unexpected`.
fn bindDatagram(io: Io, address: *const Io.net.IpAddress) Io.net.IpAddress.BindError!Io.net.Socket {
    if (comptime builtin.target.os.tag == .windows) return sys_socket.bindIp(address, .{ .mode = .dgram });
    return address.bind(io, .{ .mode = .dgram });
}

test "a datagram port another socket holds to itself is AddressInUse at the bind the name server tests take" {
    // AFD's calls exist only there.
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const ws2_32 = std.os.windows.ws2_32;
    const holder = try afd.open(ws2_32.AF.INET, .dgram, .udp);
    defer sys_socket.close(holder);
    const held = try afd.bind(holder, &.{ .ip4 = .loopback(0) }, .exclusive);
    try testing.expectError(error.AddressInUse, bindDatagram(testing.io, &held));
}

test "DNS retries a truncated UDP answer over TCP" {
    const io = testing.io;
    var server, const udp = try bothOnOnePort(io);
    defer server.deinit(io);
    defer udp.close(io);
    var config: stub.Config = .{};
    config.servers[0] = udp.address;
    config.server_count = 1;
    var datagram = try io.concurrent(serveTruncated, .{ io, udp });
    defer datagram.cancel(io) catch {};
    var stream = try io.concurrent(serveTcp, .{ io, &server });
    defer stream.cancel(io) catch {};
    var addresses: [2]Io.net.IpAddress = undefined;
    try testing.expectEqual(@as(usize, 2), try stub.query(io, "truncated.example", 80, .ip4, &addresses, &config));
    try datagram.await(io);
    try stream.await(io);
}

const Failure = enum { refused, servfail, malformed, truncated };

/// Answers one query with a failure; `truncated` has nobody on its TCP port.
fn serveFailure(io: Io, socket: Io.net.Socket, how: Failure) !void {
    var query: [512]u8 = undefined;
    const message = try socket.receive(io, &query);
    var packet: [512]u8 = undefined;
    const reply = response(&packet, message.data, 1);
    switch (how) {
        .refused => reply[3] = 0x85,
        .servfail => reply[3] = 0x82,
        .malformed => reply[message.data.len - 11] = 0x40, // a label encoding DNS keeps back
        .truncated => reply[2] |= 2,
    }
    try socket.send(io, &message.from, reply);
}

test "DNS asks the next server when one answers with a failure" {
    const io = testing.io;
    for (std.enums.values(Failure)) |how| {
        const failing = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).bind(io, .{ .mode = .dgram });
        defer failing.close(io);
        const answering = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).bind(io, .{ .mode = .dgram });
        defer answering.close(io);
        var config: stub.Config = .{};
        config.servers[0] = failing.address;
        config.servers[1] = answering.address;
        config.server_count = 2;
        var first = try io.concurrent(serveFailure, .{ io, failing, how });
        defer first.cancel(io) catch {};
        var second = try io.concurrent(serve, .{ io, answering });
        defer second.cancel(io) catch {};
        var addresses: [2]Io.net.IpAddress = undefined;
        try testing.expectEqual(@as(usize, 2), try stub.query(io, "local.example", 80, .ip4, &addresses, &config));
        try first.await(io);
        try second.await(io);
    }
}

/// Answers `db.corp` with a failure of the server's and any other name with
/// no such name, until canceled.
fn serveSearch(io: Io, socket: Io.net.Socket) !void {
    while (true) {
        var query: [512]u8 = undefined;
        const message = try socket.receive(io, &query);
        var packet: [512]u8 = undefined;
        const reply = response(&packet, message.data, 0);
        reply[3] = if (std.mem.startsWith(u8, message.data[12..], "\x02db\x04corp")) 0x82 else 0x83;
        try socket.send(io, &message.from, reply);
    }
}

test "a search domain the server could not answer for is the lookup's failure, whether the bare name is asked first or last" {
    const io = testing.io;
    const socket = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).bind(io, .{ .mode = .dgram });
    defer socket.close(io);
    var server = try io.concurrent(serveSearch, .{ io, socket });
    defer server.cancel(io) catch {};
    for ([_][]const u8{ "options ndots:1", "options ndots:0" }) |options| {
        var config: stub.Config = .{};
        config.servers[0] = socket.address;
        config.server_count = 1;
        config.line("search corp");
        config.line(options);
        var addresses: [2]Io.net.IpAddress = undefined;
        var canonical: stub.Name = .{};
        try testing.expectError(error.NameServerFailure, stub.search(io, try .init("db"), 80, .ip4, &addresses, &config, &canonical));
        try testing.expectError(error.UnknownHostName, stub.search(io, try .init("other"), 80, .ip4, &addresses, &config, &canonical));
    }
}

test "a search domain written with the root's trailing dot is searched as one without it" {
    const io = testing.io;
    for ([_][]const u8{ "search example.com.", "search example.com" }) |domain| {
        const socket = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).bind(io, .{ .mode = .dgram });
        defer socket.close(io);
        var config: stub.Config = .{};
        config.servers[0] = socket.address;
        config.server_count = 1;
        config.line(domain);
        config.line("options timeout:1 attempts:1");
        var server = try io.concurrent(serve, .{ io, socket });
        defer server.cancel(io) catch {};
        var addresses: [2]Io.net.IpAddress = undefined;
        var canonical: stub.Name = .{};
        try testing.expectEqual(2, try stub.search(io, try .init("host"), 80, .ip4, &addresses, &config, &canonical));
        try testing.expectEqualStrings("host.example.com", canonical.bytes[0..canonical.len]);
        try server.await(io);
    }
}

test "DNS address selection honors usable routes matching scopes and precedence" {
    const order = @import("ops/resolve/order.zig");
    const v4: Io.net.IpAddress = .{ .ip4 = .loopback(80) };
    const v6: Io.net.IpAddress = .{ .ip6 = .loopback(80) };
    try testing.expect(order.before(order.rank(v4, v4), order.rank(v6, null)));
    try testing.expect(order.before(order.rank(v6, v6), order.rank(v4, v4)));
    const ula = try Io.net.IpAddress.parse("fd00::1", 80);
    const global = try Io.net.IpAddress.parse("2001:db8::1", 80);
    try testing.expect(order.before(order.rank(v4, v4), order.rank(ula, ula)));
    try testing.expect(order.before(order.rank(global, global), order.rank(v4, v4)));
    try testing.expect(order.before(order.rank(v4, v4), order.rank(v6, global)));
    try testing.expect(!order.before(order.rank(v4, v4), order.rank(v4, v4)));
}

test "an absolute name, with the root's trailing dot, is found in a hosts file as its relative name is" {
    const text =
        \\# a comment
        \\127.0.0.1 localhost loghost
        \\::1 localhost
        \\
    ;
    var canonical: stub.Name = .{};
    var out: [4]Io.net.IpAddress = undefined;
    for ([_][]const u8{ "localhost", "localhost.", "LocalHost.", "loghost." }) |name| {
        var reader: Io.Reader = .fixed(text);
        try testing.expectEqual(@as(?usize, if (std.mem.startsWith(u8, name, "loghost")) 1 else 2), try stub.hostsIn(&reader, name, 80, null, &out, &canonical));
        try testing.expectEqual(@as(u16, 80), out[0].getPort());
    }
    try testing.expectEqualStrings("localhost", canonical.bytes[0..canonical.len]);
    var reader: Io.Reader = .fixed(text);
    try testing.expectEqual(@as(?usize, null), try stub.hostsIn(&reader, "example.", 80, null, &out, &canonical));
}

/// `text` in a file, read through a buffer of `buffer.len` bytes, so that a line
/// longer than it is one too long.
fn inFile(io: Io, dir: Io.Dir, text: []const u8, buffer: []u8) !Io.File.Reader {
    try dir.writeFile(io, .{ .sub_path = "lines", .data = text });
    const file = try dir.openFile(io, "lines", .{});
    return file.reader(io, buffer);
}

test "a line too long to read is passed over, in a hosts file and a resolv.conf, and the lines around it count" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const long: [300]u8 = @splat('#');
    var buffer: [64]u8 = undefined;
    var canonical: stub.Name = .{};
    var out: [2]Io.net.IpAddress = undefined;
    {
        var reader = try inFile(io, tmp.dir, "192.0.2.4 here\n" ++ long ++ "\n192.0.2.5 here\n", &buffer);
        defer reader.file.close(io);
        try testing.expectEqual(@as(?usize, 2), try stub.hostsIn(&reader.interface, "here", 80, null, &out, &canonical));
    }
    // The last line, with no newline to end it.
    {
        var reader = try inFile(io, tmp.dir, "192.0.2.4 here\n" ++ long, &buffer);
        defer reader.file.close(io);
        try testing.expectEqual(@as(?usize, 1), try stub.hostsIn(&reader.interface, "here", 80, null, &out, &canonical));
    }
    {
        var reader = try inFile(io, tmp.dir, "nameserver 192.0.2.4\n" ++ long ++ "\nnameserver 192.0.2.5\n", &buffer);
        defer reader.file.close(io);
        const config: stub.Config = try .readFrom(&reader.interface);
        try testing.expectEqual(2, config.server_count);
    }
}

test "a hosts line whose first name is no host name answers for its aliases, with no canonical name" {
    var reader: Io.Reader = .fixed("192.0.2.4 build_box build\n");
    var canonical: stub.Name = .{};
    var out: [1]Io.net.IpAddress = undefined;
    try testing.expectEqual(@as(?usize, 1), try stub.hostsIn(&reader, "build", 80, null, &out, &canonical));
    try testing.expectEqual(0, canonical.len);
}

test "a lookup of an absolute name the hosts file has asks no name server: resolv.conf unreadable, localhost. resolves as localhost does" {
    // The hosts file is the machine's; resolv.conf, opened second, is denied,
    // so a name the hosts file lacks fails, and one it has resolves.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var results: [2]anyerror!usize = undefined;
    for ([_][]const u8{ "localhost", "localhost." }, &results) |name, *result| {
        const faults = try shakedown.FaultIo.init(testing.allocator, testing.io, .{ .plan = &.{
            .{ .at = .{ .nth = .{ .call = .dirOpenFile, .n = 2 } }, .fault = .{ .fail = error.AccessDenied } },
        } });
        defer faults.deinit();
        var out: [8]Io.net.IpAddress = undefined;
        result.* = stub.lookup(faults.io(), try Io.net.HostName.init(name), 80, null, &out);
    }
    try testing.expectEqual(results[0], results[1]);
}

/// An `Io` on which the hosts file ends as `hosts` says and resolv.conf cannot
/// be read: a lookup that goes on to a name server fails, and asks none.
fn withoutServers(hosts: anyerror) !*shakedown.FaultIo {
    return shakedown.FaultIo.init(testing.allocator, testing.io, .{ .plan = &.{
        .{ .at = .{ .nth = .{ .call = .dirOpenFile, .n = 1 } }, .fault = .{ .fail = hosts } },
        .{ .at = .{ .nth = .{ .call = .dirOpenFile, .n = 2 } }, .fault = .{ .fail = error.AccessDenied } },
    } });
}

test "a lookup of an address written as a name is that address, with no file read and no name server asked" {
    const faults = try withoutServers(error.AccessDenied);
    defer faults.deinit();
    const io = faults.io();
    const name: Io.net.HostName = try .init("192.0.2.4");
    for ([_]?Io.net.IpAddress.Family{ null, .ip4 }) |family| {
        var out: [2]Io.net.IpAddress = undefined;
        var canonical: stub.Name = .{};
        try testing.expectEqual(1, try stub.lookupNamed(io, name, 8080, family, &out, &canonical));
        try testing.expectEqual([4]u8{ 192, 0, 2, 4 }, out[0].ip4.bytes);
        try testing.expectEqual(8080, out[0].getPort());
        try testing.expectEqualStrings("192.0.2.4", canonical.bytes[0..canonical.len]);
    }
    var out: [2]Io.net.IpAddress = undefined;
    try testing.expectError(error.UnknownHostName, stub.lookup(io, name, 8080, .ip6, &out));
    try testing.expectEqual(0, faults.count(.dirOpenFile));
}

test "localhost and the names under it are the loopback addresses where no hosts file has them, with no name server asked" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const v4: Io.net.IpAddress = .{ .ip4 = .loopback(80) };
    const v6: Io.net.IpAddress = .{ .ip6 = .loopback(80) };
    for ([_][]const u8{ "localhost", "LocalHost.", "db.localhost", "a.b.localhost." }) |text| {
        const name: Io.net.HostName = try .init(text);
        for ([_]?Io.net.IpAddress.Family{ null, .ip4, .ip6 }) |family| {
            const faults = try withoutServers(error.FileNotFound);
            defer faults.deinit();
            var out: [4]Io.net.IpAddress = undefined;
            var canonical: stub.Name = .{};
            const n = try stub.lookupNamed(faults.io(), name, 80, family, &out, &canonical);
            try testing.expectEqualStrings("localhost", canonical.bytes[0..canonical.len]);
            try testing.expectEqual(@as(usize, if (family == null) 2 else 1), n);
            // Which comes first is this machine's routes' to say.
            var four: usize = 0;
            for (out[0..n]) |address| {
                try testing.expect(address.eql(if (address == .ip4) &v4 else &v6));
                if (address == .ip4) four += 1;
            }
            try testing.expectEqual(@as(usize, if (family == .ip6) 0 else 1), four);
        }
    }
    // A name that only ends in the same letters is any other.
    for ([_][]const u8{ "notlocalhost", "localhost.example" }) |text| {
        const faults = try withoutServers(error.FileNotFound);
        defer faults.deinit();
        var out: [4]Io.net.IpAddress = undefined;
        try testing.expectError(error.DetectingNetworkConfigurationFailed, stub.lookup(faults.io(), try .init(text), 80, null, &out));
    }
}

test "a cancel that stops the read of resolv.conf or the hosts file is Canceled, not a name unresolved" {
    const gpa = testing.allocator;
    const Read = struct {
        fn config(io: Io) !void {
            _ = try stub.Config.read(io);
        }
        fn hosts(io: Io) !void {
            var out: [4]Io.net.IpAddress = undefined;
            _ = try stub.lookup(io, try Io.net.HostName.init("localhost"), 80, null, &out);
        }
    };
    inline for (.{ Read.config, Read.hosts }) |read| {
        for ([_]shakedown.IoCall{ .dirOpenFile, .fileReadPositional, .file_read_streaming }) |call| {
            const made = made: {
                const faults = try shakedown.FaultIo.init(gpa, testing.io, .{});
                defer faults.deinit();
                read(faults.io()) catch {};
                break :made faults.count(call);
            };
            // A file the machine does not have is not read.
            if (made == 0) continue;
            const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = call, .n = 1 } }, .fault = .cancel, .times = 1 }};
            const faults = try shakedown.FaultIo.init(gpa, testing.io, .{ .plan = &plan });
            defer faults.deinit();
            try testing.expectError(error.Canceled, read(faults.io()));
        }
    }
}

test "a cancel that lands as a query binds its socket is Canceled, not the next attempt" {
    const io = testing.io;
    const socket = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).bind(io, .{ .mode = .dgram });
    defer socket.close(io);
    var config: stub.Config = .{};
    config.servers[0] = socket.address;
    config.server_count = 1;
    const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .netBindIp, .n = 1 } }, .fault = .cancel, .times = 1 }};
    const faults = try shakedown.FaultIo.init(testing.allocator, io, .{ .plan = &plan });
    defer faults.deinit();
    var server = try io.concurrent(serve, .{ io, socket });
    var addresses: [2]Io.net.IpAddress = undefined;
    const result = stub.query(faults.io(), "local.example", 80, .ip4, &addresses, &config);
    const served = server.cancel(io);
    try testing.expectError(error.Canceled, result);
    // No query reached the server: it was still waiting for one.
    try testing.expectError(error.Canceled, served);
}

test "a cancel that lands as a truncated answer's TCP query is written is Canceled, not a name unresolved" {
    const io = testing.io;
    var server, const udp = try bothOnOnePort(io);
    defer server.deinit(io);
    defer udp.close(io);
    var config: stub.Config = .{};
    config.servers[0] = udp.address;
    config.server_count = 1;
    const plan = [_]shakedown.IoPlan.Entry{.{ .at = .{ .nth = .{ .call = .net_write, .n = 1 } }, .fault = .cancel, .times = 1 }};
    const faults = try shakedown.FaultIo.init(testing.allocator, io, .{ .plan = &plan });
    defer faults.deinit();
    var datagram = try io.concurrent(serveTruncated, .{ io, udp });
    var stream = try io.concurrent(serveTcp, .{ io, &server });
    var addresses: [2]Io.net.IpAddress = undefined;
    const result = stub.query(faults.io(), "truncated.example", 80, .ip4, &addresses, &config);
    const truncated = datagram.await(io);
    const streamed = stream.await(io);
    try testing.expectError(error.Canceled, result);
    try truncated;
    // The TCP query was never sent: the connection closed before it.
    try testing.expectError(error.EndOfStream, streamed);
}

/// An `Io` whose lookups end canceled at once, the queue closed and empty, as
/// a lookup task that a cancel reached ends.
const CanceledLookup = struct {
    const Layer = shakedown.Layer(State, .{ .netLookup = lookup });
    const State = struct { canceled: u32 = 0 };

    fn lookup(userdata: ?*anyopaque, _: Io.net.HostName, resolved: *Io.Queue(Io.net.HostName.LookupResult), _: Io.net.HostName.LookupOptions) Io.net.HostName.LookupError!void {
        const layer = Layer.of(userdata);
        layer.state.canceled += 1;
        resolved.close(layer.base);
        return error.Canceled;
    }
};

test "a lookup canceled in its own task is the caller's Canceled, not an unresolved name" {
    var layer: CanceledLookup.Layer = .init(testing.io, .{});
    var out: [4]Io.net.IpAddress = undefined;
    try testing.expectError(error.Canceled, reactor.net.resolve(layer.io(), "canceled.test", 80, .{}, &out));
    try testing.expectEqual(@as(u32, 1), layer.state.canceled);
}
