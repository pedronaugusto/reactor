//! IOCP completions as std's results: each status mapped as `Threaded`
//! maps it for the same call where std maps it, and to the error the same
//! condition gets on POSIX where std leaves it unexpected, so a program
//! sees one set of errors on every backend.
const std = @import("std");
const Io = std.Io;
const net = Io.net;
const windows = std.os.windows;
const Status = windows.NTSTATUS;
const Threaded = Io.Threaded;

const op = @import("../op.zig");
const pending = @import("../pending.zig");
const scratch = @import("scratch.zig");
const dial = @import("../../sys/dial.zig");
const message_windows = @import("../../sys/message_windows.zig");

/// Whether `status` says the kernel ended the call because it was
/// cancelled or its handle closed, rather than finishing it.
pub fn ended(status: Status) bool {
    return switch (status) {
        .CANCELLED, .CONNECTION_ABORTED, .LOCAL_DISCONNECT, .HANDLES_CLOSED => true,
        else => false,
    };
}

/// Whether a status the call returned at once means an entry still
/// follows. With the port skipped on success, an entry follows a pending
/// call and a warning (`BUFFER_OVERFLOW`, for one); success and failure
/// returned at once are final.
pub fn entryFollows(status: Status) bool {
    const word = @backingInt(status);
    return status == .PENDING or (word >> 30) == 0b10;
}

fn unexpected(status: Status) error{Unexpected} {
    return windows.unexpectedStatus(status);
}

/// The result of a completed operation whose final status and transfer
/// count are `status` and `information`.
pub fn of(o: *op.Op, status: Status, information: usize) op.Result {
    const canceled = ended(status);
    const ours = canceled and o.state.canceled;
    return switch (o.kind) {
        .raw => .{ .raw = if (ours) error.Canceled else .{ .windows = .{ .u = .{ .Status = status }, .Information = information } } },
        .io => |operation| .{ .io = if (ours) error.Canceled else io(o, operation, status, information) },
        // A connection taken is the backend's to report: only failures come here.
        .accept => .{ .accept = if (ours) error.Canceled else if (canceled) error.SocketNotListening else accept(status) },
        .connect => .{ .connect = if (ours) error.Canceled else if (status == .SUCCESS) {} else connect(status) },
        .read_at => .{ .read_at = if (ours) error.Canceled else readAt(status, information) },
        .write_at => .{ .write_at = if (ours) error.Canceled else writeAt(status, information) },
        .sync => .{ .sync = sync(status) },
        .close => .{ .close = {} },
        .abort => .{ .abort = 0 },
        .timer => .{ .timer = if (status == .SUCCESS) {} else error.Canceled },
        .wait => .{
            .wait = if (ours) error.Canceled else switch (status) {
                // Ready, or its handle closed: a wait ends either way.
                .SUCCESS, .CANCELLED, .CONNECTION_ABORTED, .LOCAL_DISCONNECT, .HANDLES_CLOSED => {},
                // Not a socket: readiness has no meaning there.
                .INVALID_DEVICE_REQUEST, .INVALID_HANDLE, .NOT_SUPPORTED, .INVALID_PARAMETER => error.Unsupported,
                else => unexpected(status),
            },
        },
    };
}

fn io(o: *op.Op, operation: Io.Operation, status: Status, information: usize) Io.Operation.Result {
    // Ended though nobody here asked: its handle was closed.
    const closed = ended(status);
    return switch (operation) {
        .file_read_streaming => .{ .file_read_streaming = if (closed) error.SocketUnconnected else fileRead(status, information) },
        .file_write_streaming => .{ .file_write_streaming = if (closed) error.BrokenPipe else fileWrite(status, information) },
        .net_read => .{ .net_read = if (closed) error.SocketUnconnected else if (status == .SUCCESS) .{ .data_len = information } else netRead(status) },
        .net_write => .{ .net_write = if (closed) error.SocketUnconnected else if (status == .SUCCESS) information else netWrite(status) },
        .net_receive => |r| .{ .net_receive = if (closed) .{ error.SocketUnconnected, 0 } else received(o, r, status, information) },
        // A send that reached the kernel is the backend's, one message at a
        // time: only a refusal comes here.
        .net_send => |s| .{ .net_send = .{ if (closed) error.SocketUnconnected else sendOf(&s.messages[0], status), 0 } },
        .device_io_control => .{ .device_io_control = .{ .u = .{ .Status = status }, .Information = information } },
    };
}

/// A batch operation's outcome.
pub fn ofPending(operation: Io.Operation, status: Status, information: usize, in: ?*const scratch.DatagramIn) pending.Outcome {
    if (ended(status)) return .canceled;
    return .{ .result = switch (operation) {
        .file_read_streaming => .{ .file_read_streaming = fileRead(status, information) },
        .file_write_streaming => .{ .file_write_streaming = fileWrite(status, information) },
        .net_read => .{ .net_read = if (status == .SUCCESS) .{ .data_len = information } else netRead(status) },
        .net_write => .{ .net_write = if (status == .SUCCESS) information else netWrite(status) },
        .net_receive => |r| .{ .net_receive = datagram(&r.message_buffer[0], r.data_buffer, status, information, in.?) },
        .net_send => |s| .{ .net_send = if (status == .SUCCESS) one(s, information) else .{ sendOf(&s.messages[0], status), 0 } },
        .device_io_control => .{ .device_io_control = .{ .u = .{ .Status = status }, .Information = information } },
    } };
}

fn one(s: Io.Operation.NetSend, information: usize) struct { ?net.Socket.SendError, usize } {
    s.messages[0].data_len = information;
    return .{ null, 1 };
}

fn received(o: *op.Op, r: Io.Operation.NetReceive, status: Status, information: usize) struct { ?net.Socket.ReceiveError, usize } {
    return datagram(&r.message_buffer[0], r.data_buffer, status, information, &o.state.storage.scratch.iocp.request.datagram_in);
}

fn datagram(message: *net.IncomingMessage, buffer: []u8, status: Status, information: usize, in: *const scratch.DatagramIn) struct { ?net.Socket.ReceiveError, usize } {
    const flags = if (in.carried) in.message.flags else 0;
    // Cut control data and cut bytes are one status: the flags tell them
    // apart, and with the bytes whole the datagram was received.
    const control_cut = flags & message_windows.flag_control_truncated != 0;
    const whole = status == .BUFFER_OVERFLOW and control_cut and flags & message_windows.flag_truncated == 0;
    const end: Status = if (whole) .SUCCESS else status;
    switch (end) {
        .SUCCESS, .RECEIVE_EXPEDITED => {
            message.* = .{
                .from = Threaded.addressFromPosix(&in.address),
                .data = buffer[0..@min(information, buffer.len)],
                .control = if (in.carried) message.control[0..@min(in.message.control.len, message.control.len)] else &.{},
                .flags = .{
                    .eor = false,
                    .trunc = false,
                    .ctrunc = control_cut,
                    .oob = status == .RECEIVE_EXPEDITED,
                    .errqueue = false,
                },
            };
            return .{ null, 1 };
        },
        // A message longer than the buffer is `MessageOversize`, as std
        // reports it on Windows.
        else => return .{ receive(status), 0 },
    }
}

fn fileRead(status: Status, information: usize) Io.Operation.FileReadStreaming.Error!usize {
    return switch (status) {
        .SUCCESS => information,
        // A pipe whose other end is gone, by its close (`PIPE_BROKEN`) or by
        // the server's disconnect (`PIPE_DISCONNECTED`), has nothing more to read.
        .END_OF_FILE, .PIPE_BROKEN, .PIPE_CLOSING, .PIPE_DISCONNECTED => error.EndOfStream,
        .INVALID_HANDLE => error.NotOpenForReading,
        .INVALID_DEVICE_REQUEST => error.IsDir,
        .FILE_LOCK_CONFLICT => error.LockViolation,
        .ACCESS_DENIED => error.AccessDenied,
        .INSUFFICIENT_RESOURCES, .NO_MEMORY => error.SystemResources,
        else => unexpected(status),
    };
}

fn fileWrite(status: Status, information: usize) Io.Operation.FileWriteStreaming.Error!usize {
    return switch (status) {
        .SUCCESS => information,
        .INVALID_USER_BUFFER, .NO_MEMORY, .QUOTA_EXCEEDED, .WORKING_SET_QUOTA, .INSUFFICIENT_RESOURCES => error.SystemResources,
        .PIPE_BROKEN, .PIPE_CLOSING, .PIPE_DISCONNECTED => error.BrokenPipe,
        .INVALID_HANDLE => error.NotOpenForWriting,
        .FILE_LOCK_CONFLICT => error.LockViolation,
        .ACCESS_DENIED => error.AccessDenied,
        .DISK_FULL => error.NoSpaceLeft,
        else => unexpected(status),
    };
}

fn readAt(status: Status, information: usize) (Io.File.ReadPositionalError || Io.Cancelable)!usize {
    return switch (status) {
        .SUCCESS => information,
        .END_OF_FILE => 0,
        .INVALID_HANDLE => error.NotOpenForReading,
        .INVALID_DEVICE_REQUEST => error.IsDir,
        .FILE_LOCK_CONFLICT => error.LockViolation,
        .ACCESS_DENIED => error.AccessDenied,
        .INSUFFICIENT_RESOURCES, .NO_MEMORY => error.SystemResources,
        .INVALID_PARAMETER => error.Unseekable,
        else => unexpected(status),
    };
}

fn writeAt(status: Status, information: usize) (Io.File.WritePositionalError || Io.Cancelable)!usize {
    return switch (status) {
        .SUCCESS => information,
        .INVALID_USER_BUFFER, .NO_MEMORY, .QUOTA_EXCEEDED, .WORKING_SET_QUOTA, .INSUFFICIENT_RESOURCES => error.SystemResources,
        .PIPE_BROKEN, .PIPE_CLOSING => error.BrokenPipe,
        .INVALID_HANDLE => error.NotOpenForWriting,
        .FILE_LOCK_CONFLICT => error.LockViolation,
        .ACCESS_DENIED => error.AccessDenied,
        .DISK_FULL => error.NoSpaceLeft,
        .INVALID_PARAMETER => error.Unseekable,
        else => unexpected(status),
    };
}

fn sync(status: Status) Io.File.SyncError!void {
    return switch (status) {
        .SUCCESS => {},
        .DISK_FULL => error.NoSpaceLeft,
        .ACCESS_DENIED => error.AccessDenied,
        .INSUFFICIENT_RESOURCES, .NO_MEMORY => error.InputOutput,
        else => unexpected(status),
    };
}

pub fn netRead(status: Status) Io.Operation.NetRead.Error {
    return switch (status) {
        .INSUFFICIENT_RESOURCES, .NO_MEMORY => error.SystemResources,
        .CONNECTION_RESET, .REMOTE_DISCONNECT => error.ConnectionResetByPeer,
        .IO_TIMEOUT => error.ConnectionTimedOut,
        .INVALID_CONNECTION, .CONNECTION_INVALID, .CONNECTION_DISCONNECTED, .GRACEFUL_DISCONNECT => error.SocketUnconnected,
        .NETWORK_UNREACHABLE, .HOST_UNREACHABLE => error.NetworkDown,
        else => unexpected(status),
    };
}

pub fn netWrite(status: Status) Io.Operation.NetWrite.Error {
    return switch (status) {
        .INSUFFICIENT_RESOURCES, .NO_MEMORY => error.SystemResources,
        .CONNECTION_RESET, .REMOTE_DISCONNECT => error.ConnectionResetByPeer,
        .IO_TIMEOUT => error.ConnectionTimedOut,
        .INVALID_CONNECTION, .CONNECTION_INVALID, .CONNECTION_DISCONNECTED, .GRACEFUL_DISCONNECT, .PIPE_DISCONNECTED => error.SocketUnconnected,
        .NETWORK_UNREACHABLE => error.NetworkUnreachable,
        .HOST_UNREACHABLE => error.HostUnreachable,
        .CONNECTION_REFUSED => error.ConnectionRefused,
        else => unexpected(status),
    };
}

pub fn receive(status: Status) net.Socket.ReceiveError {
    return switch (status) {
        .INSUFFICIENT_RESOURCES, .NO_MEMORY => error.SystemResources,
        .BUFFER_OVERFLOW, .INVALID_BUFFER_SIZE => error.MessageOversize,
        .PORT_UNREACHABLE => error.PortUnreachable,
        .CONNECTION_RESET, .REMOTE_DISCONNECT => error.ConnectionResetByPeer,
        .IO_TIMEOUT => error.ConnectionTimedOut,
        .INVALID_CONNECTION, .CONNECTION_INVALID, .CONNECTION_DISCONNECTED => error.SocketUnconnected,
        .NETWORK_UNREACHABLE, .HOST_UNREACHABLE => error.NetworkDown,
        else => unexpected(status),
    };
}

/// Why `message` was not sent. With control data a refusal of the call as it
/// was made is the system's no to the two together: a segment too long, too
/// many, a message it does not know, or a socket that carries none.
pub fn sendOf(message: *const net.OutgoingMessage, status: Status) net.Socket.SendError {
    if (message.control.len > 0) switch (status) {
        .INVALID_PARAMETER, .NOT_SUPPORTED, .INVALID_DEVICE_REQUEST, .INVALID_HANDLE => return error.MessageOversize,
        else => {},
    };
    return send(status);
}

fn send(status: Status) net.Socket.SendError {
    return switch (status) {
        .INSUFFICIENT_RESOURCES, .NO_MEMORY => error.SystemResources,
        .BUFFER_OVERFLOW, .INVALID_BUFFER_SIZE => error.MessageOversize,
        // An address nothing can go to from here has no name of its own in
        // std's sends.
        .NETWORK_UNREACHABLE, .INVALID_ADDRESS, .INVALID_ADDRESS_COMPONENT => error.NetworkUnreachable,
        .HOST_UNREACHABLE, .PROTOCOL_UNREACHABLE => error.HostUnreachable,
        .PROTOCOL_NOT_SUPPORTED => error.AddressFamilyUnsupported,
        .CONNECTION_REFUSED, .PORT_UNREACHABLE => error.ConnectionRefused,
        .CONNECTION_RESET, .REMOTE_DISCONNECT => error.ConnectionResetByPeer,
        .IO_TIMEOUT => error.ConnectionTimedOut,
        .INVALID_CONNECTION, .CONNECTION_INVALID, .CONNECTION_DISCONNECTED => error.SocketUnconnected,
        .ACCESS_DENIED, .NETWORK_ACCESS_DENIED => error.AccessDenied,
        else => unexpected(status),
    };
}

pub fn connect(status: Status) op.ConnectError {
    return switch (status) {
        // A Unix socket's path, which no address of the network has.
        .OBJECT_NAME_NOT_FOUND, .OBJECT_PATH_NOT_FOUND => error.FileNotFound,
        else => dial.refused(status),
    };
}

pub fn accept(status: Status) net.Server.AcceptError {
    return switch (status) {
        .INSUFFICIENT_RESOURCES, .NO_MEMORY => error.SystemResources,
        .CONNECTION_RESET, .CONNECTION_ABORTED, .REMOTE_DISCONNECT, .CONNECTION_DISCONNECTED => error.ConnectionAborted,
        .INVALID_PARAMETER, .INVALID_CONNECTION, .CONNECTION_INVALID => error.SocketNotListening,
        .TOO_MANY_OPENED_FILES => error.ProcessFdQuotaExceeded,
        else => unexpected(status),
    };
}

/// Why a connection the listener reported could not be taken. It was
/// listening when it reported it, so what the driver finds invalid is the
/// connection, ended by its client meanwhile: the next accept is another's.
pub fn take(status: Status) net.Server.AcceptError {
    return switch (status) {
        .INVALID_PARAMETER, .INVALID_CONNECTION, .CONNECTION_INVALID => error.ConnectionAborted,
        else => accept(status),
    };
}
