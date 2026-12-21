//! Bounded, detachable libc lookups. Request storage belongs to the
//! runtime, so cancelling a caller never leaves libc using its stack.
const Lookup = @This();
const std = @import("std");
const aegis = @import("aegis");
const Raised = @import("../sync/Raised.zig");
const Io = std.Io;
const net = Io.net;
const Allocator = std.mem.Allocator;
const Scheduler = @import("../Scheduler.zig");
const Task = @import("../scheduler/Task.zig");
const Lanes = @import("../Lanes.zig");
const getaddrinfo = @import("../sys/getaddrinfo.zig");

pub const capacity = 64;
pub const Provider = *const fn ([]const u8, u16, ?net.IpAddress.Family, []net.IpAddress, ?*[254]u8) getaddrinfo.Error!getaddrinfo.Result;
pub const Result = struct { count: usize, canonical: ?net.HostName = null };
const State = enum(u8) { pending, completed, canceled };
const Finished = enum(u32) { running, finished };

pub const Record = struct {
    occupied: Raised = .{},
    /// Whether the lookup has finished; a free record's has.
    finished: aegis.Atomic(Finished) = .init(.finished),
    published: Raised = .{},
    notified: Raised = .{},
    state: aegis.Atomic(State) = .init(.pending),
    hook: Task.Hook = .{ .cancel = cancel },
    after: Scheduler.After = .{ .run = submit },
    job: Lanes.Job = .{ .run = run, .done = done, .lane = .lookup, .pending = .init(.fromRaw(0)) },
    /// The task's own, which wakes it: it may look up through another
    /// runtime's `Io`.
    scheduler: *Scheduler = undefined,
    task: *Task = undefined,
    provider: Provider = undefined,
    name: [254]u8 = undefined,
    name_len: usize = 0,
    port: u16 = 0,
    family: ?net.IpAddress.Family = null,
    addresses: [capacity]net.IpAddress = undefined,
    canonical_buffer: [254]u8 = undefined,
    result: net.HostName.LookupError!getaddrinfo.Result = undefined,
    lanes: *Lanes = undefined,

    fn notify(r: *Record) void {
        if (!r.published.raised(.seq_cst)) return;
        if (!r.notified.raise(.seq_cst)) r.scheduler.ready(r.task, .completed);
    }

    fn cancel(hook: *Task.Hook, _: *Task) void {
        const r: *Record = @alignCast(@fieldParentPtr("hook", hook)); // safe: the hook belongs to this request
        if (r.state.cmpxchgStrong(.pending, .canceled, .seq_cst, .seq_cst) == null) r.notify();
    }

    fn submit(after: *Scheduler.After, _: *Task) void {
        const r: *Record = @fieldParentPtr("after", after);
        _ = r.published.raise(.seq_cst);
        if (r.state.load(.seq_cst) == .canceled) r.notify();
        r.lanes.submit(&r.job);
    }

    fn run(job: *Lanes.Job) void {
        const r: *Record = @alignCast(@fieldParentPtr("job", job)); // safe: the job belongs to this request
        r.result = if (r.state.load(.acquire) == .canceled) error.Canceled else result: {
            break :result r.provider(r.name[0..r.name_len], r.port, r.family, &r.addresses, &r.canonical_buffer);
        };
    }

    fn done(job: *Lanes.Job) void {
        const r: *Record = @alignCast(@fieldParentPtr("job", job)); // safe: the job belongs to this request
        // A call its lane refused never ran, and left no result.
        if (job.rejected) r.result = error.SystemResources;
        const completed = r.state.cmpxchgStrong(.pending, .completed, .seq_cst, .seq_cst) == null;
        r.finished.store(.finished, .release);
        r.finished.wake(Io.Threaded.global_single_threaded.io(), 1);
        if (completed) r.notify();
    }
};

records: []Record,

pub fn init(gpa: Allocator, count: u32) Allocator.Error!Lookup {
    const records = try gpa.alloc(Record, count);
    @memset(records, .{});
    return .{ .records = records };
}

/// Detached calls must have ended before the lanes and storage are freed.
pub fn deinit(l: *Lookup, gpa: Allocator, lanes: *Lanes) void {
    const system = Io.Threaded.global_single_threaded.io();
    for (l.records) |*r| {
        while (r.finished.load(.acquire) == .running) r.finished.waitUncancelable(system, .running);
        r.job.group.await(lanes.executor(.lookup)) catch aegis.assert.never("shutdown runs outside a cancelable Threaded task");
    }
    for (l.records) |*r| lanes.retire(&r.job);
    gpa.free(l.records);
    l.* = undefined;
}

fn acquire(l: *Lookup) ?*Record {
    for (l.records) |*r| {
        if (r.occupied.raise(.acquire)) continue;
        if (r.finished.load(.acquire) == .running or r.job.held()) {
            r.occupied.clear(.release);
            continue;
        }
        if (r.job.admitted()) r.lanes.retire(&r.job);
        r.job = .{ .run = Record.run, .done = Record.done, .lane = .lookup, .pending = .init(.fromRaw(0)) };
        return r;
    }
    return null;
}

/// Completion wins a race with cancellation; an uninterruptible libc
/// call whose caller was canceled holds its slot until it actually ends.
pub fn resolve(l: *Lookup, lanes: *Lanes, provider: Provider, name: net.HostName, options: net.HostName.LookupOptions, out: []net.IpAddress) net.HostName.LookupError!Result {
    const t = Scheduler.current() orelse return direct(lanes, provider, name, options, out);
    if (lanes.inlined()) return direct(lanes, provider, name, options, out);
    const r = l.acquire() orelse return error.SystemResources;
    defer r.occupied.clear(.release);
    r.scheduler = Scheduler.processor().?.scheduler;
    r.task = t;
    r.lanes = lanes;
    r.provider = provider;
    @memcpy(r.name[0..name.bytes.len], name.bytes);
    r.name_len = name.bytes.len;
    r.port = options.port;
    r.family = options.family;
    r.published.clear(.monotonic);
    r.notified.clear(.monotonic);
    r.state.store(.pending, .monotonic);
    aegis.assert.invariant(lanes.started, "lanes.started");
    if (!lanes.admit(&r.job)) return error.SystemResources;
    t.enterWait(&r.hook) catch |err| {
        lanes.retire(&r.job);
        return err;
    };
    r.finished.store(.running, .release);
    r.job.pending.store(.fromRaw(1), .monotonic);
    Scheduler.park(&r.after);
    t.leaveWait();
    if (r.state.load(.acquire) == .canceled) return t.acknowledge();
    const result = try r.result;
    const n = @min(result.addresses.len, out.len);
    @memcpy(out[0..n], r.addresses[0..n]);
    var canonical: ?net.HostName = null;
    if (options.canonical_name_buffer) |buffer| if (result.canonical) |name_result| {
        @memcpy(buffer[0..name_result.bytes.len], name_result.bytes);
        canonical = net.HostName.init(buffer[0..name_result.bytes.len]) catch null;
    };
    return .{ .count = n, .canonical = canonical };
}

fn direct(lanes: *Lanes, provider: Provider, name: net.HostName, options: net.HostName.LookupOptions, out: []net.IpAddress) net.HostName.LookupError!Result {
    lanes.countInline(.lookup);
    const result = try provider(name.bytes, options.port, options.family, out, options.canonical_name_buffer);
    return .{ .count = result.addresses.len, .canonical = result.canonical };
}
