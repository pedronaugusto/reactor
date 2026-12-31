//! The Windows calls reactor makes that std does not declare, and thin
//! wrappers over the ones it does: completion ports, a handle's binding to
//! a port, wait completion packets (a kernel object's signal delivered as
//! a port entry), waitable timers (high resolution where the system has
//! them), and cancelling a handle's I/O. The thread information block's
//! stack fields the fiber switch keeps are here too.
const builtin = @import("builtin");
const std = @import("std");
const aegis = @import("aegis");
const afd = @import("afd.zig");
const win32 = @import("win32.zig");
const windows = std.os.windows;
const Handle = windows.HANDLE;
const Status = windows.NTSTATUS;
const Boolean = windows.BOOLEAN;

/// One completion taken from a port: `FILE_IO_COMPLETION_INFORMATION`,
/// laid out as Win32's `OVERLAPPED_ENTRY`, so a host's
/// `GetQueuedCompletionStatusEx` entries are these.
pub const Entry = extern struct {
    /// The binding's or the poster's completion key.
    key: usize,
    /// The call's context: what reactor passes as the APC context.
    context: usize,
    iosb: windows.IO_STATUS_BLOCK,
};

const io_completion_all_access: u32 = 0x1f0003;
const timer_all_access: u32 = 0x1f0003;
const wait_packet_all_access: u32 = 0x1f0003;

const TimerType = enum(c_int) { notification = 0, synchronization = 1 };

extern "ntdll" fn NtCreateIoCompletion(handle: *Handle, access: u32, attributes: ?*anyopaque, threads: u32) callconv(.winapi) Status;
extern "ntdll" fn NtSetIoCompletion(port: Handle, key: usize, context: usize, status: Status, information: usize) callconv(.winapi) Status;
extern "ntdll" fn NtRemoveIoCompletionEx(port: Handle, entries: [*]Entry, count: u32, removed: *u32, timeout: ?*const i64, alertable: Boolean) callconv(.winapi) Status;
extern "ntdll" fn NtCreateWaitCompletionPacket(handle: *Handle, access: u32, attributes: ?*anyopaque) callconv(.winapi) Status;
extern "ntdll" fn NtAssociateWaitCompletionPacket(packet: Handle, port: Handle, target: Handle, key: usize, context: usize, status: Status, information: usize, already_signaled: ?*Boolean) callconv(.winapi) Status;
extern "ntdll" fn NtCancelWaitCompletionPacket(packet: Handle, remove_signaled: Boolean) callconv(.winapi) Status;
extern "ntdll" fn NtCreateTimer(handle: *Handle, access: u32, attributes: ?*anyopaque, kind: TimerType) callconv(.winapi) Status;
extern "ntdll" fn NtSetTimer(timer: Handle, due: *const i64, apc: ?*anyopaque, context: ?*anyopaque, resume_system: Boolean, period: i32, previous: ?*Boolean) callconv(.winapi) Status;
/// Windows 10 1803 and later: `flags` may ask for a high-resolution timer.
extern "kernel32" fn CreateWaitableTimerExW(attributes: ?*anyopaque, name: ?[*:0]const u16, flags: u32, access: u32) callconv(.winapi) ?Handle;

const create_waitable_timer_high_resolution: u32 = 0x2;

/// `NtCancelIoFileEx` with no request named: every request on the handle,
/// from any thread of the process. std declares the request non-null.
const cancel_all = @extern(*const fn (file: Handle, request: ?*const windows.IO_STATUS_BLOCK, iosb: *windows.IO_STATUS_BLOCK) callconv(.winapi) Status, .{ .name = "NtCancelIoFileEx", .library_name = "ntdll" });

pub const PortError = error{ SystemResources, Unexpected };

/// A completion port any number of threads may wait on.
pub fn createPort() PortError!Handle {
    var port: Handle = undefined;
    return switch (NtCreateIoCompletion(&port, io_completion_all_access, null, 0)) {
        .SUCCESS => port,
        .INSUFFICIENT_RESOURCES, .NO_MEMORY => error.SystemResources,
        else => |status| windows.unexpectedStatus(status),
    };
}

/// Queues an entry on `port`, from any thread.
pub fn post(port: Handle, key: usize, context: usize, status: Status, information: usize) PortError!void {
    return switch (NtSetIoCompletion(port, key, context, status, information)) {
        .SUCCESS => {},
        .INSUFFICIENT_RESOURCES, .NO_MEMORY => error.SystemResources,
        else => |s| windows.unexpectedStatus(s),
    };
}

/// As `post`, for an entry something waits for and nobody would queue again:
/// it is queued when this returns. The kernel takes memory for each entry;
/// while it has none the thread offers the entry again, a millisecond or more
/// apart, for ten seconds at least. Then, or on any other refusal, the program
/// ends with a message, as what waits would wait for ever.
pub fn deliver(port: Handle, key: usize, context: usize, status: Status, information: usize) void {
    var delivery: Delivery = .{ .port = port, .key = key, .context = context, .status = status, .information = information };
    offer(&delivery);
}

const Delivery = struct {
    port: Handle,
    key: usize,
    context: usize,
    status: Status,
    information: usize,

    fn attempt(d: *Delivery) PortError!void {
        return post(d.port, d.key, d.context, d.status, d.information);
    }

    fn pause(_: *Delivery) void {
        win32.Sleep(1);
    }
};

/// How often `offer` pauses before it gives up.
const most_pauses = 10_000;

/// `delivery.attempt()` until it is taken, `delivery.pause()` between two tries.
fn offer(delivery: anytype) void {
    for (0..most_pauses) |_| {
        delivery.attempt() catch |err| switch (err) {
            error.SystemResources => {
                delivery.pause();
                continue;
            },
            error.Unexpected => break,
        };
        return;
    }
    std.debug.panic("reactor: a completion port took no entry", .{});
}

test "an entry the kernel has no memory for is offered again until it is taken" {
    const Refusing = struct {
        refusals: u32,
        pauses: u32 = 0,
        taken: u32 = 0,

        fn attempt(r: *@This()) PortError!void {
            if (r.pauses < r.refusals) return error.SystemResources;
            r.taken += 1;
        }

        fn pause(r: *@This()) void {
            r.pauses += 1;
        }
    };
    for ([_]u32{ 0, 1, 50 }) |refusals| {
        var refusing: Refusing = .{ .refusals = refusals };
        offer(&refusing);
        try std.testing.expectEqual(refusals, refusing.pauses);
        try std.testing.expectEqual(1, refusing.taken);
    }
}

/// How long `remove` waits: null for no limit, 0 for not at all, else a
/// relative time in 100 ns units (the system's timer resolution applies).
pub fn remove(port: Handle, entries: []Entry, wait_100ns: ?u64) PortError![]Entry {
    var removed: u32 = 0;
    const timeout: i64 = if (wait_100ns) |w| -@as(i64, @intCast(@min(w, std.math.maxInt(i63)))) else 0;
    const status = NtRemoveIoCompletionEx(port, entries.ptr, @intCast(@min(entries.len, std.math.maxInt(u32))), &removed, if (wait_100ns == null) null else &timeout, .FALSE);
    return switch (status) {
        .SUCCESS => entries[0..removed],
        .TIMEOUT, .USER_APC, .ALERTED => entries[0..0],
        .INSUFFICIENT_RESOURCES, .NO_MEMORY => error.SystemResources,
        else => windows.unexpectedStatus(status),
    };
}

/// A file's binding to a completion port (`FileCompletionInformation`).
const CompletionInformation = extern struct {
    port: ?Handle,
    key: usize,
};

pub const BindResult = enum {
    /// Bound now to the port given.
    bound,
    /// Bound to a port already: each handle is bound once, for its life.
    already,
    /// Not a handle opened for overlapped calls, or one that cannot skip
    /// the port on success.
    refused,
};

/// Binds `handle`'s completions to `port` under `key`, and has the system
/// queue no entry for a call that completes at once (nor signal the
/// handle). A handle bound already gets the same modes: a call that
/// completes at once is then finished by its caller, never by an entry.
pub fn bind(handle: Handle, port: Handle, key: usize) BindResult {
    var iosb: windows.IO_STATUS_BLOCK = undefined;
    var info: CompletionInformation = .{ .port = port, .key = key };
    const result: BindResult = switch (windows.ntdll.NtSetInformationFile(handle, &iosb, &info, @sizeOf(CompletionInformation), .Completion)) {
        .SUCCESS => .bound,
        // The second is another thread's binding, made between the two looks the
        // system takes at the handle.
        .INVALID_PARAMETER, .PORT_ALREADY_SET => .already,
        else => return .refused,
    };
    var modes: u32 = skip_completion_port_on_success | skip_set_event_on_handle;
    return switch (windows.ntdll.NtSetInformationFile(handle, &iosb, &modes, @sizeOf(u32), .IoCompletionNotification)) {
        .SUCCESS => result,
        else => .refused,
    };
}

/// `FILE_IO_COMPLETION_NOTIFICATION_INFORMATION`'s flags (a 32-bit word).
const skip_completion_port_on_success: u32 = 0x1;
const skip_set_event_on_handle: u32 = 0x2;

/// Asks the system to end the request whose status block is `iosb`, or
/// every request on `handle` when null. Requests end with
/// `STATUS_CANCELLED`, unless they completed first; either way their
/// entries still arrive.
pub fn cancel(handle: Handle, iosb: ?*const windows.IO_STATUS_BLOCK) void {
    var result: windows.IO_STATUS_BLOCK = undefined;
    // NOT_FOUND: nothing left to end, its entry is on the way.
    _ = cancel_all(handle, iosb, &result);
}

/// Closes `handle`, forgetting its binding first: the next handle to get
/// its number starts unbound.
pub fn close(handle: Handle) void {
    forget(handle);
    _ = windows.ntdll.NtClose(handle);
}

// What reactor knows of the process's bindings.

/// Handles bound to a port, as far as reactor knows: a cache in front of
/// `bind`, so a handle costs one bind call for its life. A binding is the
/// process's (the kernel keeps one per handle, whatever thread made it),
/// so this is too. Direct-mapped: a handle another displaced is bound
/// again, and finds itself bound already. An entry goes when reactor
/// closes the handle (`close`, `forget`); a handle reactor bound must be
/// closed through reactor, or its number, reused, would look bound.
/// An entry says in the number's two low bits, which no handle uses, how the
/// socket's receives are made, once a read has asked.
var bound: [1 << 14]aegis.Atomic(HandleNumber) = @splat(.init(.none));

/// A handle's number, as the cache keeps it: zero, no handle.
const HandleNumber = enum(usize) {
    none = 0,
    _,

    const receives_mask: usize = 0b11;

    fn of(handle: Handle) HandleNumber {
        return @fromBackingInt(@intFromPtr(handle)); // safe: a handle's number, compared and hashed
    }

    /// Whether this is `other`'s handle, whatever its receives.
    fn sameAs(n: HandleNumber, other: HandleNumber) bool {
        return @backingInt(n) & ~receives_mask == @backingInt(other) & ~receives_mask;
    }

    fn receives(n: HandleNumber) Receives {
        return @fromBackingInt(@as(u2, @truncate(@backingInt(n))));
    }

    fn with(n: HandleNumber, r: Receives) HandleNumber {
        return @fromBackingInt((@backingInt(n) & ~receives_mask) | @backingInt(r));
    }
};

/// How a socket's receives are made.
const Receives = enum(u2) {
    /// No read has asked yet.
    unasked = 0,
    /// Overlapped, left with the driver until something comes.
    pending = 1,
    /// A Unix socket's, whose pending receive can miss the other end's end:
    /// refused where it would wait, the wait a poll's. The socket is
    /// non-blocking.
    refused = 2,
    _,
};

/// Whether two handles have one place in the table, where the later bound
/// displaces the other.
pub fn sharePlace(a: Handle, b: Handle) bool {
    return a != b and slotOf(a) == slotOf(b);
}

fn slotOf(handle: Handle) *aegis.Atomic(HandleNumber) {
    return &bound[(@backingInt(HandleNumber.of(handle)) >> 2) & (bound.len - 1)];
}

/// `bind` once per handle: whether `handle` is bound to a port (this one,
/// or one bound before), with the port skipped on success.
pub fn bindOnce(handle: Handle, port: Handle, key: usize) bool {
    const slot = slotOf(handle);
    const value: HandleNumber = .of(handle);
    if (slot.load(.acquire).sameAs(value)) return true;
    switch (bind(handle, port, key)) {
        .bound, .already => {
            slot.store(value, .release);
            return true;
        },
        .refused => return false,
    }
}

/// Whether the bound socket `handle` must be read as a Unix socket is: by
/// receives that are refused where they would wait (`Receives.refused`). The
/// driver is asked once a socket, and again after another handle displaced
/// its entry. A socket whose family it does not say is read so too, and
/// asked about again at its next read; only one it cannot make non-blocking,
/// where such a receive would hold the thread, is read as any other.
pub fn readsRefused(handle: Handle) bool {
    const slot = slotOf(handle);
    const known = slot.load(.acquire);
    if (known.sameAs(.of(handle))) switch (known.receives()) {
        .pending => return false,
        .refused => return true,
        .unasked, _ => {},
    };
    const family = afd.familyOf(handle);
    const receives: Receives = if (family == null or family == windows.ws2_32.AF.UNIX) .refused else .pending;
    if (receives == .refused and !afd.neverBlock(handle)) return false;
    // Kept only beside the binding it was asked under: a handle closed
    // meanwhile has no entry to say it in.
    const unasked: HandleNumber = .of(handle);
    if (family != null) _ = slot.cmpxchgStrong(unasked, unasked.with(receives), .acq_rel, .monotonic);
    return receives == .refused;
}

/// `handle` is going away: drops what reactor knew of it, its receives too.
pub fn forget(handle: Handle) void {
    const slot = slotOf(handle);
    var known = slot.load(.acquire);
    while (known.sameAs(.of(handle))) known = slot.cmpxchgWeak(known, .none, .acq_rel, .acquire) orelse return;
}

test "what is known of a socket's receives goes with its handle, whose number starts unasked again" {
    const handle: Handle = @ptrFromInt(0xfff0); // safe: a number no test's handle has, never given to the system
    const slot = slotOf(handle);
    const number: HandleNumber = .of(handle);
    slot.store(number, .release);
    for ([_]Receives{ .unasked, .pending, .refused }) |receives| {
        slot.store(number.with(receives), .release);
        try std.testing.expect(slot.load(.acquire).sameAs(number));
        try std.testing.expectEqual(receives, slot.load(.acquire).receives());
        // A neighbour in the same slot is another handle, and forgets nothing here.
        const other: Handle = @ptrFromInt(0xfff0 + (bound.len << 2)); // safe: as above
        try std.testing.expectEqual(slot, slotOf(other));
        forget(other);
        try std.testing.expectEqual(number.with(receives), slot.load(.acquire));
        forget(handle);
        try std.testing.expectEqual(HandleNumber.none, slot.load(.acquire));
    }
}

// Wait completion packets.

/// A packet that turns a kernel object's signal into a port entry.
pub fn createWaitPacket() PortError!Handle {
    var packet: Handle = undefined;
    return switch (NtCreateWaitCompletionPacket(&packet, wait_packet_all_access, null)) {
        .SUCCESS => packet,
        .INSUFFICIENT_RESOURCES, .NO_MEMORY => error.SystemResources,
        else => |status| windows.unexpectedStatus(status),
    };
}

pub const ArmError = error{ SystemResources, Unexpected };

/// Queues `context` on `port` under `key` once `target` is signaled; at
/// once when it already is. One entry per association.
pub fn armWaitPacket(packet: Handle, port: Handle, target: Handle, key: usize, context: usize) ArmError!void {
    return switch (NtAssociateWaitCompletionPacket(packet, port, target, key, context, .SUCCESS, 0, null)) {
        .SUCCESS => {},
        .INSUFFICIENT_RESOURCES, .NO_MEMORY => error.SystemResources,
        else => |status| windows.unexpectedStatus(status),
    };
}

pub const Disarmed = enum {
    /// No entry will arrive: the wait was pending, or its entry was taken
    /// back from the port.
    removed,
    /// The association ended with its entry taken from the port already.
    delivered,
    /// The entry is being queued, and arrives.
    arriving,
};

pub fn disarmWaitPacket(packet: Handle) Disarmed {
    return switch (NtCancelWaitCompletionPacket(packet, .TRUE)) {
        .SUCCESS => .removed,
        .PENDING => .arriving,
        else => .delivered,
    };
}

// Waitable timers.

pub const TimerError = error{ SystemResources, Unexpected };

/// A timer that resets as a wait takes its signal. High resolution where
/// the system has them (Windows 10 1803 and later); else the system tick's.
pub fn createTimer() TimerError!struct { Handle, bool } {
    if (CreateWaitableTimerExW(null, null, create_waitable_timer_high_resolution, timer_all_access)) |timer| return .{ timer, true };
    var timer: Handle = undefined;
    return switch (NtCreateTimer(&timer, timer_all_access, null, .synchronization)) {
        .SUCCESS => .{ timer, false },
        .INSUFFICIENT_RESOURCES, .NO_MEMORY => error.SystemResources,
        else => |status| windows.unexpectedStatus(status),
    };
}

/// Arms `timer` for `due`: a negative count of 100 ns units from now, or a
/// positive system time (100 ns since 1601), which follows clock changes.
pub fn setTimer(timer: Handle, due: i64) TimerError!void {
    return switch (NtSetTimer(timer, &due, null, null, .FALSE, 0, null)) {
        .SUCCESS, .TIMER_RESUME_IGNORED => {},
        .INSUFFICIENT_RESOURCES, .NO_MEMORY => error.SystemResources,
        else => |status| windows.unexpectedStatus(status),
    };
}

comptime {
    if (builtin.target.os.tag == .windows) aegis.assert.invariant(@sizeOf(Entry) == 32, "@sizeOf(Entry) == 32");
}
