//! Reads of a Unix socket that hear its end. A read that begins to wait just as
//! the other end shuts its sending side can miss that and wait for good on
//! Windows and macOS, though the socket is readable when asked anew, and on
//! Windows just as it closes too: no read here waits.
const builtin = @import("builtin");
const std = @import("std");
const aegis = @import("aegis");
const Io = std.Io;
const net = Io.net;
const windows = std.os.windows;

const clock = @import("../../clock.zig");
const native = @import("../native.zig");
const system = @import("system.zig");
const peek = @import("peek.zig").peek;

/// Whether the system's own waiting read can miss the other end's end: on
/// Windows (OpenJDK's JDK-8279916) and on macOS. A socket whose own sending
/// side is shut hears it.
pub const misses_end = builtin.target.os.tag == .windows or builtin.target.os.tag.isDarwin();

/// Whether `handle`, a listening or a connected socket, is a Unix one, as the
/// system says: std's `Stream` and `Server` hold an IP address whichever they
/// are. For a server that is given a listener and is to read what it accepts
/// by `readUnix`; one question for each listener is enough. Null where the
/// system does not say, and under a hooked `Io` (`reactor.testing`), whose
/// sockets are not the system's: `readUnix` reads a socket of any kind, so
/// that is the read for one it is not known of.
pub fn isUnix(io: Io, handle: net.Socket.Handle) ?bool {
    const sys = system.of(io) orelse return null;
    return sys.call(.socket_is_unix, .{handle});
}

pub const Peer = system.Peer;
pub const PeerError = system.PeerError;

/// The process at the other end of `handle`, a connected Unix socket: its
/// number, its user and its group, each as far as the system says. The kernel
/// noted them, the process said nothing of itself: a client's as it
/// connected, a server's as it began to listen, a pair's as it was made. So
/// they hold after a change of user, and an answer to a client goes to that
/// user or to a process it gave the socket to. The number is another process's
/// once that one has ended: ask by user, not by number, what a client may do.
///
/// Linux and the BSDs say all three. Apple's systems do too, the number that
/// of the last process to use the other end, and none once it is closed.
/// Windows says the number alone. Under a
/// hooked `Io` (`reactor.testing`), whose sockets are not the system's,
/// `OptionUnsupported`.
pub fn unixPeer(io: Io, handle: net.Socket.Handle) PeerError!Peer {
    const sys = system.of(io) orelse return error.OptionUnsupported;
    return sys.call(.unix_peer, .{handle});
}

/// How long one wait for readiness lasts before the socket is looked at
/// again. On Windows until it is ready: AFD's poll was never seen to miss the
/// end. On macOS the wait can miss it as a read can.
const again: ?clock.Span = if (builtin.target.os.tag == .windows) null else .literal("100ms");

/// Why a `readUnix` brought nothing. `Timeout`: the whole time went by and
/// nothing came, nothing was taken, and the socket is as it was. `ConcurrencyUnavailable`:
/// this `Io` cannot bound a read, and none was begun; only with a time.
pub const ReadUnixError = net.Stream.Reader.Error || Io.Timeout.Error || Io.ConcurrentError;

/// Reads what `stream`, a connected Unix socket only this caller reads, has
/// for `buffer`, waiting up to `timeout` for the first of it; 0 is the other
/// end's end. Over any `Io`. What comes just as the time ends is given now or
/// by the next read; a time already past looks once.
///
/// On Windows and macOS a read of std's that begins to wait just as the
/// other end shuts its sending side can miss that, and wait for good; on
/// Windows just as it closes too, which macOS was never seen to miss. This one takes
/// what is there and, with nothing there, waits for readiness: on macOS
/// looking again every 100 ms, so an idle socket costs ten wakes a second
/// there. On Windows the socket is non-blocking from then on, which std's
/// reads and writes of it, all overlapped, do not heed. A runtime, whose own
/// reads hear the end, a hooked `Io` (`reactor.testing`) and every other
/// system read by the `Io` itself.
pub fn readUnix(io: Io, stream: net.Stream, buffer: []u8, timeout: Io.Timeout) ReadUnixError!usize {
    aegis.assert.invariant(buffer.len > 0, "a read has room for a byte");
    if (!misses_end or native.runtimeOf(io) != null) return readWithin(io, stream, buffer, timeout);
    const sys = system.of(io) orelse return readWithin(io, stream, buffer, timeout);
    const deadline = aegis.units.clampTimeout(timeout).toDeadline(io);
    if (builtin.target.os.tag == .windows) try neverBlock(io, stream);
    while (true) {
        if (try readNow(io, stream, buffer)) |n| return n;
        // The wait's end, by the time too, is followed by a look.
        if (deadline.toDurationFromNow(io)) |left| if (clock.spent(left.raw)) return error.Timeout;
        sys.call(.wait, .{ io, system.Waitable{ .readable = stream.socket.handle }, nextWait(io, deadline) }) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => return error.Canceled,
            error.Unsupported, error.Unexpected => return error.Unexpected,
        };
    }
}

/// How long the next wait lasts: to `deadline`, or to the next look.
fn nextWait(io: Io, deadline: Io.Timeout) Io.Timeout {
    const look = again orelse return deadline;
    const left = deadline.toDurationFromNow(io) orelse return .{ .duration = .{ .raw = look.toIoDuration(), .clock = .awake } };
    return .{ .duration = .{ .raw = if (clock.spanOf(left.raw).compare(look) == .lt) left.raw else look.toIoDuration(), .clock = left.clock } };
}

/// A reader over `stream`, a connected Unix socket only it reads, whose
/// every read is `readUnix`'s, for as long as it takes. As std's, it keeps why
/// a read failed in `err`.
pub fn unixReader(stream: net.Stream, io: Io, buffer: []u8) net.Stream.Reader {
    var r = stream.reader(io, buffer);
    r.interface.vtable = &.{ .stream = streamUnix, .readVec = readVecUnix };
    return r;
}

fn streamUnix(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
    var data: [1][]u8 = .{limit.slice(try w.writableSliceGreedy(1))};
    const n = try readVecUnix(r, &data);
    w.advance(n);
    return n;
}

fn readVecUnix(r: *Io.Reader, data: [][]u8) Io.Reader.Error!usize {
    const s: *net.Stream.Reader = @alignCast(@fieldParentPtr("interface", r));
    var rooms: [8][]u8 = undefined;
    const count, const asked = try r.writableVector(&rooms, data);
    aegis.assert.invariant(count > 0, "a read has somewhere to go");
    const n = readUnix(s.io, s.stream, rooms[0], .none) catch |err| {
        s.err = switch (err) {
            error.Timeout, error.ConcurrencyUnavailable => unreachable, // unreachable: a read with no time to keep has neither
            else => |e| e,
        };
        return error.ReadFailed;
    };
    if (n == 0) return error.EndOfStream;
    if (n <= asked) return n;
    // Into the reader's own buffer, as nothing else was asked for.
    r.end += n - asked;
    return asked;
}

/// The `Io`'s own read, within `timeout`, all of it: `Io.Threaded` waits in
/// whole milliseconds, the part of one that is left cut off, so its
/// `Timeout` can come before the time has. What is left is slept, and
/// followed by a look.
fn readWithin(io: Io, stream: net.Stream, buffer: []u8, timeout: Io.Timeout) ReadUnixError!usize {
    if (timeout == .none) return readStream(io, stream, buffer);
    const deadline = aegis.units.clampTimeout(timeout).toDeadline(io);
    var data: [1][]u8 = .{buffer};
    while (true) {
        const result = io.operateTimeout(.{ .net_read = .{ .socket_handle = stream.socket.handle, .data = &data } }, deadline) catch |err| switch (err) {
            error.Timeout => {
                if (deadline.toDurationFromNow(io)) |left| if (clock.spent(left.raw)) return error.Timeout;
                try deadline.sleep(io);
                continue;
            },
            else => |e| return e,
        };
        return (try result.net_read).data_len;
    }
}

/// The `Io`'s own read, for a socket known not to need `readUnix`: what
/// `stream` has for `buffer`, waiting for the first of it; 0 is the other end's
/// end.
pub fn readStream(io: Io, stream: net.Stream, buffer: []u8) net.Stream.Reader.Error!usize {
    var data: [1][]u8 = .{buffer};
    return stream.read(io, &data);
}

/// What `stream` has for `buffer` now, null with nothing there.
fn readNow(io: Io, stream: net.Stream, buffer: []u8) net.Stream.Reader.Error!?usize {
    if (builtin.target.os.tag != .windows) {
        // With bytes there, the end or an error, a read returns at once: no
        // other reader takes them first.
        if (peek(io, stream.socket.handle) == .idle) return null;
        return try readStream(io, stream, buffer);
    }
    var into: [1]windows.AFD.WSABUF(.@"var") = .{.{ .len = std.math.lossyCast(u32, buffer.len), .buf = buffer.ptr }};
    // Not overlapped, it is refused on a non-blocking socket where it would wait.
    const receive: windows.AFD.RECV_INFO = .{ .BufferArray = &into, .BufferCount = into.len, .AfdFlags = .{ .NO_FAST_IO = true }, .TdiFlags = .{ .NORMAL = true } };
    const done = try afdControl(io, stream, .{ .nonblocking = true }, windows.IOCTL.AFD.RECEIVE, std.mem.asBytes(&receive));
    return switch (done.u.Status) {
        .SUCCESS => done.Information,
        .DEVICE_NOT_READY => null,
        .INSUFFICIENT_RESOURCES => error.SystemResources,
        .CONNECTION_RESET, .REMOTE_DISCONNECT, .LOCAL_DISCONNECT => error.ConnectionResetByPeer,
        .IO_TIMEOUT => error.ConnectionTimedOut,
        else => |status| windows.unexpectedStatus(status),
    };
}

/// Windows: what `ioctlsocket` does with `FIONBIO`, for a socket Winsock did
/// not make.
fn neverBlock(io: Io, stream: net.Stream) net.Stream.Reader.Error!void {
    // `AFD_INFORMATION`, its union told by `AFD_NONBLOCKING_MODE`.
    const Information = extern struct { kind: u32, value: extern union { boolean: u8, large: i64 } };
    var mode: Information = .{ .kind = 2, .value = .{ .large = 0 } };
    mode.value.boolean = 1;
    // The driver answers this one within the call, and calls nothing back:
    // asked as for one that may take its time, std would wait for that.
    const done = try afdControl(io, stream, .{ .nonblocking = false }, windows.IOCTL.AFD.SET_INFORMATION, std.mem.asBytes(&mode));
    if (done.u.Status != .SUCCESS) return windows.unexpectedStatus(done.u.Status);
}

fn afdControl(io: Io, stream: net.Stream, flags: Io.File.Flags, code: windows.CTL_CODE, in: []const u8) Io.Cancelable!windows.IO_STATUS_BLOCK {
    const done = try io.operate(.{ .device_io_control = .{
        .file = .{ .handle = stream.socket.handle, .flags = flags },
        .code = code,
        .in = in,
    } });
    return done.device_io_control;
}
