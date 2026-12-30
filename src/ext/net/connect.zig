//! A connection with a timeout on any `Io`. A runtime keeps the timeout
//! itself: the connect is the kernel's, ended there at the deadline. Any
//! other `Io` races the connect, as a task of its own, against a sleep,
//! and cancels the loser; with no task to spare the connect is refused
//! before it starts, as `ConcurrencyUnavailable`. (`Io.Threaded` cannot be
//! given the timeout itself: Zig 0.17's panics on one.) Over `Io.Threaded`
//! itself reactor connects a socket it makes (`stdConnects`); on POSIX the
//! wait keeps its timeout, and no task is needed.
const std = @import("std");
const aegis = @import("aegis");
const builtin = @import("builtin");
const options_file = @import("options.zig");
const seam = @import("seam");
const system = @import("system.zig");
const Loop = @import("../../Loop.zig");
const Scheduler = @import("../../Scheduler.zig");
const perform = @import("../../ops/perform.zig");
const Io = std.Io;
const net = Io.net;
const owned = @import("owned.zig");

const native = @import("../native.zig");
const Core = @import("../../runtime/Core.zig");

pub const Options = struct {
    mode: net.Socket.Mode = .stream,
    protocol: ?net.Protocol = null,
    timeout: Io.Timeout = .none,
    /// Bind the local endpoint before connecting.
    local_address: ?net.IpAddress = null,
    /// With `local_address`: let its port be shared (`SO_REUSEADDR`, and
    /// `SO_REUSEPORT` on POSIX, as std's `ListenOptions.reuse_address`),
    /// set before the bind, so a fixed port held in `TIME_WAIT` binds.
    reuse_address: bool = false,
    /// Restrict outgoing traffic to this interface.
    interface: net.Interface = .none,
    /// Socket options. The buffers and the traffic class are set before the
    /// connect, on a socket reactor makes, so the window scale and the
    /// class its first segment carries are the ones asked; `nodelay` and
    /// keepalive, which take effect from the first write, are set just
    /// after the connect, so a wrapping `Io` keeps its own. A
    /// refused one fails the connect, named, the socket closed.
    socket: options_file.Options = .{},
};

pub const Connected = struct {
    /// The caller's to close, with `deinit(io)`.
    stream: owned.Stream,
};

/// `error.Timeout` when the timeout passed first. `ConcurrencyUnavailable`
/// when a timeout was asked for and no task could be had to keep it: the
/// connect was not started, and never runs unbounded.
pub const Error = net.IpAddress.ConnectError || error{ConcurrencyUnavailable};

/// Whether the caller is one of `core`'s tasks, read as a call in.
fn onTask(core: *Core) bool {
    const entered = native.enter();
    defer native.leave(entered);
    return native.taskRuntime(core);
}

pub fn connect(io: Io, address: *const net.IpAddress, asked: Options) Error!Connected {
    var options = asked;
    options.timeout = aegis.units.clampTimeout(asked.timeout);
    const own_socket = stdConnects(io) or options.local_address != null or !options.interface.isNone() or options.reuse_address or options.socket.beforeConnect();
    var connected = if (own_socket) try made(io, address, options) else try throughIo(io, address, options);
    // The options are set on the stream before its owner is handed back:
    // an owner once borrowed is not copied.
    var stream: net.Stream = undefined;
    connected.stream.take(&stream);
    errdefer stream.close(io);
    if (own_socket) {
        if (options.socket.connected().any()) try options_file.applyThrough(io, stream.socket.handle, address.*, options.socket.connected());
    } else if (options.socket.any()) try options_file.setOptions(io, stream.socket, options.socket);
    return .{ .stream = .init(stream) };
}

/// Whether `io`'s own connect is std 0.17's `Io.Threaded`'s, which takes
/// answers of the system's for bugs of the program. A firewall's refusal
/// (`EPERM`) is one. On Darwin and the BSDs a signal makes another: it calls
/// `connect` again after `EINTR`, but the first call goes on by itself, so
/// the second finds the socket connected or connecting; the signal is
/// `Io.Threaded`'s own, sent to cancel a task, and can reach the thread once
/// it runs another. On Windows it names `ConnectionRefused` and
/// `SystemResources` alone. An `Io` that wraps one keeps its connect.
fn stdConnects(io: Io) bool {
    if (system.of(io) == null) return false;
    return io.vtable.netConnectIp == Io.Threaded.global_single_threaded.io().vtable.netConnectIp;
}

/// A connection made by `io`'s own connect, with `options.timeout` kept: in
/// the kernel on a runtime's task, else by racing the connect against a
/// timer, each a task of its own, the timer started first; with no task
/// for either the connect is refused before it starts.
fn throughIo(io: Io, address: *const net.IpAddress, options: Options) Error!Connected {
    const plain: net.IpAddress.ConnectOptions = .{ .mode = options.mode, .protocol = options.protocol };
    if (options.timeout == .none) return .{ .stream = .init(try address.connect(io, plain)) };
    if (native.runtimeOf(io)) |core| if (onTask(core)) {
        var timed = plain;
        timed.timeout = options.timeout;
        return .{ .stream = .init(try address.connect(io, timed)) };
    };
    const deadline = options.timeout.toDeadline(io);
    const Race = union(enum) {
        connected: Error!owned.Stream,
        expired: Io.Cancelable!void,
    };
    var buffer: [2]Race = undefined;
    var race: Io.Select(Race) = .init(io, &buffer);
    defer while (race.cancel()) |late| switch (late) {
        // A late connect's stream, where it made one, is nobody's: closed.
        .connected => |result| if (result catch null) |stream| {
            var held = stream;
            held.deinit(io);
        },
        .expired => {},
    };
    // The timer first: the connect is started only once its bound is kept.
    race.concurrent(.expired, Io.Timeout.sleep, .{ deadline, io }) catch return error.ConcurrencyUnavailable;
    race.concurrent(.connected, connectOwned, .{ address, io, plain }) catch return error.ConcurrencyUnavailable;
    return switch (try race.await()) {
        .connected => |result| .{ .stream = try result },
        .expired => |result| expired: {
            try result;
            // A connection already made remains the caller's, even if the
            // timer's result reached the select first.
            while (race.cancel()) |late| switch (late) {
                // A late connect that failed made no stream: the timeout stands.
                .connected => |connected| break :expired .{ .stream = connected catch break :expired error.Timeout },
                .expired => {},
            };
            break :expired error.Timeout;
        },
    };
}

/// The race's connect: the stream it makes, owned from the moment it exists, so the select's
/// result holds an owner, never a bare stream.
fn connectOwned(address: *const net.IpAddress, io: Io, options: net.IpAddress.ConnectOptions) Error!owned.Stream {
    return .init(try address.connect(io, options));
}

pub const UnixError = net.UnixAddress.ConnectError || error{NameTooLong};

/// Whether a Unix socket's `path` fits the system's socket address, the
/// zero that ends it included: `connectUnix` refuses one that does not, and
/// std's `UnixAddress.listen` must not be given one. std's own limit,
/// `UnixAddress.max_len`, is Linux's 108 on every POSIX system, where macOS
/// and the BSDs hold 104, and it copies a path between the two past the
/// address. On Windows the address holds 108 too, and a connect to a longer
/// path, which std's listen takes there, is refused.
pub const unixPathFits = system.unixPathFits;

/// A Unix stream socket connected to `address` on any `Io`, its errors
/// std's names for them everywhere: `ConnectionRefused` where nothing
/// listens at the path, `FileNotFound` where there is none. A runtime, and
/// every system but Windows, connects by `UnixAddress.connect`; on Windows
/// any other `Io` connects through Winsock (`sys/unix/windows.zig`), where
/// std 0.17's `Io.Threaded` drives AFD itself and the system refuses it.
/// Under a hooked `Io` (`reactor.testing`) it is the `Io`'s connect on
/// Windows too: a simulation's sockets are not Winsock's.
/// A Unix socket answers at once, but on Linux one whose listener has a
/// full backlog, which the connect waits for, cancelably. A path
/// that does not fit the system's socket address is `NameTooLong`, before
/// any socket is made: std 0.17's `Io.Threaded` copies one past the room.
pub fn connectUnix(io: Io, address: *const net.UnixAddress) UnixError!owned.Stream {
    if (!system.unixPathFits(address.path)) return error.NameTooLong;
    if (builtin.target.os.tag != .windows or native.runtimeOf(io) != null) return .init(try address.connect(io));
    const sys = system.of(io) orelse return .init(try address.connect(io));
    try io.checkCancel();
    const handle = try sys.call(.unix_windows_connect, .{address});
    return .init(.{ .socket = .{ .handle = handle, .address = .{ .ip4 = .loopback(0) } } });
}

/// The runtime `io` is, when the caller is one of its tasks and it has a
/// backend: its connect is the backend's.
fn runtimeTask(io: Io) ?*Core {
    const core = native.runtimeOf(io) orelse return null;
    const entered = native.enter();
    defer native.leave(entered);
    return if (native.taskRuntime(core) and core.backendKind() != null) core else null;
}

/// A connection on a socket reactor makes itself, for what has to come
/// before the connect: the options, the bind and the interface.
fn made(io: Io, address: *const net.IpAddress, options: Options) Error!Connected {
    if (options.local_address) |local| if (@as(net.IpAddress.Family, local) != @as(net.IpAddress.Family, address.*)) return error.AddressFamilyUnsupported;
    // Under an `Io` whose sockets are not the system's (a test's hook,
    // `reactor.testing`) no socket is made here: the hook makes the
    // connection, told what this one would have done to its socket.
    const sys = system.of(io) orelse {
        const hook = seam.hookOf(io).?; // no system is had only under a hooked Io
        const socket = try hook.connect(hook.ctx, address, .{
            .local_address = options.local_address,
            .reuse_address = options.reuse_address,
            .interface = options.interface,
            .mode = options.mode,
            .protocol = options.protocol,
            .timeout = options.timeout,
            .asked = options_file.told(options.socket.unconnected()),
        });
        return .{ .stream = .init(.{ .socket = socket }) };
    };
    const core = runtimeTask(io);
    // A readiness backend connects in non-blocking mode, as any other `Io`
    // does here: a socket made in it is spared the switch there and back,
    // as the runtime's own connect makes it (`netConnectIp`).
    const start: system.SocketStart = if (core) |c| (if (c.backendKind() == .epoll or c.backendKind() == .kqueue) .nonblocking else .blocking) else .nonblocking;
    const socket: net.Socket = .{ .handle = try open(sys, address, options, start), .address = address.* };
    errdefer socket.close(io);
    try sys.call(.option_interface, .{ socket.handle, address.*, options.interface, .sends });
    if (core != null) {
        const entered = native.enter();
        defer native.leave(entered);
        const p = Scheduler.processor().?;
        var op: Loop.Op = .{ .backend = .{ .kind = .{ .connect = .{ .socket = socket.handle, .address = .{ .ip = address.* }, .nonblocking = start == .nonblocking } } } };
        perform.run(&op, .{ .deadline = perform.deadline(p, options.timeout) }) catch |err| return switch (err) {
            error.Canceled => error.Canceled,
            error.Timeout => error.Timeout,
            error.SystemResources => error.SystemResources,
        };
        op.backend.result.connect catch |err| return switch (err) {
            inline else => |e| narrow: {
                // Every name of each error compared at compile time.
                @setEvalBranchQuota(4000);
                inline for (@typeInfo(Error).error_set.error_names.?) |name| if (comptime std.mem.eql(u8, name, @errorName(e))) break :narrow @field(Error, name);
                break :narrow error.Unexpected;
            },
        };
        // Where a send ignores `MSG_DONTWAIT` (Darwin) a readiness loop
        // writes only to sockets in non-blocking mode: it stays so.
        if (start == .nonblocking and system.send_honors_dontwait) try sys.call(.socket_set_blocking, .{socket.handle});
        return .{ .stream = .init(.{ .socket = .{ .handle = socket.handle, .address = try sys.call(.dial_local, .{ io, socket.handle }) } }) };
    }
    if (builtin.target.os.tag == .windows) {
        const Race = union(enum) { connected: Error!void, expired: Io.Cancelable!void };
        var buffer: [2]Race = undefined;
        var race: Io.Select(Race) = .init(io, &buffer);
        defer while (race.cancel()) |_| {};
        // The timer first: the connect is started only once its bound is
        // kept. With no timeout asked the connect runs on this task when no
        // other can be had.
        if (options.timeout != .none) race.concurrent(.expired, Io.Timeout.sleep, .{ options.timeout.toDeadline(io), io }) catch return error.ConcurrencyUnavailable;
        race.concurrent(.connected, windowsConnect, .{ sys, io, socket.handle, address }) catch {
            if (options.timeout != .none) return error.ConcurrencyUnavailable;
            try windowsConnect(sys, io, socket.handle, address);
            return .{ .stream = .init(.{ .socket = .{ .handle = socket.handle, .address = try sys.call(.dial_local, .{ io, socket.handle }) } }) };
        };
        switch (try race.await()) {
            .connected => |result| try result,
            .expired => |result| {
                try result;
                while (race.cancel()) |late| switch (late) {
                    // A late connect that failed: the timeout stands.
                    .connected => |connected| {
                        connected catch return error.Timeout;
                        return .{ .stream = .init(.{ .socket = .{ .handle = socket.handle, .address = try sys.call(.dial_local, .{ io, socket.handle }) } }) };
                    },
                    .expired => {},
                };
                return error.Timeout;
            },
        }
    } else {
        if (!try sys.call(.dial_start, .{ socket.handle, address })) {
            sys.call(.wait, .{ io, system.Waitable{ .writable = socket.handle }, options.timeout }) catch |err| return switch (err) {
                error.Canceled => error.Canceled,
                error.Timeout => error.Timeout,
                else => error.Unexpected,
            };
            try sys.call(.dial_finish, .{socket.handle});
        }
        try sys.call(.socket_set_blocking, .{socket.handle});
    }
    return .{ .stream = .init(.{ .socket = .{ .handle = socket.handle, .address = try sys.call(.dial_local, .{ io, socket.handle }) } }) };
}

/// A socket for a connection to `peer`, its options set and its local end
/// bound as `options` ask, not yet connected. On POSIX a socket with no
/// local end asked for is not bound: a bind to port 0 takes a port unique
/// across every destination, and many connections run the ephemeral range
/// out, where a connect picks its port per destination. AFD binds a socket
/// before it connects, as std binds it.
fn open(sys: system.System, peer: *const net.IpAddress, options: Options, start: system.SocketStart) Error!net.Socket.Handle {
    const family = Io.Threaded.posixAddressFamily(peer);
    if (builtin.target.os.tag == .windows) if (options.local_address) |*local| {
        const handle = try sys.call(.afd_open, .{ family, options.mode, options.protocol });
        errdefer sys.call(.socket_close, .{handle});
        try prepare(sys, handle, peer.*, options);
        _ = sys.call(.afd_bind, .{ handle, local, system.AfdShare.of(local, options.reuse_address) }) catch |err| return switch (err) {
            error.AddressInUse => error.AddressUnavailable,
            else => |e| e,
        };
        return handle;
    };
    const handle = try sys.call(.socket_open, .{ family, options.mode, options.protocol, start });
    errdefer sys.call(.socket_close, .{handle});
    try prepare(sys, handle, peer.*, options);
    if (builtin.target.os.tag != .windows) if (options.local_address) |*local| try sys.call(.dial_bind, .{ handle, local });
    return handle;
}

/// What is set before the bind: the port's sharing and the options.
fn prepare(sys: system.System, handle: net.Socket.Handle, peer: net.IpAddress, options: Options) Error!void {
    if (options.reuse_address) try options_file.reuse(sys, handle);
    try options_file.apply(sys, handle, peer, options.socket.unconnected());
}

/// AFD's connect, as a task of its own runs it.
fn windowsConnect(sys: system.System, io: Io, handle: net.Socket.Handle, address: *const net.IpAddress) Error!void {
    return sys.call(.dial_windows_connect, .{ io, handle, address });
}

test "a socket made for its options alone is not bound before its connect" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest; // AFD binds every socket before it connects
    const sys = system.of(std.testing.io).?;
    const peer: net.IpAddress = .{ .ip4 = .loopback(9) };
    const handle = try open(sys, &peer, .{ .socket = .{ .nodelay = true } }, .blocking);
    defer sys.call(.socket_close, .{handle});
    try std.testing.expectEqual(@as(u16, 0), (try sys.call(.socket_local_address, .{handle})).getPort());
    const bound = try open(sys, &peer, .{ .socket = .{ .nodelay = true }, .local_address = .{ .ip4 = .loopback(0) } }, .blocking);
    defer sys.call(.socket_close, .{bound});
    try std.testing.expect((try sys.call(.socket_local_address, .{bound})).getPort() != 0);
}
