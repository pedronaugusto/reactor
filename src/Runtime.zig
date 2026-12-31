//! N loops plus stackful tasks on a work-stealing scheduler: a complete
//! `std.Io`. `init` builds everything and starts the workers the options
//! name; the thread that calls it is the home thread, where root code runs on
//! its own stack and never migrates. With `workers = 0` and
//! `offload = .none` the runtime has no thread of its own and the host calls
//! `run(mode)`, once per frame or when `backendHandle` is readable.
const Runtime = @This();

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const backend = @import("backend.zig");
const clocks = @import("clock.zig");
const Lanes = @import("Lanes.zig");
const Loop = @import("Loop.zig");
const Core = @import("runtime/Core.zig");
const options = @import("runtime/options.zig");
const slots = @import("runtime/slots.zig");
const Scheduler = @import("Scheduler.zig");

pub const Backend = options.Backend;
pub const Scheduling = options.Scheduling;
pub const Lane = options.Lane;
pub const Files = options.Files;
pub const Offload = options.Offload;
pub const Threads = options.Threads;
pub const Options = options.Options;
pub const InitError = Core.InitError;

/// The runtime's; not to be touched.
core: Core,

/// Builds the runtime in place (stacks reserved, tables, rings, lane pools)
/// and starts it: `io()` works when this returns. The calling thread becomes
/// the home thread. A failure undoes itself; nothing is left to deinit. `r`
/// must not move until `deinit`.
pub fn init(r: *Runtime, gpa: Allocator, o: Options) InitError!void {
    return r.core.init(gpa, o, .native, &slots.vtable);
}

/// From the home thread: runs ready tasks and completions there as `mode`
/// allows. A host loop calls it per frame or when `backendHandle` is
/// readable; with `workers = 0` it is how tasks run.
pub fn run(r: *Runtime, mode: Loop.RunMode) void {
    const entered = Scheduler.fromUser();
    defer if (entered) |t| Scheduler.toUser(t);
    r.core.run(mode);
}

/// The home loop's: readable when `run(.nowait)` has work.
pub fn backendHandle(r: *Runtime) error{ Unsupported, SystemResources, Unexpected }!Io.File.Handle {
    return r.core.processors[0].loop.backendHandle();
}

/// The longest the host may wait before calling `run(.nowait)`: zero
/// while the home processor has a task ready or a message to serve.
pub fn nextTimeout(r: *const Runtime) ?Io.Duration {
    const entered = Scheduler.fromUser();
    defer if (entered) |t| Scheduler.toUser(t);
    const home = &r.core.processors[0];
    if (home.hasWork()) return .zero;
    return home.loop.nextTimeout();
}

/// From the home thread, after every task has ended: stops and joins every
/// thread, and frees what `init` made.
pub fn deinit(r: *Runtime) void {
    r.core.deinit();
    r.* = undefined;
}

/// The runtime's `std.Io`. A descriptor the runtime does I/O on is the
/// runtime's until it is closed through this `Io` (or announced with
/// `Loop.closing`); closed any other way, a plain `close`, and its number
/// taken by another, an operation on the new descriptor waits forever. A
/// `wait` on a descriptor the caller holds is not bound by this.
pub fn io(r: *Runtime) Io {
    return r.core.io();
}

/// The kernel mechanism under this runtime.
pub fn backendKind(r: *const Runtime) ?backend.Kind {
    return r.core.backendKind();
}

/// The runtime an `Io` is, unless it is another `Io` (or one wrapping a
/// runtime, which takes the other `Io`s' path).
pub fn recognize(any: Io) ?*Runtime {
    if (!slots.isRuntime(any.vtable)) return null;
    const c = Core.of(any.userdata);
    return @fieldParentPtr("core", c);
}

pub const Stats = struct {
    workers: u16,
    tasks: u32,
    max_tasks: u32,
    steals: u64,
    forced_yields: u64,
    /// Tasks ready to run that no worker has taken into its own queue.
    queued: u32,
    lanes: [Lanes.count]Lanes.Stats,
    /// Processors the monitor handed to a spare thread from a worker whose
    /// task ran its own code, or sat in a blocking call, past `handoff_after`.
    handoffs: u64,
    /// Tasks that held their processor past `report_after`.
    stalls: u64,
    /// Deep idle parked stacks whose unused pages were discarded.
    stack_trims: u64,
    /// Deepest task frame observed at a park, retained after task release.
    parked_high_water: usize,
    /// Deepest touched task storage; null unless measure_stacks is on.
    stack_high_water: ?usize,
};

pub fn stats(r: *Runtime) Stats {
    var lanes: [Lanes.count]Lanes.Stats = undefined;
    for (&lanes, 0..) |*l, i| l.* = r.core.lanes.stats(@fromBackingInt(@intCast(i)));
    var overall: usize = 0;
    for (r.core.processors) |*processor| {
        overall = @max(overall, processor.stack_high_water.load(.monotonic).raw());
    }
    return .{
        .parked_high_water = r.core.scheduler.records.deepest(),
        .stack_high_water = if (r.core.options.measure_stacks) overall else null,
        .stack_trims = r.core.scheduler.shared.stack_trims.load(.monotonic).raw(),
        .workers = @intCast(r.core.processors.len - 1),
        .tasks = r.core.scheduler.stacks.inUse(),
        .max_tasks = r.core.options.max_tasks,
        .steals = r.core.scheduler.shared.steals.load(.monotonic).raw(),
        .forced_yields = r.core.scheduler.shared.forced_yields.load(.monotonic).raw(),
        .queued = r.core.scheduler.injectedLen(),
        .lanes = lanes,
        .handoffs = if (r.core.scheduler.monitor) |m| m.handoffs.load(.monotonic).raw() else 0,
        .stalls = if (r.core.scheduler.monitor) |m| m.stalls.load(.monotonic).raw() else 0,
    };
}

/// One of the runtime's processors, as `worker` finds it.
pub const Worker = struct {
    /// Tasks ready in its own queue that another may take. The one it runs
    /// next, and those that stay with it, are not counted.
    queued: u32,
    /// null unless `Options.measure_busy` is on.
    time: ?Time,

    /// Its time since the runtime was made, in two parts.
    pub const Time = struct {
        /// All it did not wait: tasks run, and looking for more. On the home
        /// processor the host's own code counts too.
        busy: Io.Duration,
        /// In its kernel with nothing to do. What the kernel then brings is
        /// taken in the same call and counts here.
        waited: Io.Duration,
    };
};

/// From any thread: how worker `index` does, from 1 to `Stats.workers`; 0
/// is the home thread's processor. A worker's processor goes on being its
/// own while a spare thread holds it. Two looks give the busy share between
/// them.
pub fn worker(r: *Runtime, index: u16) Worker {
    const p = &r.core.processors[index];
    return .{
        .queued = p.local.offers() + p.latency.offers(),
        .time = if (!r.core.scheduler.measure_busy) null else time: {
            // The clock first: a wait that begins after it counts as none.
            const now = p.loop.clock.awake();
            const waited = p.waited.load(.monotonic).by(now);
            const all = clocks.since(p.made_at, now);
            break :time .{ .busy = all.saturatingSub(waited).toIoDuration(), .waited = waited.toIoDuration() };
        },
    };
}

/// Stream counters and live task summaries without allocating or stopping workers.
pub fn dump(r: *Runtime, writer: *Io.Writer) Io.Writer.Error!void {
    const snapshot = r.stats();
    try writer.print("workers={d} tasks={d}/{d} steals={d} forced_yields={d}\n", .{ snapshot.workers, snapshot.tasks, snapshot.max_tasks, snapshot.steals, snapshot.forced_yields });
    for (std.enums.values(Lane), snapshot.lanes) |lane, status| {
        try writer.print("lane={s} running={d} queued={d} threads={d} inline={d}\n", .{ @tagName(lane), status.running, status.queued, status.threads, status.@"inline" });
    }
    try r.core.scheduler.records.dump(writer);
}
