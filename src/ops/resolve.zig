//! The bounded DNS stub for targets without libc. Its sockets and files
//! use the caller's Io, so DNS never needs a second resolver thread.
const std = @import("std");
const aegis = @import("aegis");
const Io = std.Io;
const net = Io.net;
const HostName = net.HostName;
pub const order = @import("resolve/order.zig");
const timed = @import("timeout.zig");

/// A lookup's failures, by std's names (`HostName.LookupError`): the name does not
/// exist or has no record of the family (`UnknownHostName`); no server gave a usable
/// answer (`NameServerFailure`); an answer whose chain ends at no address
/// (`NoAddressReturned`); `/etc/hosts` or `/etc/resolv.conf` there but unreadable
/// (`DetectingNetworkConfigurationFailed`); a reply, or a name, that is no DNS
/// message (`InvalidPacket`).
pub const Error = error{ UnknownHostName, NameServerFailure, NoAddressReturned, DetectingNetworkConfigurationFailed, InvalidPacket } || Io.Cancelable;

/// A canonical name as text: a host name, or empty where the answer's was
/// none. The addresses found under a name do not depend on how it is spelled.
pub const Name = struct {
    bytes: [HostName.max_len]u8 = undefined,
    len: usize = 0,

    /// `text`; empty where it is no host name.
    fn of(text: []const u8) Name {
        HostName.validate(text) catch |err| switch (err) {
            error.NameTooLong, error.InvalidHostName => return .{},
        };
        var result: Name = .{ .len = text.len };
        @memcpy(result.bytes[0..text.len], text);
        return result;
    }
};

/// A domain name as a DNS message holds one, uncompressed (RFC 1035, 3.1):
/// each label behind its length, the root's empty one last. Answers are
/// matched to names and aliases followed in this form, as a label may hold any
/// byte (RFC 2181, 11), an underscore or a dot among them.
const Wire = struct {
    bytes: [255]u8 = undefined,
    len: usize = 0,

    /// The name `text` writes, with the root's trailing dot or without.
    fn of(text: []const u8) Error!Wire {
        var w: Wire = .{};
        var labels = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "."), '.');
        while (labels.next()) |label| {
            // Room for this label, its length and the root's.
            if (label.len == 0 or label.len > 63 or w.bytes.len - w.len < label.len + 2) return error.InvalidPacket;
            w.bytes[w.len] = @intCast(label.len);
            @memcpy(w.bytes[w.len + 1 ..][0..label.len], label);
            w.len += label.len + 1;
        }
        w.bytes[w.len] = 0;
        w.len += 1;
        return w;
    }

    fn slice(w: *const Wire) []const u8 {
        return w.bytes[0..w.len];
    }

    /// Whether the two are one name, the case of ASCII letters aside. A
    /// label's length is at most 63, below every letter.
    fn eql(a: *const Wire, b: *const Wire) bool {
        return std.ascii.eqlIgnoreCase(a.slice(), b.slice());
    }

    /// The name as text, where it is a host name.
    fn hostName(w: *const Wire) Name {
        var text: [255]u8 = undefined;
        var n: usize = 0;
        var i: usize = 0;
        while (w.bytes[i] != 0) {
            const label = w.bytes[i + 1 ..][0..w.bytes[i]];
            // Text writes a dot between labels and has no way to write one
            // inside a label.
            if (std.mem.findScalar(u8, label, '.') != null) return .{};
            if (n != 0) {
                text[n] = '.';
                n += 1;
            }
            @memcpy(text[n..][0..label.len], label);
            n += label.len;
            i += 1 + label.len;
        }
        return .of(text[0..n]);
    }
};

const Answer = struct { count: usize, canonical: Wire, hops: u8 };

/// Resolver configuration, read once per lookup; no process-wide cache.
pub const Config = struct {
    servers: [3]net.IpAddress = undefined,
    server_count: usize = 0,
    search: [254]u8 = undefined,
    search_len: usize = 0,
    /// A name with at least this many dots is tried as written first.
    ndots: Ndots = .literal(1),
    /// How many rounds over the servers before giving up.
    attempts: Attempts = .literal(2),
    /// How long one query waits for its answer.
    timeout: Timeout = .literal("5s"),
    rotate: bool = false,

    /// resolv.conf's bounds, as musl reads them: a larger value is taken as
    /// the bound, and an attempt or a timeout of zero as one.
    pub const Ndots = aegis.int.Ranged(u8, 0, 15);
    pub const Attempts = aegis.int.Ranged(u8, 1, 10);
    pub const Timeout = aegis.units.Duration(.second, u8);
    const max_timeout: u8 = 60;

    pub fn read(io: Io) Error!Config {
        var c: Config = .{};
        const f = Io.Dir.openFileAbsolute(io, "/etc/resolv.conf", .{}) catch |err| {
            switch (err) {
                error.FileNotFound => {},
                error.Canceled => return error.Canceled,
                else => return error.DetectingNetworkConfigurationFailed,
            }
            c.servers[0] = .{ .ip4 = .loopback(53) };
            c.server_count = 1;
            return c;
        };
        defer f.close(io);
        var buffer: [4096]u8 = undefined;
        var reader = f.reader(io, &buffer);
        return readFrom(&reader.interface) catch |err| switch (err) {
            error.ReadFailed => stopped(reader.err, error.DetectingNetworkConfigurationFailed),
        };
    }

    /// The configuration `reader`'s lines write; the machine's own server
    /// where they name none.
    pub fn readFrom(reader: *Io.Reader) error{ReadFailed}!Config {
        var c: Config = .{};
        while (try nextLine(reader)) |text| c.line(text);
        if (c.server_count == 0) {
            c.servers[0] = .{ .ip4 = .loopback(53) };
            c.server_count = 1;
        }
        return c;
    }

    pub fn line(c: *Config, text: []const u8) void {
        var words = std.mem.tokenizeAny(u8, text[0 .. std.mem.findScalar(u8, text, '#') orelse text.len], " \t\r");
        const directive = words.next() orelse return;
        if (std.mem.eql(u8, directive, "nameserver")) {
            // A nameserver line whose address does not parse names no server.
            const address = addressOf(words.next() orelse return, 53) orelse return;
            if (c.server_count < c.servers.len) {
                c.servers[c.server_count] = address;
                c.server_count += 1;
            }
        } else if (std.mem.eql(u8, directive, "search") or std.mem.eql(u8, directive, "domain")) {
            const rest = words.rest();
            if (rest.len > c.search.len) return;
            @memcpy(c.search[0..rest.len], rest);
            c.search_len = rest.len;
        } else if (std.mem.eql(u8, directive, "options")) {
            while (words.next()) |word| {
                if (std.mem.eql(u8, word, "rotate")) {
                    c.rotate = true;
                    continue;
                }
                const colon = std.mem.findScalar(u8, word, ':') orelse continue;
                // A value past a byte's is clamped like any past the option's
                // range; one that is no number is skipped.
                const value = std.fmt.parseInt(u8, word[colon + 1 ..], 10) catch |err| switch (err) {
                    error.Overflow => std.math.maxInt(u8),
                    error.InvalidCharacter => continue,
                };
                const name = word[0..colon];
                if (std.mem.eql(u8, name, "ndots")) {
                    c.ndots = clamped(Ndots, value);
                } else if (std.mem.eql(u8, name, "attempts")) {
                    c.attempts = clamped(Attempts, value);
                } else if (std.mem.eql(u8, name, "timeout")) {
                    c.timeout = .fromRaw(std.math.clamp(value, 1, max_timeout));
                }
            }
        }
    }
};

/// The next line of a hosts file or a resolv.conf, null at its end. A line
/// longer than the reader's buffer is passed over, as std passes over one in a
/// hosts file: the others say what they say without it.
fn nextLine(reader: *Io.Reader) error{ReadFailed}!?[]const u8 {
    while (true) {
        return reader.takeDelimiter('\n') catch |err| switch (err) {
            error.ReadFailed => |e| return e,
            error.StreamTooLong => {
                _ = reader.discardDelimiterInclusive('\n') catch |stop| switch (stop) {
                    error.ReadFailed => |e| return e,
                    error.EndOfStream => return null,
                };
                continue;
            },
        };
    }
}

/// A file or stream that could not be read or written to its end, by the
/// error its reader or writer recorded: canceled, or `otherwise`.
fn stopped(recorded: anytype, otherwise: Error) Error {
    if (recorded) |err| if (err == error.Canceled) return error.Canceled;
    return otherwise;
}

/// `value` taken into `R`'s range, as resolv.conf's options are read.
fn clamped(comptime R: type, value: R.Representation) R {
    return R.init(value) catch if (value < R.minimum) .literal(R.minimum) else .literal(R.maximum);
}

pub fn lookup(io: Io, name: HostName, port: u16, family: ?net.IpAddress.Family, out: []net.IpAddress) Error!usize {
    var canonical: Name = .{};
    return lookupNamed(io, name, port, family, out, &canonical);
}

/// What the machine answers itself is asked of no name server: an address
/// written as the name, a name the hosts file has, and `localhost`.
pub fn lookupNamed(io: Io, name: HostName, port: u16, family: ?net.IpAddress.Family, out: []net.IpAddress, canonical: *Name) Error!usize {
    aegis.assert.invariant(out.len != 0, "out.len != 0");
    if (literal(name.bytes, port)) |address| {
        if (family) |f| if (address != f) return error.UnknownHostName;
        out[0] = address;
        canonical.* = .of(name.bytes);
        return 1;
    }
    const own = out[0..@min(64, out.len)];
    const found = (try hosts(io, name.bytes, port, family, own, canonical)) orelse localhost(name.bytes, port, family, own, canonical);
    if (found) |n| {
        try order.sort(io, own[0..n]);
        return n;
    }
    const config = try Config.read(io);
    return search(io, name, port, family, out, &config, canonical);
}

/// Asks the name servers for `name` as `config` says: as given, and in each
/// of its search domains where it is not absolute. One that finds none
/// reports the failure a caller acts on (`worse`), whichever name it was of.
pub fn search(io: Io, name: HostName, port: u16, family: ?net.IpAddress.Family, out: []net.IpAddress, config: *const Config, canonical: *Name) Error!usize {
    const bare = std.mem.trimEnd(u8, name.bytes, ".");
    const absolute = name.bytes.len != bare.len;
    const first = absolute or reaches(std.mem.countScalar(u8, bare, '.'), config.ndots);
    var failure: ?Error = null;
    if (first) if (queryNamed(io, bare, port, family, out, config, canonical)) |n| return n else |err| {
        if (err == error.Canceled) return error.Canceled;
        failure = err;
    };
    if (!absolute) {
        var domains = std.mem.tokenizeAny(u8, config.search[0..config.search_len], " \t");
        var candidate: [HostName.max_len]u8 = undefined;
        while (domains.next()) |domain| {
            const full = candidateIn(&candidate, bare, domain) orelse continue;
            if (queryNamed(io, full, port, family, out, config, canonical)) |n| return n else |err| {
                if (err == error.Canceled) return error.Canceled;
                failure = if (failure) |f| worse(f, err) else err;
            }
        }
    }
    if (!first) if (queryNamed(io, bare, port, family, out, config, canonical)) |n| return n else |err| {
        if (err == error.Canceled) return error.Canceled;
        failure = if (failure) |f| worse(f, err) else err;
    };
    return failure.?; // safe: the bare name was asked, first or last
}

/// Of two failures, the one a caller acts on: a server that gave no usable
/// answer may answer later, so it outranks a name that does not exist, which
/// outranks an answer with no address.
fn worse(a: Error, b: Error) Error {
    const rank = struct {
        fn of(e: Error) u8 {
            return switch (e) {
                error.Canceled => 6,
                error.DetectingNetworkConfigurationFailed => 5,
                error.NameServerFailure => 4,
                error.InvalidPacket => 3,
                error.UnknownHostName => 2,
                error.NoAddressReturned => 1,
            };
        }
    }.of;
    return if (rank(b) > rank(a)) b else a;
}

/// Whether a name with `dots` dots has at least `ndots` of them, so it is tried as given first:
/// past `Ndots`'s range it has more than any.
fn reaches(dots: usize, ndots: Config.Ndots) bool {
    const small = aegis.int.cast(u8, dots) catch return true;
    const count = Config.Ndots.init(small) catch return true;
    return count.compare(ndots) != .lt;
}

/// `bare` in the search domain `domain`, written into `buffer`: the name a
/// lookup tries for that domain; null where the two make no host name (too
/// long, or a domain that is none).
fn candidateIn(buffer: *[HostName.max_len]u8, bare: []const u8, domain: []const u8) ?[]const u8 {
    const full = std.mem.print(buffer, "{s}.{s}", .{ bare, domain }) catch |err| switch (err) {
        error.NoSpaceLeft => return null,
    };
    HostName.validate(full) catch |err| switch (err) {
        error.NameTooLong, error.InvalidHostName => return null,
    };
    return full;
}

/// `host` as an address, IPv6 brackets allowed, or null when it is a name.
pub fn literal(host: []const u8, port: u16) ?net.IpAddress {
    const bare = if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') host[1 .. host.len - 1] else host;
    return addressOf(bare, port);
}

/// The loopback addresses `localhost` and every name under it stand for,
/// whatever a name server says of them (RFC 6761, 6.3); null for any other
/// name.
fn localhost(name: []const u8, port: u16, family: ?net.IpAddress.Family, out: []net.IpAddress, canonical: *Name) ?usize {
    const top = "localhost";
    const bare = std.mem.trimEnd(u8, name, ".");
    if (!std.ascii.endsWithIgnoreCase(bare, top)) return null;
    if (bare.len != top.len and bare[bare.len - top.len - 1] != '.') return null;
    var n: usize = 0;
    for ([_]net.IpAddress{ .{ .ip6 = .loopback(port) }, .{ .ip4 = .loopback(port) } }) |address| {
        if (family) |f| if (address != f) continue;
        if (n == out.len) break;
        out[n] = address;
        n += 1;
    }
    canonical.* = .of(top);
    return n;
}

/// The address a configuration line writes, at `port`; null for text that
/// writes none.
fn addressOf(text: []const u8, port: u16) ?net.IpAddress {
    return net.IpAddress.parse(text, port) catch null;
}

fn hosts(io: Io, name: []const u8, port: u16, family: ?net.IpAddress.Family, out: []net.IpAddress, canonical: *Name) Error!?usize {
    const file = Io.Dir.openFileAbsolute(io, "/etc/hosts", .{}) catch |err| return switch (err) {
        error.FileNotFound => null,
        error.Canceled => error.Canceled,
        else => error.DetectingNetworkConfigurationFailed,
    };
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    return hostsIn(&reader.interface, name, port, family, out, canonical) catch |err| switch (err) {
        error.ReadFailed => stopped(reader.err, error.DetectingNetworkConfigurationFailed),
        else => |e| e,
    };
}

/// An absolute name's addresses from `/etc/hosts`, found by its relative
/// form as this stub finds them (`hostsIn`), in the file's order: for a lookup that
/// goes on to libc's `getaddrinfo` with the name as given, whose hosts source
/// matches a name only as written. FreeBSD's (`_gethtent`) compares each name
/// of a line with `strcasecmp`, so `localhost.` matched none, went to a name
/// server, and failed on a machine whose servers do not answer it (relic's
/// nightly 50581010160, its SOCKS4 test). Null for a relative name, one the
/// file lacks, and a file that is not there or cannot be read, which
/// `getaddrinfo` is left to answer. Ranking them (`order.sort`) is the
/// caller's, and every caller ranks them: `net.resolve` on std's `Io` and a
/// runtime's own lookup alike.
pub fn absoluteInHosts(io: Io, name: []const u8, port: u16, family: ?net.IpAddress.Family, out: []net.IpAddress, canonical: *Name) Io.Cancelable!?usize {
    if (name.len < 2 or name[name.len - 1] != '.') return null;
    return hosts(io, name, port, family, out[0..@min(64, out.len)], canonical) catch |err| switch (err) {
        error.Canceled => error.Canceled,
        else => null,
    };
}

/// The addresses a hosts file's lines give `name`, at `port`: null for a name
/// none of them has. A hosts file names hosts without the root's trailing dot,
/// so an absolute name, `localhost.`, is looked up without it, as resolvers
/// do; with it no line matched, and the lookup went to a name server for a
/// name the machine itself answers.
pub fn hostsIn(reader: *Io.Reader, name: []const u8, port: u16, family: ?net.IpAddress.Family, out: []net.IpAddress, canonical: *Name) (Error || error{ReadFailed})!?usize {
    const bare = std.mem.trimEnd(u8, name, ".");
    var n: usize = 0;
    lines: while (try nextLine(reader)) |line| {
        var words = std.mem.tokenizeAny(u8, line[0 .. std.mem.findScalar(u8, line, '#') orelse line.len], " \t\r");
        const text = words.next() orelse continue;
        const primary = words.next() orelse continue;
        if (!std.ascii.eqlIgnoreCase(primary, bare)) {
            while (words.next()) |alias| if (std.ascii.eqlIgnoreCase(alias, bare)) break else {} else continue :lines;
        }
        // A hosts line whose address does not parse is skipped.
        const address = addressOf(text, port) orelse continue;
        if (family) |f| if (address != f) continue;
        if (n == out.len) break;
        out[n] = address;
        if (n == 0) canonical.* = .of(primary);
        n += 1;
    }
    return if (n == 0) null else n;
}

const Request = struct {
    io: Io,
    name: Wire,
    port: u16,
    rr: u16,
    config: *const Config,
    out: []net.IpAddress,
    canonical: *Name,
    result: Error!usize = error.NameServerFailure,

    fn run(r: *Request) void {
        r.result = exchange(r.*);
    }
};

/// A and AAAA run together when the Io can start a second task.
pub fn query(io: Io, name: []const u8, port: u16, family: ?net.IpAddress.Family, out: []net.IpAddress, config: *const Config) Error!usize {
    var canonical: Name = .{};
    return queryNamed(io, name, port, family, out, config, &canonical);
}

pub fn queryNamed(io: Io, name: []const u8, port: u16, family: ?net.IpAddress.Family, out: []net.IpAddress, config: *const Config, canonical: *Name) Error!usize {
    var v4: [64]net.IpAddress = undefined;
    var v6: [64]net.IpAddress = undefined;
    var cname4: Name = .{};
    var cname6: Name = .{};
    const asked: Wire = try .of(name);
    var a: Request = .{ .io = io, .name = asked, .port = port, .rr = 1, .config = config, .out = &v4, .canonical = &cname4 };
    var aaaa: Request = .{ .io = io, .name = asked, .port = port, .rr = 28, .config = config, .out = &v6, .canonical = &cname6 };
    if (family != .ip4) {
        var f = io.concurrent(Request.run, .{&aaaa}) catch null;
        if (family != .ip6) a.run();
        if (a.result) |_| {} else |err| {
            if (err == error.Canceled) {
                if (f) |*task| task.cancel(io);
                return error.Canceled;
            }
        }
        if (f) |*task| task.await(io) else aaaa.run();
    } else a.run();
    var failure: ?Error = null;
    const n4 = if (family == .ip6) 0 else a.result catch |err| failed: {
        if (err == error.Canceled) return err;
        failure = err;
        break :failed 0;
    };
    const n6 = if (family == .ip4) 0 else aaaa.result catch |err| failed: {
        if (err == error.Canceled) return err;
        failure = if (failure) |f| worse(f, err) else err;
        break :failed 0;
    };
    var n: usize = 0;
    // Preserve DNS order within each family's answer before route selection.
    for (v6[0..n6]) |address| {
        if (n == @min(64, out.len)) break;
        out[n] = address;
        n += 1;
    }
    for (v4[0..n4]) |address| {
        if (n == @min(64, out.len)) break;
        out[n] = address;
        n += 1;
    }
    if (n == 0) return failure orelse error.NoAddressReturned;
    canonical.* = if (n6 != 0) cname6 else cname4;
    try order.sort(io, out[0..n]);
    return n;
}

fn exchange(r: Request) Error!usize {
    var request = r;
    var hops: u8 = 0;
    while (true) {
        const answer = try exchangeOne(request);
        if (hops + answer.hops > 8) return error.InvalidPacket;
        if (answer.count != 0) {
            r.canonical.* = answer.canonical.hostName();
            return answer.count;
        }
        if (answer.hops == 0) return error.NoAddressReturned;
        hops += answer.hops;
        request.name = answer.canonical;
    }
}

/// The first usable answer, the servers asked in turn: one that names a
/// failure of its own (SERVFAIL, REFUSED), answers with no DNS message, or
/// says to ask over TCP and does not answer there, is passed over as one that
/// does not answer is.
fn exchangeOne(r: Request) Error!Answer {
    // No server, on any attempt, gave an answer.
    var failure: Error = error.NameServerFailure;
    var entropy: [4]u8 = undefined;
    r.io.random(&entropy);
    const start: usize = if (r.config.rotate) entropy[2] % r.config.server_count else 0;
    var question: [288]u8 = undefined;
    const q = queryFor(&question, &r.name, r.rr, std.mem.readInt(u16, entropy[0..2], .big));
    for (0..r.config.attempts.raw()) |_| for (0..r.config.server_count) |step| {
        const server = r.config.servers[(start + step) % r.config.server_count];
        const local: net.IpAddress = switch (server) {
            .ip4 => .{ .ip4 = .unspecified(0) },
            .ip6 => .{ .ip6 = .unspecified(0) },
        };
        const socket = local.bind(r.io, .{ .mode = .dgram }) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            continue;
        };
        defer socket.close(r.io);
        const timeout: Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = r.config.timeout.toIoDuration() } };
        const deadline = timeout.toDeadline(r.io);
        sendQuery(r.io, socket, &server, q, deadline) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            continue;
        };
        var reply: [1232]u8 = undefined;
        while (true) {
            const message = receiveReply(r.io, socket, &reply, deadline) catch |err| {
                if (err == error.Canceled) return error.Canceled;
                break;
            };
            if (!message.from.eql(&server) or !matches(message.data, q)) continue;
            const answer = if (message.data[2] & 2 != 0) tcp(r, server, q, deadline) else decode(message.data, &r.name, r.rr, r.port, r.out);
            return answer catch |err| switch (err) {
                error.NameServerFailure, error.InvalidPacket => {
                    failure = err;
                    break;
                },
                else => |e| e,
            };
        }
    };
    return failure;
}

fn sendQuery(io: Io, socket: net.Socket, server: *const net.IpAddress, packet: []const u8, deadline: Io.Timeout) Error!void {
    var message: net.OutgoingMessage = .{ .address = server, .data_ptr = packet.ptr, .data_len = packet.len };
    const result = timed.operate(io, .{ .net_send = .{ .socket_handle = socket.handle, .messages = (&message)[0..1], .flags = .{} } }, deadline) catch |err|
        return if (err == error.Canceled) error.Canceled else error.NameServerFailure;
    if (result.net_send[0] != null or result.net_send[1] != 1 or message.data_len != packet.len) return error.NameServerFailure;
}

fn receiveReply(io: Io, socket: net.Socket, buffer: []u8, deadline: Io.Timeout) Error!net.IncomingMessage {
    var message: net.IncomingMessage = .init;
    const result = timed.operate(io, .{ .net_receive = .{ .socket_handle = socket.handle, .message_buffer = (&message)[0..1], .data_buffer = buffer, .flags = .{} } }, deadline) catch |err|
        return if (err == error.Canceled) error.Canceled else error.NameServerFailure;
    if (result.net_receive[0] != null or result.net_receive[1] != 1) return error.NameServerFailure;
    return message;
}

fn tcp(r: Request, server: net.IpAddress, q: []const u8, deadline: Io.Timeout) Error!Answer {
    const Race = union(enum) { reply: Error!Answer, expired: Io.Cancelable!void };
    var results: [2]Race = undefined;
    var race: Io.Select(Race) = .init(r.io, &results);
    defer while (race.cancel()) |_| {};
    // A truncated answer asks for TCP, raced with the query's deadline: with no
    // task for either, no usable answer is had.
    race.concurrent(.reply, tcpRequest, .{ r, server, q }) catch return error.NameServerFailure;
    race.concurrent(.expired, Io.Timeout.sleep, .{ deadline, r.io }) catch return error.NameServerFailure;
    return switch (try race.await()) {
        .reply => |reply| reply,
        .expired => |expired| done: {
            try expired;
            while (race.cancel()) |late| switch (late) {
                // A late reply that failed resolved nothing: the timeout's answer stands.
                .reply => |reply| break :done reply catch error.NameServerFailure,
                .expired => {},
            };
            break :done error.NameServerFailure;
        },
    };
}

fn tcpRequest(r: Request, server: net.IpAddress, q: []const u8) Error!Answer {
    const stream = server.connect(r.io, .{ .mode = .stream }) catch |err| return if (err == error.Canceled) error.Canceled else error.NameServerFailure;
    defer stream.close(r.io);
    var storage: [512]u8 = undefined;
    var writer = stream.writer(r.io, &storage);
    var prefix: [2]u8 = undefined;
    std.mem.writeInt(u16, &prefix, @intCast(q.len), .big);
    writer.interface.writeAll(&prefix) catch return stopped(writer.err, error.NameServerFailure);
    writer.interface.writeAll(q) catch return stopped(writer.err, error.NameServerFailure);
    writer.interface.flush() catch return stopped(writer.err, error.NameServerFailure);
    try readAll(r.io, stream.socket.handle, &prefix, .none);
    const len = std.mem.readInt(u16, &prefix, .big);
    var buffer: [65535]u8 = undefined;
    const reply = buffer[0..len];
    try readAll(r.io, stream.socket.handle, reply, .none);
    if (!matches(reply, q) or reply[2] & 2 != 0) return error.InvalidPacket;
    return decode(reply, &r.name, r.rr, r.port, r.out);
}

fn readAll(io: Io, socket: net.Socket.Handle, bytes: []u8, deadline: Io.Timeout) Error!void {
    var n: usize = 0;
    while (n < bytes.len) {
        var data = [_][]u8{bytes[n..]};
        const result = timed.operate(io, .{ .net_read = .{ .socket_handle = socket, .data = &data } }, deadline) catch |err| return if (err == error.Canceled) error.Canceled else error.NameServerFailure;
        const got = result.net_read catch return error.NameServerFailure;
        if (got.data_len == 0) return error.NameServerFailure;
        n += got.data_len;
    }
}

/// The question for `name`'s records of kind `rr`, as a message in `out`.
pub fn makeQuery(out: *[288]u8, name: []const u8, rr: u16, id: u16) Error![]const u8 {
    const asked: Wire = try .of(name);
    return queryFor(out, &asked, rr, id);
}

fn queryFor(out: *[288]u8, name: *const Wire, rr: u16, id: u16) []const u8 {
    @memset(out, 0);
    std.mem.writeInt(u16, out[0..2], id, .big);
    out[2] = 1;
    out[5] = 1;
    out[11] = 1; // One EDNS0 OPT record, receive size 1232.
    @memcpy(out[12..][0..name.len], name.slice());
    var i: usize = 12 + name.len;
    std.mem.writeInt(u16, out[i..][0..2], rr, .big);
    out[i + 3] = 1;
    i += 4;
    out[i + 2] = 41;
    std.mem.writeInt(u16, out[i + 3 ..][0..2], 1232, .big);
    return out[0 .. i + 11];
}

/// The most compression pointers followed for one name: one for each label it
/// can have, 127 of one byte in the 255 a name takes (RFC 1035, 3.1).
const max_pointers = 127;

/// The name at `start` of `packet`, its compression followed, into `out`: how
/// many bytes it takes there. Refuses the label encodings DNS keeps back, a
/// name longer than DNS allows, and one with more pointers than
/// `max_pointers`, those that go round among them.
fn expand(packet: []const u8, start: usize, out: *Wire) Error!usize {
    out.len = 0;
    var i = start;
    var consumed: usize = 0;
    var pointers: usize = 0;
    // Ends: a label takes room in `out`, and a pointer is counted.
    while (true) {
        if (i >= packet.len) return error.InvalidPacket;
        const label = packet[i];
        if (label & 0xc0 == 0xc0) {
            if (i + 1 >= packet.len or pointers == max_pointers) return error.InvalidPacket;
            if (pointers == 0) consumed += 2;
            pointers += 1;
            i = (@as(usize, label & 0x3f) << 8) | packet[i + 1];
            continue;
        }
        const taken = 1 + @as(usize, label);
        if (label & 0xc0 != 0 or packet.len - i < taken or out.bytes.len - out.len < taken) return error.InvalidPacket;
        @memcpy(out.bytes[out.len..][0..taken], packet[i..][0..taken]);
        out.len += taken;
        i += taken;
        if (pointers == 0) consumed += taken;
        if (label == 0) return consumed;
    }
}

pub fn matches(reply: []const u8, query_bytes: []const u8) bool {
    if (reply.len < 12 or reply[2] & 0x80 == 0 or reply[2] & 0x78 != 0 or !std.mem.eql(u8, reply[0..2], query_bytes[0..2])) return false;
    if (std.mem.readInt(u16, reply[4..6], .big) != 1) return false;
    var answered: Wire = .{};
    const end = expand(reply, 12, &answered) catch return false;
    var asked: Wire = .{};
    const qend = expand(query_bytes, 12, &asked) catch return false;
    if (12 + end + 4 > reply.len) return false;
    return answered.eql(&asked) and std.mem.eql(u8, reply[12 + end ..][0..4], query_bytes[12 + qend ..][0..4]);
}

/// Only the requested owner's chain contributes addresses. Compression
/// loops and CNAME chains beyond eight links are rejected.
pub fn answers(reply: []const u8, name: []const u8, rr: u16, port: u16, out: []net.IpAddress) Error!usize {
    const asked: Wire = try .of(name);
    const answer = try decode(reply, &asked, rr, port, out);
    return if (answer.count == 0) error.NoAddressReturned else answer.count;
}

fn decode(reply: []const u8, name: *const Wire, rr: u16, port: u16, out: []net.IpAddress) Error!Answer {
    if (reply.len < 12) return error.InvalidPacket;
    // The response code: NXDOMAIN says the name does not exist; any other
    // failure (a format error, SERVFAIL, NOTIMP, REFUSED) is the server's.
    switch (reply[3] & 15) {
        0 => {},
        3 => return error.UnknownHostName,
        else => return error.NameServerFailure,
    }
    var current = name.*;
    for (0..9) |hop| {
        var question: Wire = .{};
        var i = 12 + try expand(reply, 12, &question) + 4;
        var n: usize = 0;
        var alias: ?Wire = null;
        const count = std.mem.readInt(u16, reply[6..8], .big);
        for (0..count) |_| {
            var owner: Wire = .{};
            i += try expand(reply, i, &owner);
            if (i + 10 > reply.len) return error.InvalidPacket;
            const kind = std.mem.readInt(u16, reply[i..][0..2], .big);
            const class = std.mem.readInt(u16, reply[i + 2 ..][0..2], .big);
            const len = std.mem.readInt(u16, reply[i + 8 ..][0..2], .big);
            i += 10;
            if (i + len > reply.len) return error.InvalidPacket;
            defer i += len;
            if (class != 1 or !owner.eql(&current)) continue;
            if (kind == 5) {
                var target: Wire = .{};
                if (try expand(reply, i, &target) != len) return error.InvalidPacket;
                alias = target;
            } else if (kind == rr and n < out.len) {
                out[n] = switch (kind) {
                    1 => if (len == 4) .{ .ip4 = .{ .bytes = reply[i..][0..4].*, .port = port } } else return error.InvalidPacket,
                    28 => if (len == 16) .{ .ip6 = .{ .bytes = reply[i..][0..16].*, .port = port } } else return error.InvalidPacket,
                    else => return error.InvalidPacket,
                };
                n += 1;
            }
        }
        if (n != 0) return .{ .count = n, .canonical = current, .hops = @intCast(hop) };
        // NODATA: the name exists, with no record of this family.
        const next = alias orelse return if (hop == 0) error.UnknownHostName else .{ .count = 0, .canonical = current, .hops = @intCast(hop) };
        if (hop == 8 or current.eql(&next)) return error.InvalidPacket;
        current = next;
    }
    return error.InvalidPacket;
}
