//! A name's addresses, bounded, on any `Io`.
//!
//! std's lookup puts its answers one at a time into a queue, and run
//! inline it waits on itself forever once a name has more answers than the
//! queue holds: the `getaddrinfo` path puts every result libc gives, the
//! DNS client one per record, whatever the documented bound of 16 says. A
//! runtime's lookup never puts more than its queue holds, so it runs
//! inline. On any other `Io` the lookup runs as a task of its own, drained
//! here; with no task to spare a libc target calls `getaddrinfo` on this
//! one, and any other returns `ConcurrencyUnavailable`. An address needs
//! no lookup.
const std = @import("std");
const Io = std.Io;
const IpAddress = Io.net.IpAddress;
const HostName = Io.net.HostName;

const system = @import("system.zig");
const stub = @import("../../ops/resolve.zig");
const native = @import("../native.zig");
const aegis = @import("aegis");

/// The most addresses one lookup keeps.
pub const max_addresses = 32;

pub const Options = struct {
    /// Only addresses of this family.
    family: ?IpAddress.Family = null,
};

pub const Error = error{
    /// The name is not a host name.
    InvalidHostName,
    /// The name does not exist, or has no address of the family asked for.
    UnknownHostName,
    /// No server gave a usable answer: none answered, each failed, or the
    /// answer was no DNS message. Asking again later may succeed.
    NameServerFailure,
    /// An answer, or an address written as the name, with no address of the
    /// family asked for.
    NoAddressReturned,
    /// `/etc/hosts` or `/etc/resolv.conf` is there but could not be read.
    DetectingNetworkConfigurationFailed,
    /// std's own lookup could not read resolv.conf; reactor's own says
    /// `DetectingNetworkConfigurationFailed`.
    ResolvConfParseFailed,
    /// Memory or descriptors ran out.
    SystemResources,
    /// No task could run the lookup beside this one, and this target has no
    /// lookup that runs without one, or the `Io` is hooked
    /// (`reactor.testing`), where the system's is not asked.
    ConcurrencyUnavailable,
} || Io.Cancelable;

/// `host`'s addresses on `port`, at most `out.len` (and `max_addresses`),
/// in the resolver's order: the address itself when `host` is one, IPv6
/// brackets allowed.
pub fn resolve(io: Io, host: []const u8, port: u16, options: Options, out: []IpAddress) Error![]IpAddress {
    aegis.assert.invariant(out.len != 0, "out.len != 0");
    if (literal(host, port)) |address| {
        if (options.family) |f| if (address != f) return error.NoAddressReturned;
        out[0] = address;
        return out[0..1];
    }
    const name = HostName.init(host) catch return error.InvalidHostName;
    var buffer: [max_addresses + 1]HostName.LookupResult = undefined;
    const lookup_options: HostName.LookupOptions = .{ .port = port, .family = options.family };
    if (native.runtimeOf(io) != null) {
        // Bounded by the runtime: never more than the queue holds.
        var queue: Io.Queue(HostName.LookupResult) = .init(buffer[0 .. @min(out.len, max_addresses) + 1]);
        HostName.lookup(name, io, &queue, lookup_options) catch |err| return mapLookup(err);
        return drain(io, &queue, options.family, out);
    }
    // On std's `Io`, whose lookup on a libc target is libc's: an absolute
    // name the hosts file has, as reactor's own lookups find it
    // (`stub.absoluteInHosts`). Not under a hooked `Io`, whose names are the
    // simulation's.
    if (system.getaddrinfo_available) if (system.of(io) != null) {
        var canonical: stub.Name = .{};
        if (try stub.absoluteInHosts(io, host, port, options.family, out[0..@min(out.len, max_addresses)], &canonical)) |n| {
            try stub.order.sort(io, out[0..n]);
            return out[0..n];
        }
    };
    var queue: Io.Queue(HostName.LookupResult) = .init(&buffer);
    var future = io.concurrent(HostName.lookup, .{ name, io, &queue, lookup_options }) catch {
        // Under a hooked `Io` (`reactor.testing`) the system's resolver is
        // not asked: its names are not the simulation's.
        if (system.getaddrinfo_available) if (system.of(io)) |sys| return (try sys.call(.getaddrinfo_lookup, .{ host, port, options.family, out, null })).addresses;
        return error.ConcurrencyUnavailable;
    };
    const found = drain(io, &queue, options.family, out) catch |err| switch (err) {
        // The queue closed empty: a lookup that failed says why first.
        error.NoAddressReturned => {
            future.await(io) catch |lookup| return mapLookup(lookup);
            return error.NoAddressReturned;
        },
        // The lookup is ended, and its own end gives way to the error that
        // ended this call.
        else => |e| {
            future.cancel(io) catch return e;
            return e;
        },
    };
    future.await(io) catch |err| return mapLookup(err);
    return found;
}

/// Everything the queue gives until it is closed, at most `out.len`
/// addresses of `family`.
fn drain(io: Io, queue: *Io.Queue(HostName.LookupResult), family: ?IpAddress.Family, out: []IpAddress) Error![]IpAddress {
    var count: usize = 0;
    while (queue.getOne(io)) |result| switch (result) {
        .address => |a| if (count < out.len and (family == null or a == family.?)) {
            out[count] = a;
            count += 1;
        },
        .canonical_name => {},
    } else |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.Closed => {},
    }
    if (count == 0) return error.NoAddressReturned;
    return out[0..count];
}

/// std's lookup failure as this call names it: the names they share kept,
/// a malformed record or a failed socket of the stub's no usable answer.
fn mapLookup(err: HostName.LookupError) Error {
    return switch (err) {
        error.Canceled => error.Canceled,
        error.UnknownHostName => error.UnknownHostName,
        error.NoAddressReturned => error.NoAddressReturned,
        error.DetectingNetworkConfigurationFailed => error.DetectingNetworkConfigurationFailed,
        error.ResolvConfParseFailed => error.ResolvConfParseFailed,
        error.SystemResources, error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => error.SystemResources,
        else => error.NameServerFailure,
    };
}

/// `host` as an address, IPv6 brackets allowed, or null when it is a name.
pub fn literal(host: []const u8, port: u16) ?IpAddress {
    const bare = if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') host[1 .. host.len - 1] else host;
    return IpAddress.parse(bare, port) catch null;
}
