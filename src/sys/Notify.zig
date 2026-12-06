//! A kernel object any thread can set, which stays set until it is
//! cleared: an eventfd on Linux, a non-blocking pipe on the other POSIX
//! systems, a manual-reset event on Windows. A wait on descriptors or
//! handles can include it beside the others. `set` makes one system call
//! and takes no lock, so a signal handler may call it.
const builtin = @import("builtin");
const std = @import("std");
const posix = std.posix;
const Io = std.Io;
const windows = std.os.windows;
const win32 = @import("win32.zig");
const raw = @import("raw.zig");

const os = builtin.target.os.tag;

/// Waited on: readable (POSIX) or signaled (Windows) while set.
handle: Io.File.Handle,
/// Written to set it: the pipe's write end, else `handle` itself.
set_end: Io.File.Handle,

const Notify = @This();

pub const OpenError = error{ SystemResources, Unexpected };

pub fn open() OpenError!Notify {
    raw.check("Notify.open");
    switch (os) {
        .windows => {
            const event = win32.CreateEventW(null, .TRUE, .FALSE, null) orelse return error.SystemResources;
            return .{ .handle = event, .set_end = event };
        },
        .linux => {
            const linux = std.os.linux;
            const rc = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
            return switch (linux.errno(rc)) {
                .SUCCESS => .{ .handle = @intCast(rc), .set_end = @intCast(rc) },
                .MFILE, .NFILE, .NOMEM, .NODEV => error.SystemResources,
                else => |e| posix.unexpectedErrno(e),
            };
        },
        else => {
            const ends = Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true }) catch |err| return switch (err) {
                error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => error.SystemResources,
                error.Unexpected => error.Unexpected,
            };
            return .{ .handle = ends[0], .set_end = ends[1] };
        },
    }
}

pub fn close(n: Notify, io: Io) void {
    const file: Io.File = .{ .handle = n.handle, .flags = .{ .nonblocking = os != .windows } };
    file.close(io);
    if (n.set_end != n.handle) {
        const write_end: Io.File = .{ .handle = n.set_end, .flags = .{ .nonblocking = true } };
        write_end.close(io);
    }
}

/// From any thread, or a signal handler: it stays set until `clear`.
pub fn set(n: Notify) void {
    raw.check("Notify.set");
    switch (os) {
        .windows => _ = win32.SetEvent(n.set_end),
        .linux => {
            const one: u64 = 1;
            // A full counter is still readable: nothing is lost.
            _ = std.os.linux.write(n.set_end, std.mem.asBytes(&one), 8); // eight bytes, as an eventfd is written
        },
        else => {
            const byte: u8 = 1;
            // A full pipe is still readable: nothing is lost.
            _ = posix.system.write(n.set_end, std.mem.asBytes(&byte), 1); // one byte
        },
    }
}

/// Clears it: a wait that follows waits again.
pub fn clear(n: Notify) void {
    raw.check("Notify.clear");
    switch (os) {
        .windows => _ = win32.ResetEvent(n.handle),
        .linux => {
            var count: u64 = 0;
            _ = std.os.linux.read(n.handle, std.mem.asBytes(&count), 8); // eight bytes, as an eventfd reads
        },
        else => {
            var bytes: [64]u8 = undefined;
            while (posix.system.read(n.handle, &bytes, bytes.len) == bytes.len) {}
        },
    }
}

/// Whether it is set, without waiting or clearing it.
pub fn isSet(n: Notify) bool {
    raw.check("Notify.isSet");
    switch (os) {
        .windows => return win32.WaitForSingleObject(n.handle, 0) == win32.wait_object_0,
        else => {
            var fds = [1]posix.pollfd{.{ .fd = n.handle, .events = posix.POLL.IN, .revents = 0 }};
            return (posix.poll(&fds, 0) catch 0) > 0;
        },
    }
}
