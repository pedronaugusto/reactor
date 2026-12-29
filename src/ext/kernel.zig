//! Native request escapes. The loop owns the completion token; callers
//! own the prepared arguments, which remain pinned until completion.
const builtin = @import("builtin");
const std = @import("std");
const seam = @import("seam");
const Io = std.Io;
const Loop = @import("../Loop.zig");
const backend = @import("../backend.zig");
const Scheduler = @import("../Scheduler.zig");
const perform = @import("../ops/perform.zig");
const native = @import("native.zig");
const wait = @import("wait.zig");
const win32 = @import("../sys/win32.zig");
const assert = aegis.assert.invariant;
const windows = std.os.windows;

const is_windows = builtin.target.os.tag == .windows;

pub const Error = error{ Unsupported, Timeout, SystemResources } || Io.Cancelable;

/// Prepare one SQE; the loop replaces its user_data with its own token.
/// Multishot and notification requests use a dedicated owner API instead.
pub fn submit(io: Io, comptime prepare: anytype, context: anytype, timeout: Io.Timeout) Error!i32 {
    if (builtin.target.os.tag != .linux) return error.Unsupported;
    const core = native.runtimeOf(io) orelse return error.Unsupported;
    const entered = native.enter();
    defer native.leave(entered);
    if (!native.taskRuntime(core) or core.backendKind() != .io_uring) return error.Unsupported;
    const Prepared = struct {
        raw: backend.op.UringRequest = .{ .prepare = copy },
        sqe: std.os.linux.io_uring_sqe = std.mem.zeroInit(std.os.linux.io_uring_sqe, .{}),
        fn copy(raw: *backend.op.UringRequest, sqe: *std.os.linux.io_uring_sqe) void {
            const prepared: *@This() = @fieldParentPtr("raw", raw);
            sqe.* = prepared.sqe;
        }
    };
    var prepared: Prepared = .{};
    prepare(context, &prepared.sqe);
    if (!singleCompletion(prepared.sqe)) return error.Unsupported;
    var op: Loop.Op = .{ .backend = .{ .kind = .{ .raw = .{ .uring = &prepared.raw } } } };
    try perform.run(&op, .{ .deadline = perform.deadline(Scheduler.processor().?, timeout) });
    return (try op.backend.result.raw).uring;
}

/// These requests cannot fit a task-owned, one-completion lifetime.
fn singleCompletion(sqe: std.os.linux.io_uring_sqe) bool {
    const linux = std.os.linux;
    if (sqe.flags & (linux.IOSQE_FIXED_FILE | linux.IOSQE_IO_LINK | linux.IOSQE_IO_HARDLINK | linux.IOSQE_CQE_SKIP_SUCCESS | linux.IOSQE_BUFFER_SELECT) != 0) return false;
    return switch (sqe.opcode) {
        .SEND_ZC, .SENDMSG_ZC, .READ_MULTISHOT, .RECV_ZC, .URING_CMD, .FILES_UPDATE, .FIXED_FD_INSTALL, .LINK_TIMEOUT => false,
        .ACCEPT => sqe.ioprio & linux.IORING_ACCEPT_MULTISHOT == 0,
        .RECV, .RECVMSG => sqe.ioprio & linux.IORING_RECV_MULTISHOT == 0,
        .POLL_ADD => sqe.len & linux.IORING_POLL_ADD_MULTI == 0,
        .TIMEOUT => sqe.rw_flags & (1 << 6) == 0,
        else => @backingInt(sqe.opcode) < @backingInt(linux.IORING_OP.RECV_ZC),
    };
}

pub const Completion = Overlapped.Completion;
pub const Overlapped = @import("Overlapped.zig");
const aegis = @import("aegis");

/// Issue an NT overlapped call on `handle`, `start(context, iosb,
/// completion)`, and wait for it to end or `timeout` to pass. Any `Io`:
/// on a runtime's task reactor binds the handle to its port and retains
/// the status block through cancelation and completion; elsewhere the call
/// is an `Overlapped`'s, waited on the calling thread. A call that the
/// timeout or a cancel ends but that completed first is handed back as
/// completed, so a read's bytes are never lost to its cancel. `handle` is one
/// opened for overlapped calls: one opened for synchronous calls is bound to
/// no port, and on a runtime's task the call is not made and the status is
/// `INVALID_HANDLE`. Under a hooked
/// `Io` (`reactor.testing`), whose handles are not the system's,
/// `Unsupported`: the call is not made.
pub fn overlapped(io: Io, comptime start: anytype, handle: windows.HANDLE, context: anytype, timeout: Io.Timeout) Error!windows.IO_STATUS_BLOCK {
    if (!is_windows) return error.Unsupported;
    // A hooked `Io`'s handles are not the system's.
    if (seam.hookOf(io) != null) return error.Unsupported;
    if (native.runtimeOf(io)) |core| {
        const entered = native.enter();
        defer native.leave(entered);
        if (native.taskRuntime(core) and core.backendKind() == .iocp) {
            const Call = struct {
                raw: backend.op.WindowsRequest,
                context: @TypeOf(context),
                fn begin(raw: *backend.op.WindowsRequest, iosb: *windows.IO_STATUS_BLOCK, completion: *anyopaque) windows.NTSTATUS {
                    const call: *@This() = @fieldParentPtr("raw", raw);
                    return start(call.context, iosb, Completion{ .event = null, .context = completion });
                }
            };
            // The call stays in this frame until it ends.
            var call: Call = .{ .raw = .{ .handle = handle, .start = Call.begin }, .context = context };
            var op: Loop.Op = .{ .backend = .{ .kind = .{ .raw = .{ .windows = &call.raw } } } };
            try perform.run(&op, .{ .deadline = perform.deadline(Scheduler.processor().?, timeout) });
            return (try op.backend.result.raw).windows;
        }
    }
    // A canceled task gets Canceled whether or not the call would end at once, as std's
    // operations do (Threaded's `Syscall.start`): a loop on calls that do is still canceled.
    try io.checkCancel();
    var request = try Overlapped.init();
    defer request.deinit();
    if (request.start(start, handle, context)) |ended| return ended;
    wait.wait(io, .{ .overlapped = &request }, timeout) catch |err| {
        request.cancel();
        // Its end is at once; the frame holds what the kernel writes until it.
        assert(win32.WaitForSingleObject(request.event, win32.infinite) == win32.wait_object_0, "win32.WaitForSingleObject(request.event, win32.infinite) == win32.wait_object_0");
        const ended = request.take();
        if (ended.u.Status != .CANCELLED) {
            // It completed as it was canceled: the cancel is still asked.
            if (err == error.Canceled) io.recancel();
            return ended;
        }
        return switch (err) {
            error.Timeout => error.Timeout,
            error.Canceled => error.Canceled,
            error.Unsupported => unreachable, // unreachable: an `Overlapped` is an event, which every wait of the system's takes
            error.Unexpected => error.SystemResources,
        };
    };
    return request.take();
}
