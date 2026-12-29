//! Windows named pipes, a local daemon's door as a Unix socket is
//! elsewhere (Docker's `\\.\pipe\docker_engine`): a client's connect and a
//! server's listener, on any `Io`. Every handle is opened for overlapped
//! calls, an `Io.File` with `nonblocking` set: a runtime finishes its reads
//! and writes on its port, and std waits on them itself. Go's winio
//! (`DialPipe`, `ListenPipe`) is the model. Off Windows each call says
//! `NamedPipeUnsupported`, and so does each under a hooked `Io`
//! (`reactor.testing`): a simulation has no named pipes.
const builtin = @import("builtin");
const std = @import("std");
const aegis = @import("aegis");
const clock = @import("../../clock.zig");
const Io = std.Io;
const windows = std.os.windows;

const native = @import("../native.zig");
const system = @import("system.zig");
const pipe_windows = system.pipe;

/// Whether this system has named pipes.
pub const supported = builtin.target.os.tag == .windows;

/// The longest pipe path taken, in UTF-16 code units: the system's limit
/// on a pipe's name is 256 after its `\\.\pipe\`.
pub const max_path = 268;

const OwnedFile = @import("owned.zig").File;

/// How long a connect waits before it tries a busy pipe again: every
/// instance was taken, and a free one is made when the server accepts.
const busy_retry: Io.Duration = aegis.units.Duration(.millisecond, u32).fromRaw(10).toIoDuration();

pub const ConnectOptions = struct {
    /// How long a busy pipe is waited for; `.none` waits until an instance
    /// is free or the task is canceled.
    timeout: Io.Timeout = .none,
};

pub const ConnectError = Io.Cancelable || error{
    /// Not Windows.
    NamedPipeUnsupported,
    /// Not `\\<host>\pipe\<name>`, or longer than `max_path`.
    InvalidPipeName,
    /// No server has made the pipe.
    FileNotFound,
    /// The pipe's security descriptor refuses this process.
    AccessDenied,
    /// Every instance stayed busy until the timeout.
    Timeout,
    Unexpected,
};

/// A client's end of the pipe at `path`, `\\.\pipe\<name>`: an `Io.File`
/// opened for overlapped reads and writes, owned by the caller, who closes
/// it with `deinit(io)`. A busy pipe is tried again until `options.timeout`.
/// It connects at the anonymous impersonation level: the server cannot act
/// as its client.
pub fn connectPipe(io: Io, path: []const u8, options: ConnectOptions) ConnectError!OwnedFile {
    const sys = system.of(io) orelse return error.NamedPipeUnsupported;
    return if (supported) connectWindows(sys, io, path, options) else error.NamedPipeUnsupported;
}

fn connectWindows(sys: system.System, io: Io, path: []const u8, options: ConnectOptions) ConnectError!OwnedFile {
    var buffer: [max_path:0]u16 = undefined;
    const name = try pipeName(path, &buffer);
    const deadline = aegis.units.clampTimeout(options.timeout).toTimestamp(io);
    const flags = pipe_windows.file_flag_overlapped | pipe_windows.security_sqos_present | pipe_windows.security_anonymous;
    while (true) {
        try io.checkCancel();
        const handle = sys.call(.pipe_create_file, .{ name, pipe_windows.generic_read | pipe_windows.generic_write, 0, null, pipe_windows.open_existing, flags, null });
        if (handle != windows.INVALID_HANDLE_VALUE) return .init(.{ .handle = handle, .flags = .{ .nonblocking = true } });
        switch (sys.call(.last_error, .{})) {
            .PIPE_BUSY => {
                var wait = busy_retry;
                if (deadline) |d| {
                    const left = clock.spanOf(Io.Clock.Timestamp.now(io, d.clock).durationTo(d).raw);
                    if (left.eql(.fromRaw(0))) return error.Timeout;
                    if (left.compare(clock.spanOf(busy_retry)) == .lt) wait = left.toIoDuration();
                }
                try io.sleep(wait, .awake);
            },
            .FILE_NOT_FOUND => return error.FileNotFound,
            .ACCESS_DENIED => return error.AccessDenied,
            .INVALID_NAME, .BAD_PATHNAME => return error.InvalidPipeName,
            else => return error.Unexpected,
        }
    }
}

/// Who may open a pipe a server makes. There is no default: a pipe is a
/// door into the server, and the caller says who it is for.
pub const Security = union(enum) {
    /// A security descriptor in SDDL, as Docker's daemon gives its pipe
    /// (`D:P(A;;GA;;;BA)(A;;GA;;;SY)`: administrators and the system), of
    /// any length the system reads.
    sddl: []const u8,
    /// The creating token's default DACL, the system's choice when none
    /// is named: said out loud here.
    token_default,
};

pub const ListenOptions = struct {
    security: Security,
    /// Each instance's buffers, in and out: what a write may hand over
    /// before the other end reads.
    buffer_size: u32 = 64 * 1024,
};

pub const ListenError = error{
    NamedPipeUnsupported,
    InvalidPipeName,
    /// SDDL the system does not read.
    InvalidSecurityDescriptor,
    /// Another server has made the pipe.
    AddressInUse,
    AccessDenied,
    SystemResources,
    Unexpected,
};

pub const AcceptError = Io.Cancelable || error{
    /// A hooked `Io` (`reactor.testing`), which has no named pipes.
    NamedPipeUnsupported,
    SystemResources,
    Unexpected,
};

/// A server's pipe: one instance waiting for a client at a time, a fresh
/// one made as each client is accepted, so a client that comes between
/// accepts finds one. Not moved while an accept is under way.
pub const PipeListener = struct {
    name: [max_path:0]u16,
    name_len: usize,
    /// The security descriptor `LocalAlloc` made from the SDDL, freed at
    /// `deinit`; null for the token's default.
    descriptor: ?*anyopaque,
    buffer_size: u32,
    /// The instance the next client connects to; null when making it
    /// failed after the last accept, and the next accept makes it.
    next: ?OwnedFile,
    /// The system the listener was made on, which makes its instances.
    sys: system.System,

    /// The next client: its instance, connected, an `Io.File` owned by the
    /// caller. A client that has gone before the accept is passed over. A
    /// canceled accept leaves the instance waiting for the next.
    /// Under a hooked `Io` `NamedPipeUnsupported`.
    pub fn accept(l: *PipeListener, io: Io) AcceptError!OwnedFile {
        if (system.of(io) == null) return error.NamedPipeUnsupported;
        if (supported) return l.acceptWindows(io) else unreachable; // unreachable: a listener is made on Windows alone
    }

    fn acceptWindows(l: *PipeListener, io: Io) AcceptError!OwnedFile {
        if (l.next == null) l.next = l.instance(false) catch |err| return switch (err) {
            error.SystemResources => error.SystemResources,
            else => error.Unexpected,
        };
        const owned = &l.next.?;
        while (true) switch (try control(io, owned.borrow().*, pipe_windows.fsctl_pipe_listen)) {
            // A client came during the wait, or before it.
            .SUCCESS, .PIPE_CONNECTED => break,
            // A client came before it and has gone: with that one disconnected
            // the instance waits for the next, and the pipe is never without an
            // instance, in whose absence another server could make one.
            .PIPE_CLOSING => switch (try control(io, owned.borrow().*, pipe_windows.fsctl_pipe_disconnect)) {
                .SUCCESS => {},
                else => return l.unusable(io),
            },
            .INSUFFICIENT_RESOURCES, .NO_MEMORY => return error.SystemResources,
            else => return l.unusable(io),
        };
        // The connected instance is the caller's from here.
        const waiting = owned.move();
        // The next client's instance; one not made now is made by the
        // next accept, and this client is served regardless.
        l.next = l.instance(false) catch null;
        return waiting;
    }

    /// The waiting instance takes no client: the next accept starts on a new
    /// one, made before this one is closed so that the pipe is never without
    /// an instance. With none to be had, the next accept tries this one again.
    fn unusable(l: *PipeListener, io: Io) error{Unexpected} {
        const fresh = l.instance(false) catch return error.Unexpected;
        l.next.?.deinit(io);
        l.next = fresh;
        return error.Unexpected;
    }

    pub fn deinit(l: *PipeListener, io: Io) void {
        if (l.next) |*file| file.deinit(io);
        if (supported) if (l.descriptor) |d| {
            _ = l.sys.call(.pipe_local_free, .{d});
        };
        l.* = undefined;
    }

    fn instance(l: *PipeListener, first: bool) ListenError!OwnedFile {
        var attributes: windows.SECURITY_ATTRIBUTES = .{
            .nLength = @sizeOf(windows.SECURITY_ATTRIBUTES),
            .lpSecurityDescriptor = l.descriptor,
            .bInheritHandle = .FALSE,
        };
        const open_mode = pipe_windows.pipe_access_duplex | pipe_windows.file_flag_overlapped |
            (if (first) pipe_windows.file_flag_first_pipe_instance else 0);
        const pipe_mode = pipe_windows.pipe_type_byte | pipe_windows.pipe_readmode_byte | pipe_windows.pipe_wait | pipe_windows.pipe_reject_remote_clients;
        const handle = l.sys.call(.pipe_create_named, .{ l.name[0..l.name_len :0], open_mode, pipe_mode, pipe_windows.pipe_unlimited_instances, l.buffer_size, l.buffer_size, 0, if (l.descriptor != null) &attributes else null });
        if (handle != windows.INVALID_HANDLE_VALUE) return .init(.{ .handle = handle, .flags = .{ .nonblocking = true } });
        return switch (l.sys.call(.last_error, .{})) {
            .ACCESS_DENIED => if (first) error.AddressInUse else error.AccessDenied,
            .INVALID_NAME, .BAD_PATHNAME => error.InvalidPipeName,
            .NOT_ENOUGH_MEMORY => error.SystemResources,
            else => error.Unexpected,
        };
    }
};

/// A server's pipe at `path`, `\\.\pipe\<name>`, its first instance made
/// at once, so a second server for the same name is `AddressInUse`.
/// Clients of other machines are refused. Under a hooked `Io`
/// `NamedPipeUnsupported`.
pub fn listenPipe(io: Io, path: []const u8, options: ListenOptions) ListenError!PipeListener {
    const sys = system.of(io) orelse return error.NamedPipeUnsupported;
    return if (supported) listenWindows(sys, path, options) else error.NamedPipeUnsupported;
}

fn listenWindows(sys: system.System, path: []const u8, options: ListenOptions) ListenError!PipeListener {
    var l: PipeListener = .{ .name = undefined, .name_len = 0, .descriptor = null, .buffer_size = options.buffer_size, .next = null, .sys = sys };
    const name = pipeName(path, &l.name) catch return error.InvalidPipeName;
    l.name_len = name.len;
    switch (options.security) {
        .token_default => {},
        .sddl => |text| {
            // As long as its list of accounts, which nothing here bounds: held
            // to its own size, off the task's stack, for the one call.
            const wide = std.unicode.utf8ToUtf16LeAllocZ(std.heap.page_allocator, text) catch |err| return switch (err) {
                error.InvalidUtf8 => error.InvalidSecurityDescriptor,
                error.OutOfMemory => error.SystemResources,
            };
            defer std.heap.page_allocator.free(wide);
            if (sys.call(.pipe_security_descriptor, .{ wide, pipe_windows.sddl_revision_1, &l.descriptor, null }) == .FALSE)
                return error.InvalidSecurityDescriptor;
        },
    }
    errdefer if (l.descriptor) |d| {
        _ = sys.call(.pipe_local_free, .{d});
    };
    l.next = try l.instance(true);
    return l;
}

/// Ends a server instance's client, from any task: its reads and writes
/// under way and after end with the pipe's disconnection, as `abort` ends
/// a socket's. The instance stays open: its owner closes it. A refusal
/// means it is ended already. It is no cancelation point, as `abort` is
/// none. Under a hooked `Io` it does nothing: there is no named pipe to end.
pub fn disconnect(io: Io, server_end: Io.File) void {
    if (system.of(io) == null) return;
    if (supported) disconnectWindows(io, server_end);
}

fn disconnectWindows(io: Io, server_end: Io.File) void {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection); // what it was is this call's own `.blocked`
    // An instance that cannot be disconnected has no client, which is what this asks.
    _ = control(io, server_end, pipe_windows.fsctl_pipe_disconnect) catch aegis.assert.never("cancellation is protected");
}

/// One device control on a pipe's end: the status it ended with.
fn control(io: Io, file: Io.File, code: windows.CTL_CODE) Io.Cancelable!windows.NTSTATUS {
    const result = try io.operate(.{ .device_io_control = .{ .file = file, .code = code } });
    return result.device_io_control.u.Status;
}

/// What `readPipe` found.
pub const Readiness = union(enum) {
    /// Bytes came, this many into the buffer; 0 is the pipe's end.
    ready: usize,
    /// Nothing came within the time; nothing was taken.
    timed_out,
    /// This `Io` cannot bound a read on a pipe: read it unbounded.
    unbounded,
};

pub const ReadPipeError = Io.Cancelable || Io.Operation.FileReadStreaming.Error;

/// A read of `pipe` into `buffer` that waits until `timeout` for bytes,
/// and ends nothing when none come: on a runtime the read carries its own
/// deadline into the port, and what it took before that is the caller's.
/// Any other `Io` waits on an overlapped call only until it ends, so it
/// says `unbounded`.
pub fn readPipe(io: Io, pipe: Io.File, buffer: []u8, timeout: Io.Timeout) ReadPipeError!Readiness {
    if (!supported) return .unbounded;
    return readWindows(io, pipe, buffer, timeout);
}

fn readWindows(io: Io, pipe: Io.File, buffer: []u8, timeout: Io.Timeout) ReadPipeError!Readiness {
    if (native.runtimeOf(io) == null) return .unbounded;
    const data: [1][]u8 = .{buffer};
    const result = io.operateTimeout(.{ .file_read_streaming = .{ .file = pipe, .data = &data } }, timeout) catch |err| return switch (err) {
        error.Canceled => error.Canceled,
        error.Timeout => .timed_out,
        error.ConcurrencyUnavailable => .unbounded,
    };
    const n = result.file_read_streaming catch |err| switch (err) {
        error.EndOfStream => return .{ .ready = 0 },
        else => |e| return e,
    };
    return .{ .ready = n };
}

/// `path` as the system's wide string, in `out`: `\\<host>\pipe\<name>`.
fn pipeName(path: []const u8, out: *[max_path:0]u16) error{InvalidPipeName}![:0]const u16 {
    // A UTF-16 name is never longer than its UTF-8 bytes.
    if (path.len > max_path) return error.InvalidPipeName;
    if (!std.mem.startsWith(u8, path, "\\\\")) return error.InvalidPipeName;
    const host_end = std.mem.findScalarPos(u8, path, 2, '\\') orelse return error.InvalidPipeName;
    if (host_end == 2 or !std.ascii.startsWithIgnoreCase(path[host_end..], "\\pipe\\")) return error.InvalidPipeName;
    if (path.len == host_end + "\\pipe\\".len) return error.InvalidPipeName;
    const n = std.unicode.utf8ToUtf16Le(out, path) catch return error.InvalidPipeName;
    if (n >= out.len) return error.InvalidPipeName;
    out[n] = 0;
    return out[0..n :0];
}

test "a pipe's path names a host and the pipe namespace" {
    var buffer: [max_path:0]u16 = undefined;
    for ([_][]const u8{ "\\\\.\\pipe\\docker_engine", "\\\\server\\PIPE\\x" }) |good| _ = try pipeName(good, &buffer);
    for ([_][]const u8{ "pipe\\x", "\\\\.\\pipe\\", "\\\\\\pipe\\x", "\\\\.\\pip\\x", "//./pipe/x" }) |bad| {
        try std.testing.expectError(error.InvalidPipeName, pipeName(bad, &buffer));
    }
}
