//! A Windows job object's messages: a process joined or left the job, the
//! job emptied, a limit was hit. The job reports them on a completion port
//! associated with it, so attach before the first process joins: the
//! job emptying is reported on the transition only. Elsewhere `attach`
//! returns `Unsupported`.
//!
//! A runtime receives messages on its own completion port and wakes the
//! waiting task. Other backends use the wait lane; any other `Io` waits
//! on the calling thread, checking cancellation between short waits.
const Job = @This();

const builtin = @import("builtin");
const std = @import("std");
const aegis = @import("aegis");
const seam = @import("seam");
const Io = std.Io;
const clock = @import("../clock.zig");
const windows = std.os.windows;

const supported = @import("../Scheduler.zig").supported;
const Notifications = @import("../backend/iocp/Notifications.zig");
const lane_call = @import("../ops/lane_call.zig");
const poll = @import("../sys/poll.zig");
const win32 = @import("../sys/win32.zig");
const native = @import("native.zig");
const wait = @import("wait.zig");

const is_windows = builtin.target.os.tag == .windows;

/// The port the job reports on; not to be touched.
port: if (is_windows) windows.HANDLE else void,
job: if (is_windows) windows.HANDLE else void,
record: ?*Notifications.Record = null,

pub const Message = union(enum) {
    /// A process joined the job: its id.
    new_process: u32,
    exit_process: u32,
    abnormal_exit_process: u32,
    /// The job has no process left.
    active_process_zero,
    active_process_limit,
    process_memory_limit: u32,
    job_memory_limit,
    end_of_job_time,
};

pub const AttachError = error{ AlreadyAttached, Unsupported, SystemResources, Unexpected };

/// Associates the job with a completion port. The attachment owns a duplicate
/// of the job handle. Detach after the last `next` has finished.
pub fn attach(io: Io, job: windows.HANDLE) AttachError!Job {
    if (!is_windows) return error.Unsupported;
    // A hooked `Io`'s processes are not the system's, nor their jobs.
    if (seam.hookOf(io) != null) return error.Unsupported;
    var duplicate: windows.HANDLE = undefined;
    const process = windows.GetCurrentProcess();
    if (win32.DuplicateHandle(process, job, process, &duplicate, 0, .FALSE, 2) == .FALSE) return error.SystemResources;
    errdefer windows.CloseHandle(duplicate);
    if (comptime is_windows and supported) {
        if (native.runtimeOf(io)) |core| {
            if (core.backendKind() == .iocp) {
                const record = core.jobs.acquire(io) orelse return error.SystemResources;
                errdefer record.release();
                // Where the home loop binds handles: a port some thread
                // serves even while the root is away from the runtime.
                const port = core.processors[0].loop.backend.iocp.bindingPort();
                try associate(duplicate, record.key(), port);
                return .{ .port = port, .job = duplicate, .record = record };
            }
        }
    }
    const port = win32.CreateIoCompletionPort(windows.INVALID_HANDLE_VALUE, null, 0, 1) orelse return error.SystemResources;
    errdefer windows.CloseHandle(port);
    // Its own port: the key is the job handle's number.
    try associate(duplicate, @intFromPtr(duplicate), port);
    return .{ .port = port, .job = duplicate };
}

fn associate(job: windows.HANDLE, key: usize, port: ?windows.HANDLE) AttachError!void {
    const association: win32.JobObjectAssociateCompletionPort = .{ .CompletionKey = key, .CompletionPort = port };
    if (win32.SetInformationJobObject(job, win32.job_object_associate_completion_port_information, &association, @sizeOf(win32.JobObjectAssociateCompletionPort)) == .FALSE) return switch (windows.GetLastError()) {
        .INVALID_PARAMETER => error.AlreadyAttached,
        else => error.Unexpected,
    };
}

/// Detaches the port and drops messages not yet read. Queued native messages
/// carry the attachment's generation and cannot reach a reused record.
pub fn detach(j: *Job, io: Io) void {
    _ = io;
    if (is_windows) {
        associate(j.job, 0, null) catch |err| std.debug.panic("reactor: detaching a job failed: {t}", .{err});
        if (j.record) |record| record.release() else windows.CloseHandle(j.port);
        windows.CloseHandle(j.job);
    }
    j.* = undefined;
}

pub const NextError = error{ Timeout, SystemResources, Unexpected } || Io.Cancelable;

/// The next message, waiting until `timeout` for one.
pub fn next(j: *Job, io: Io, timeout: Io.Timeout) NextError!Message {
    if (!is_windows) unreachable; // unreachable: `attach` makes no job here
    // A canceled task gets Canceled whether or not a message is waiting, as std's operations
    // do (Threaded's `Syscall.start`): a loop on a job's messages is still canceled.
    try io.checkCancel();
    const deadline = aegis.units.clampTimeout(timeout).toDeadline(io);
    if (j.record) |record| {
        while (true) {
            const message = try record.next(io, deadline);
            if (messageOf(message.code, message.process)) |message_value| return message_value;
        }
    }
    // On a runtime's task, whatever `Io` it calls through, the wait is the
    // `wait` lane's: the task's processor is never held by it.
    const entered = native.enter();
    defer native.leave(entered);
    const core = native.heldRuntime() orelse return take(io, j.port, deadline);
    return lane_call.call(&core.lanes, .wait, &take, .{ core.lanes.executor(.wait), j.port, deadline });
}

fn take(io: Io, port: windows.HANDLE, deadline: Io.Timeout) NextError!Message {
    while (true) {
        try io.checkCancel();
        const left = deadline.toDurationFromNow(io);
        const ms = wait.sliceFor(left) orelse poll.look;
        var bytes: windows.DWORD = 0;
        var key: usize = 0;
        var overlapped: ?*anyopaque = null;
        if (win32.GetQueuedCompletionStatus(port, &bytes, &key, &overlapped, ms.raw()) == .FALSE) {
            if (overlapped == null) {
                if (left) |d| if (clock.spent(d.raw)) return error.Timeout;
                continue;
            }
            return error.Unexpected;
        }
        const id: u32 = @truncate(@intFromPtr(overlapped)); // safe: a job's message carries a process id here, not an address
        if (messageOf(bytes, id)) |message| return message;
    }
}

fn messageOf(code: u32, id: u32) ?Message {
    const m = win32.job_msg;
    return switch (code) {
        m.new_process => .{ .new_process = id },
        m.exit_process => .{ .exit_process = id },
        m.abnormal_exit_process => .{ .abnormal_exit_process = id },
        m.active_process_zero => .active_process_zero,
        m.active_process_limit => .active_process_limit,
        m.process_memory_limit => .{ .process_memory_limit = id },
        m.job_memory_limit => .job_memory_limit,
        m.end_of_job_time => .end_of_job_time,
        else => null,
    };
}
