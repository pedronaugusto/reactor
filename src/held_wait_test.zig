//! A wait on the system's descriptors from a runtime's task, through an
//! `Io` that is not the runtime: std's, or a layer over the runtime that
//! refuses concurrency. The wait is the task's loop's, so the task's
//! processor goes on running its other tasks and reaping its completions
//! meanwhile, on every backend: whether or not the monitor hands a blocked
//! thread's processor on, which it never does on io_uring, whose rings are
//! each one thread's.
const builtin = @import("builtin");
const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const posix = std.posix;

const reactor = @import("reactor.zig");
const supported = @import("Scheduler.zig").supported;

/// Each backend as it comes, and with no monitor: on io_uring nothing hands
/// a processor on either way, and elsewhere the second is a runtime whose
/// processors are not handed on.
const backends: []const reactor.Runtime.Options = switch (builtin.target.os.tag) {
    .linux => &.{ with(.io_uring, null), with(.epoll, null), with(.epoll, false) },
    .windows => &.{},
    else => &.{ with(.kqueue, null), with(.kqueue, false) },
};

/// A worker beside the home thread, so the readiness backends' monitor runs
/// where it is on, and may hand the home processor on.
fn with(backend: @FieldType(reactor.Runtime.Options, "backend"), monitor: ?bool) reactor.Runtime.Options {
    return .{ .backend = backend, .workers = 1, .max_tasks = 64, .stack_size = .fromRaw(256 << 10), .monitor = monitor };
}

/// An `Io` over another with no concurrent batch: a wait through it has no
/// task and no batch of the `Io`'s to wait in.
const Unbatched = @import("shakedown").Layer(u8, .{
    .batchAwaitConcurrent = struct {
        fn awaitBatch(_: ?*anyopaque, _: *Io.Batch, _: Io.Timeout) Io.Batch.AwaitConcurrentError!void {
            return error.ConcurrencyUnavailable;
        }
    }.awaitBatch,
});

fn pipe() ![2]posix.fd_t {
    return Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
}

/// Through the runtime's `Io`, which tells every loop: a readiness backend
/// keeps a descriptor registered across waits, and a number closed behind
/// its back that comes back for the next pipe would be waited on through a
/// registration the kernel dropped (`Loop.closing`).
fn closeAll(io: Io, fds: []const posix.fd_t) void {
    for (fds) |fd| (Io.File{ .handle = fd, .flags = .{ .nonblocking = true } }).close(io);
}

/// Waits on its own loop for a byte on `in`, and answers it on `out`.
fn answer(io: Io, in: posix.fd_t, out: posix.fd_t) !void {
    try reactor.wait(io, .{ .readable = in }, .none);
    var byte: [1]u8 = undefined;
    if (posix.system.read(in, &byte, 1) != 1) return error.NoByte;
    if (posix.system.write(out, &byte, 1) != 1) return error.NoAnswer;
}

const Through = enum { threaded, unbatched_layer };

/// The root asks a task started on its own processor, and waits for the
/// answer through `through`. The task waits in the processor's LIFO slot,
/// which no other worker takes from: only the root's processor runs it,
/// and only while the root's wait leaves it to.
fn ask(r: *reactor.Runtime, through: Through) !void {
    const io = r.io();
    const asked = try pipe();
    defer closeAll(io, &asked);
    const answered = try pipe();
    defer closeAll(io, &answered);
    var answering = try io.concurrent(answer, .{ io, asked[0], answered[1] });
    errdefer answering.cancel(io) catch {};
    if (posix.system.write(asked[1], "x", 1) != 1) return error.NoQuestion;
    var layer: Unbatched = .init(io, 0);
    const waiting: Io = switch (through) {
        .threaded => testing.io,
        .unbatched_layer => layer.io(),
    };
    const two_seconds: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } };
    try reactor.wait(waiting, .{ .readable = answered[0] }, two_seconds);
    try answering.await(io);
}

/// The root's call through another `Io` that blocks until the answer: on
/// the calling thread it would hold the processor the answering task waits
/// on, so it runs on the runtime's lane.
fn block(r: *reactor.Runtime) !void {
    const io = r.io();
    const asked = try pipe();
    defer closeAll(io, &asked);
    const answered = try pipe();
    defer closeAll(io, &answered);
    var answering = try io.concurrent(answer, .{ io, asked[0], answered[1] });
    errdefer answering.cancel(io) catch {};
    if (posix.system.write(asked[1], "x", 1) != 1) return error.NoQuestion;
    if (!try reactor.blocking(testing.io, .general, awaitAnswer, .{answered[0]})) return error.NoAnswerInTime;
    try answering.await(io);
}

const Case = enum { threaded, unbatched_layer, blocking };

/// `cases` on a runtime of each backend, a failure naming the backend, its
/// monitor and the case.
fn onEveryBackend(comptime cases: []const Case) !void {
    if (!supported or builtin.target.os.tag == .windows) return error.SkipZigTest;
    for (backends) |options| {
        var r: reactor.Runtime = undefined;
        r.init(testing.allocator, options) catch |err| switch (err) {
            error.BackendUnavailable => continue,
            else => return err,
        };
        defer r.deinit();
        try r.start();
        inline for (cases) |case| {
            const ran = switch (case) {
                .threaded => ask(&r, .threaded),
                .unbatched_layer => ask(&r, .unbatched_layer),
                .blocking => block(&r),
            };
            ran catch |err| {
                const monitor = if (options.monitor) |on| (if (on) "on" else "off") else "default";
                std.debug.print("{t}, monitor {s}, {t}: {t}\n", .{ options.backend, monitor, case, err });
                return err;
            };
        }
    }
}

test "a runtime's task waiting through another Io lets the tasks of its processor run, on every backend" {
    try onEveryBackend(&.{ .threaded, .unbatched_layer });
}

test "a task's blocking call through another Io goes to the runtime's lane, and the tasks of its processor run meanwhile" {
    try onEveryBackend(&.{.blocking});
}

/// Polls `fd` on the calling thread, for up to two seconds: whether it was
/// readable.
fn awaitAnswer(fd: posix.fd_t) bool {
    var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    const ready = posix.poll(&fds, 2000) catch return false;
    return ready == 1;
}
