//! An operation on a socket or a named pipe ended at its deadline, on any
//! `Io`: one call, `operate`, on the target's `Watch`; and `sendFile`, a
//! file's bytes sent by the kernel under the same.
//!
//! On a runtime each operation carries its own deadline into the kernel
//! (`operateTimeout`, which never returns while the kernel holds the
//! buffer); a thread outside it has the runtime bound it the same, its write
//! kept to what a socket with room takes at once. Any other `Io` cannot always bound an operation itself
//! (`Io.Threaded` refuses a timed read or write on Windows, and on POSIX a
//! timed write waits only for the socket to take bytes, then blocks in
//! `sendmsg` while the peer keeps its window shut), so there the operation
//! runs in a task of its own, raced against its deadline, and a deadline
//! that comes first ends it by the `Io`'s own cancel: a signal that breaks
//! the blocked call on POSIX, the pending request canceled on Windows. That
//! ends a wait on any socket, a datagram socket's receive as well as a
//! stream's read, where a shutdown ends only a connection's, and a pipe's
//! read as well. With no task to spare, the `Io` bounds the operation where
//! it can, and where it cannot (`Io.Threaded` on Windows) a stream socket's
//! read or write is bounded on the calling thread (`system/bounded.zig`).
//!
//! Either way a deadline that fires poisons the target: every later
//! operation on it reports the deadline, and a socket's connection is shut
//! down (`abort`) so its peer sees it ended too.
const std = @import("std");
const Io = std.Io;

const native = @import("../native.zig");
const Core = @import("../../runtime/Core.zig");
const send_file = @import("../../runtime/send_file.zig");
const abort = @import("abort.zig").abort;
const timeout = @import("../../ops/timeout.zig");
const system = @import("system.zig");
const sendfile = @import("../../sys/sendfile.zig");
const Raised = @import("../../sync/Raised.zig");

/// One socket's or named pipe's operations under deadlines: whether one
/// fired. It owns nothing: the target is named by its handle.
pub const Watch = struct {
    target: Target,
    /// Raised once a deadline fired: the target is poisoned.
    fired: Raised = .{},

    /// What the operations are on.
    pub const Target = union(enum) {
        socket: Io.net.Socket.Handle,
        /// A named pipe, Windows'.
        pipe: Io.File.Handle,
    };

    pub fn init(socket: Io.net.Socket.Handle) Watch {
        return .{ .target = .{ .socket = socket } };
    }

    pub fn initPipe(pipe: Io.File) Watch {
        return .{ .target = .{ .pipe = pipe.handle } };
    }

    /// Poisons the target once its deadline fired: a socket's connection
    /// is shut down; a pipe's is left to `fired`, which refuses the
    /// operations after.
    fn end(w: *const Watch, io: Io) void {
        switch (w.target) {
            .socket => |socket| abort(io, socket),
            .pipe => {},
        }
    }

    /// The deadline fired: the target poisoned and ended.
    fn expire(w: *Watch, io: Io) error{Timeout} {
        _ = w.fired.raise(.acq_rel);
        w.end(io);
        return error.Timeout;
    }
};

/// `Timeout` when the deadline ended the operation, or one fired before on
/// the target. `ConcurrencyUnavailable` when nothing could bound the
/// operation, and it was not started: no task could be had to run it in, and
/// it is none the `Io` or the calling thread can bound.
pub const OperateError = Io.Cancelable || error{ Timeout, ConcurrencyUnavailable };

/// One operation on `w`'s target, ended at `deadline`: `Timeout` when the
/// deadline ended it, else its result. A result the operation reached
/// before the deadline is returned even when the deadline fired, though
/// the target is poisoned then.
///
/// Off a runtime it races the operation in a task of its own. With no task
/// to be had, the `Io` bounds it where it can (`operateTimeout`, a write
/// sent a piece at a time, and so short), and where it cannot, a stream
/// socket's read or write is bounded on the calling thread (`system/bounded.zig`).
/// Anything else (a datagram send, a pipe's operation the `Io` cannot
/// bound, any operation under a hooked `Io`, `reactor.testing`) returns
/// `ConcurrencyUnavailable` before it starts, never run unbounded.
pub fn operate(io: Io, w: *Watch, operation: Io.Operation, deadline: Io.Clock.Timestamp) OperateError!Io.Operation.Result {
    if (w.fired.raised(.acquire)) return error.Timeout;
    if (native.runtimeOf(io)) |core| {
        // On a thread outside the runtime std's own code may run it.
        var first: [1][]const u8 = undefined;
        const asked = if (onTask(core)) operation else piece(operation, &first);
        if (io.operateTimeout(asked, .{ .deadline = deadline })) |result| return result else |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Timeout => return w.expire(io),
            // No evented form. Device control runs unbounded, as std's does;
            // a call on a handle opened for synchronous ones is raced, its
            // cancel ending it on its lane.
            error.ConcurrencyUnavailable => if (operation == .device_io_control) return io.operate(operation),
        }
        return timeout.race(io, operation, .{ .deadline = deadline }) catch |err| switch (err) {
            error.Canceled => error.Canceled,
            error.ConcurrencyUnavailable => error.ConcurrencyUnavailable,
            error.Timeout => w.expire(io),
        };
    }
    return timeout.race(io, operation, .{ .deadline = deadline }) catch |err| switch (err) {
        error.Canceled => error.Canceled,
        error.ConcurrencyUnavailable => alone(io, w, operation, deadline),
        error.Timeout => w.expire(io),
    };
}

/// What `operate` and `Io.net.Stream.Writer.sendFile` can fail with.
/// `Unimplemented`: nothing was sent, and the caller reads the file and sends
/// its bytes by `operate`.
pub const SendFileError = OperateError || Io.net.Stream.Writer.WriteFileError;

/// `header`, then bytes of the file `file_reader` reads, at most `limit` of
/// them, sent to `w`'s socket by the kernel where it can: how many bytes went,
/// the header's among them. One call sends a part, as a write does, and the
/// reader moves on by it: call again, without what was sent of `header`,
/// until `EndOfStream`. `Timeout` when `deadline` passed first: the socket is
/// poisoned and its connection shut down, as by `operate`. A peer that stops
/// reading is ended by it, and so is one that reads too slowly, when every
/// call is given the same deadline. Reading the file is not bounded.
///
/// The kernel sends on a runtime, on Linux and Darwin. Anywhere else it is
/// `Unimplemented`, as the writer's own call is.
pub fn sendFile(io: Io, w: *Watch, header: []const u8, file_reader: *Io.File.Reader, limit: Io.Limit, deadline: Io.Clock.Timestamp) SendFileError!usize {
    if (w.fired.raised(.acquire)) return error.Timeout;
    const socket = switch (w.target) {
        .socket => |socket| socket,
        .pipe => return error.Unimplemented,
    };
    if (comptime !sendfile.supported) return error.Unimplemented;
    const core = native.runtimeOf(io) orelse return error.Unimplemented;
    var held: [1][]const u8 = undefined;
    if (send_file.inMemory(socket, header, file_reader, limit, &held)) |write| {
        const result = try operate(io, w, write, deadline);
        const n = try result.net_write;
        file_reader.interface.toss(n -| header.len);
        return n;
    }
    const sent = sent: {
        const entered = native.enter();
        defer native.leave(entered);
        break :sent send_file.fromKernel(core, socket, file_reader, limit, deadline);
    };
    return sent catch |err| switch (err) {
        error.Timeout => w.expire(io),
        else => |e| e,
    };
}

/// Whether the caller is one of `core`'s tasks, read as a call in.
fn onTask(core: *Core) bool {
    const entered = native.enter();
    defer native.leave(entered);
    return native.taskRuntime(core);
}

/// The most a write sends with no task to race it in, where the `Io`
/// bounds it: a socket reported writable takes this much at once on every
/// system reactor targets (at least `SO_SNDLOWAT`'s 2048 bytes on Darwin
/// and the BSDs; on Linux one segment, which a send that saw room is never
/// held for), so the send after the wait cannot block.
const alone_write_max = 1024;

/// `operation`, a write cut to `alone_write_max` bytes, held in `first`.
fn piece(operation: Io.Operation, first: *[1][]const u8) Io.Operation {
    switch (operation) {
        .net_write => |o| {
            const chunk = system.firstChunk(o);
            first[0] = chunk[0..@min(chunk.len, alone_write_max)];
            return .{ .net_write = .{ .socket_handle = o.socket_handle, .data = first, .control = o.control } };
        },
        else => return operation,
    }
}

/// `operation` with no task to race it in: bounded by the `Io` itself
/// (`operateTimeout`, a write capped at `alone_write_max`), which keeps an
/// `Io` that is no system's (a simulation) to its own sockets; where the
/// `Io` cannot (`Io.Threaded` on Windows), a stream socket's operation is
/// bounded on the calling thread (`system/bounded.zig`).
fn alone(io: Io, w: *Watch, operation: Io.Operation, deadline: Io.Clock.Timestamp) OperateError!Io.Operation.Result {
    var first: [1][]const u8 = undefined;
    if (io.operateTimeout(piece(operation, &first), .{ .deadline = deadline })) |result| return result else |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.Timeout => return w.expire(io),
        error.ConcurrencyUnavailable => {},
    }
    // Under a hooked `Io` (`reactor.testing`) no raw call runs on its
    // handles, which are not the system's: not started.
    const sys = system.of(io) orelse return error.ConcurrencyUnavailable;
    return switch (w.target) {
        .socket => |socket| sys.call(.bounded_operate, .{ io, socket, operation, deadline }) catch |err| switch (err) {
            error.Canceled => error.Canceled,
            error.ConcurrencyUnavailable => error.ConcurrencyUnavailable,
            error.Timeout => w.expire(io),
        },
        .pipe => error.ConcurrencyUnavailable,
    };
}
