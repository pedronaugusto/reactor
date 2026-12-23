//! epoll as a readiness poller. A descriptor is registered once, for every
//! direction (reads, writes, priority conditions) and edge-triggered (`EPOLLET`), when it is first waited on;
//! a regular file or directory refuses (`EPERM`), and is then called in
//! place. A wait with a timeout waits on a timerfd that fires by then,
//! a microsecond late at most and free of the thread's timer slack. Wakes from other
//! threads write an eventfd; `real` and `boot` timers are one absolute
//! timerfd each.
const std = @import("std");
const Raised = @import("../../sync/Raised.zig");
const Io = std.Io;
const posix = std.posix;
const linux = std.os.linux;

const readiness = @import("../readiness.zig");
const Wait = @import("../wait.zig").Wait;
const timeline = @import("../../clock.zig");
const kernel_time = @import("../kernel_time.zig");

const Epoll = @This();

pub const name = "epoll";
pub const max_events = 256;
/// A wait registers its descriptor again before it parks, where it asked
/// `poll(2)`, the same one call: an `EPOLL_CTL_MOD` has the kernel look at
/// the descriptor afresh, so one that is ready then is reported by the next
/// wait, and on `ENOENT` (the descriptor was closed behind the loop's back
/// and its number taken by another, whose registration the kernel dropped)
/// it is added again (`register`). A wait trusted the record, and one on a
/// number closed with a plain close and opened again was never reported.
pub const rearms = true;

/// Events of these keys are reactor's own, never a record's.
const wake_key: u64 = std.math.maxInt(u64);
const clock_keys = [2]u64{ std.math.maxInt(u64) - 1, std.math.maxInt(u64) - 2 };
const wait_key: u64 = std.math.maxInt(u64) - 3;
const clock_ids = [2]linux.timerfd_clockid_t{ .REALTIME, .BOOTTIME };
const timer_abstime: u32 = 1;
/// How much later than a wait asks its timer may fire: a loop's wait for one
/// deadline comes as a span each time, and two of them read back as points a
/// little apart. The wheel's own tick.
const timer_slack: timeline.Span = .literal("1us");
/// A realtime timer whose clock is set reports it, so the timers are
/// looked at again.
const timer_cancel_on_set: u32 = 2;

epfd: linux.fd_t,
wake_fd: linux.fd_t,
wake_pending: Raised = .{},
/// One timerfd per clock, made when the clock's first timer is armed.
clock_fds: [2]?linux.fd_t = .{ null, null },
/// A timerfd a wait with a timeout waits on, made at the first.
wait_fd: ?linux.fd_t = null,
/// When the wait timer was last set to fire, on the awake clock. It has
/// fired once that has passed, and not before.
wait_at: timeline.Awake = .fromRaw(0),
events: [max_events]linux.epoll_event = undefined,

fn errno(rc: usize) linux.E {
    return linux.errno(rc);
}

pub fn init() readiness.InitError!Epoll {
    const rc = linux.epoll_create1(linux.EPOLL.CLOEXEC);
    switch (errno(rc)) {
        .SUCCESS => {},
        .MFILE, .NFILE, .NOMEM => return error.SystemResources,
        else => return error.Unexpected,
    }
    const epfd: linux.fd_t = @intCast(rc);
    errdefer _ = linux.close(epfd);
    const efd = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    if (errno(efd) != .SUCCESS) return error.SystemResources;
    const wake_fd: linux.fd_t = @intCast(efd);
    errdefer _ = linux.close(wake_fd);
    var event: linux.epoll_event = .{ .events = linux.EPOLL.IN, .data = .{ .u64 = wake_key } };
    if (errno(linux.epoll_ctl(epfd, linux.EPOLL.CTL_ADD, wake_fd, &event)) != .SUCCESS) return error.SystemResources;
    return .{ .epfd = epfd, .wake_fd = wake_fd };
}

pub fn deinit(e: *Epoll) void {
    for (e.clock_fds) |fd| if (fd) |f| {
        _ = linux.close(f);
    };
    if (e.wait_fd) |fd| _ = linux.close(fd);
    _ = linux.close(e.wake_fd);
    _ = linux.close(e.epfd);
    e.* = undefined;
}

/// epoll applies every change at once: never full.
pub fn full(e: *const Epoll) bool {
    _ = e;
    return false;
}

/// `fd` reports readiness every way under `key`, from now on.
pub fn register(e: *Epoll, fd: linux.fd_t, key: u64, have: readiness.Directions, direction: readiness.Direction) readiness.RegisterError!readiness.Directions {
    _ = direction;
    if (fd < 0) return error.Unpollable;
    var event: linux.epoll_event = .{
        .events = linux.EPOLL.IN | linux.EPOLL.OUT | linux.EPOLL.PRI | linux.EPOLL.RDHUP | linux.EPOLL.ET,
        .data = .{ .u64 = key },
    };
    // Registered every way already: only the key changes (a record taken
    // again for a descriptor whose earlier registration still stands).
    const first: u32 = if (have.none()) linux.EPOLL.CTL_ADD else linux.EPOLL.CTL_MOD;
    var ctl = first;
    while (true) {
        switch (errno(linux.epoll_ctl(e.epfd, ctl, fd, &event))) {
            .SUCCESS => return .all,
            .EXIST => ctl = linux.EPOLL.CTL_MOD,
            .NOENT => ctl = linux.EPOLL.CTL_ADD,
            // Not a file (a regular one), or closed since the wait began: the
            // operation's own call says which.
            .PERM, .BADF => return error.Unpollable,
            .NOMEM, .NOSPC => return error.SystemResources,
            else => |err| return posix.unexpectedErrno(err),
        }
    }
}

/// `fd` no longer reports readiness here. Removed even when it is about
/// to close: a duplicate of it would keep the registration alive.
pub fn deregister(e: *Epoll, fd: linux.fd_t, have: readiness.Directions, leaving: readiness.Leaving) void {
    _ = leaving;
    if (have.none()) return;
    _ = linux.epoll_ctl(e.epfd, linux.EPOLL.CTL_DEL, fd, null);
}

/// Takes the kernel's events, waiting as `wait` allows. A wait with a
/// timeout waits on a timerfd armed for it: epoll's own timeout, even
/// `epoll_pwait2`'s, carries the thread's timer slack (50 µs by default),
/// a timerfd none, so a sleep ends as near its deadline as on io_uring.
pub fn wait(e: *Epoll, timeout: Wait) readiness.PollError![]const linux.epoll_event {
    const events: []linux.epoll_event = &e.events;
    const max: u32 = @intCast(events.len);
    const ms: i32 = switch (timeout) {
        .nowait => 0,
        .forever => -1,
        .up_to => |span| if (e.armWait(span)) -1 else blk: {
            const ms = span.convert(.millisecond, u64, .up);
            break :blk @intCast(@min(ms.raw(), std.math.maxInt(i32)));
        },
    };
    const rc = linux.epoll_wait(e.epfd, events.ptr, max, ms);
    return switch (errno(rc)) {
        .SUCCESS => events[0..rc],
        .INTR => events[0..0],
        .NOMEM => error.SystemResources,
        else => |err| posix.unexpectedErrno(err),
    };
}

/// The wait timer, set to fire by `span` from now; false when there is none
/// to set (then the wait rounds its timeout up to milliseconds). One that
/// fires before then already is left as it is: a server's deadlines mostly
/// stay where they are or move later, and the wait it ends early for nothing
/// is followed by one that sets it again.
fn armWait(e: *Epoll, span: timeline.Span) bool {
    const fd = e.wait_fd orelse blk: {
        const rc = linux.timerfd_create(.MONOTONIC, .{ .CLOEXEC = true, .NONBLOCK = true });
        if (errno(rc) != .SUCCESS) return false;
        const fd: linux.fd_t = @intCast(rc);
        // Edge-triggered: an expiry wakes one wait, with nothing to read.
        var event: linux.epoll_event = .{ .events = linux.EPOLL.IN | linux.EPOLL.ET, .data = .{ .u64 = wait_key } };
        if (errno(linux.epoll_ctl(e.epfd, linux.EPOLL.CTL_ADD, fd, &event)) != .SUCCESS) {
            _ = linux.close(fd);
            return false;
        }
        e.wait_fd = fd;
        break :blk fd;
    };
    const now = timeline.awakeOf(Io.Clock.awake.now(Io.Threaded.global_single_threaded.io()));
    // Zero would disarm it: a nanosecond instead.
    const at = now.saturatingAdd(.fromRaw(@max(span.raw(), 1)));
    if (e.wait_at.compare(now) == .gt and e.wait_at.compare(at.saturatingAdd(timer_slack)) != .gt) return true;
    const cut = timeline.parts(at.sinceEpoch());
    const spec: linux.itimerspec = .{
        .it_interval = .{ .sec = 0, .nsec = 0 },
        .it_value = .{ .sec = @intCast(cut.sec), .nsec = cut.nsec }, // safe: seconds of a u64 of nanoseconds fit i64
    };
    if (errno(linux.timerfd_settime(fd, @bitCast(timer_abstime), &spec, null)) != .SUCCESS) return false;
    e.wait_at = at;
    return true;
}

pub fn decode(event: *const linux.epoll_event) readiness.Decoded {
    const key = event.data.u64;
    if (key == wake_key) return .wake;
    if (key == wait_key) return .ignore;
    if (key == clock_keys[0]) return .{ .clock = .real };
    if (key == clock_keys[1]) return .{ .clock = .boot };
    const bits = event.events;
    const failed = bits & (linux.EPOLL.ERR | linux.EPOLL.HUP) != 0;
    return .{ .record = .{
        .key = key,
        .read = failed or bits & (linux.EPOLL.IN | linux.EPOLL.RDHUP) != 0,
        .write = failed or bits & linux.EPOLL.OUT != 0,
        .priority = failed or bits & linux.EPOLL.PRI != 0,
        .read_ended = bits & (linux.EPOLL.HUP | linux.EPOLL.RDHUP) != 0,
    } };
}

/// From any thread: the next (or a waiting) call returns a wake event.
pub fn wake(e: *Epoll) void {
    if (e.wake_pending.raise(.acq_rel)) return;
    const one: u64 = 1;
    _ = linux.write(e.wake_fd, std.mem.asBytes(&one), 8); // eight bytes, as an eventfd is written
}

/// After a wake event: the next wake writes again.
pub fn woken(e: *Epoll) void {
    var count: u64 = 0;
    _ = linux.read(e.wake_fd, std.mem.asBytes(&count), 8); // eight bytes, as an eventfd reads
    e.wake_pending.clear(.release);
}

pub fn handle(e: *const Epoll) linux.fd_t {
    return e.epfd;
}

/// `clock`'s one timer, armed for `deadline` (nanoseconds on that clock),
/// or disarmed.
pub fn armClock(e: *Epoll, clock: readiness.Clock, deadline: ?kernel_time.KernelTime) readiness.SubmitError!void {
    const i = @backingInt(clock);
    const fd = e.clock_fds[i] orelse blk: {
        if (deadline == null) return;
        const rc = linux.timerfd_create(clock_ids[i], .{ .CLOEXEC = true, .NONBLOCK = true });
        if (errno(rc) != .SUCCESS) return error.SystemResources;
        const fd: linux.fd_t = @intCast(rc);
        var event: linux.epoll_event = .{ .events = linux.EPOLL.IN, .data = .{ .u64 = clock_keys[i] } };
        if (errno(linux.epoll_ctl(e.epfd, linux.EPOLL.CTL_ADD, fd, &event)) != .SUCCESS) {
            _ = linux.close(fd);
            return error.SystemResources;
        }
        e.clock_fds[i] = fd;
        break :blk fd;
    };
    // A deadline of zero disarms: one at the clock's zero fires at its
    // first nanosecond instead.
    const value: timeline.Parts = if (deadline) |at| timeline.parts(kernel_time.sinceZero(if (at.compare(.fromRaw(1)) == .lt) .fromRaw(1) else at)) else .{ .sec = 0, .nsec = 0 };
    const spec: linux.itimerspec = .{
        .it_interval = .{ .sec = 0, .nsec = 0 },
        .it_value = .{ .sec = @intCast(value.sec), .nsec = value.nsec },
    };
    const flags: u32 = timer_abstime | if (clock == .real) timer_cancel_on_set else 0;
    switch (errno(linux.timerfd_settime(fd, @bitCast(flags), &spec, null))) {
        .SUCCESS, .CANCELED => {},
        else => return error.Unexpected,
    }
}

/// A clock's timer fired or its clock was set: reading it lets it fire
/// again.
pub fn clockFired(e: *Epoll, clock: readiness.Clock) void {
    const fd = e.clock_fds[@backingInt(clock)] orelse return;
    var count: u64 = 0;
    _ = linux.read(fd, std.mem.asBytes(&count), 8); // eight bytes, as a timerfd reads
}
