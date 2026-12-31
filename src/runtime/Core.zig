//! A runtime's state and how it is built: the processors and their loops,
//! the scheduler, the futex table, the lanes, the root task. `Runtime` is
//! its public face; the vtable's slots reach it through `of`.
const Core = @This();

const builtin = @import("builtin");
const std = @import("std");
const aegis = @import("aegis");
const assert = aegis.assert.invariant;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const backend = @import("../backend.zig");
const shuttle = @import("shuttle");
const Stacks = @import("../scheduler/stacks.zig");
const sys_thread = @import("../sys/thread.zig");
const clock = @import("../clock.zig");
const Lanes = @import("../Lanes.zig");
const Lookup = @import("../ops/Lookup.zig");
const Loop = @import("../Loop.zig");
const loop_internal = @import("../loop/internal.zig");
const Task = @import("../scheduler/Task.zig");
const Scheduler = @import("../Scheduler.zig");
const Records = @import("../scheduler/Records.zig");
const Trims = @import("../scheduler/Trims.zig");
const Notifications = @import("../backend/iocp/Notifications.zig");
const Processor = Scheduler.Processor;
const futexes = @import("../ops/futex.zig");
const batch = @import("../ops/batch.zig");
const options_ = @import("options.zig");

pub const Options = options_.Options;
/// Why a runtime could not be made: no evented backend here
/// (`BackendUnavailable`), a ring, a stack or a thread the system refused, or
/// an owned lane with no thread allowed (`SystemResources`), more tasks
/// than the address space holds (`TooManyTasks`), or a CPU of
/// `Options.threads` no thread of the process can be held to
/// (`CpuUnavailable`).
pub const InitError = error{ CpuUnavailable, BackendUnavailable, SystemResources, Unexpected, OutOfMemory, TooManyTasks };

gpa: Allocator,
options: Options,
/// The `Io` this core is handed out as.
vtable: *const Io.VTable,
/// The home processor's scheduler's stack, where it runs on the home thread.
home_stack: shuttle.Stack = undefined,
scheduler: Scheduler,
processors: []Processor,
root: Task,
futex: futexes.Table = .{},
lanes: Lanes,
lookup: Lookup,
jobs: if (builtin.target.os.tag == .windows) Notifications else void,
stderr: Stderr = .{},
csprngs: []Io.Threaded.Csprng,
/// io_uring: the files this runtime opened and has not closed, which alone
/// its rings hold as fixed files.
kept: if (builtin.target.os.tag == .linux) Loop.Kept else void,

/// The home thread's scheduler: on Windows as large as a task's by default,
/// for the trace of a status no error names, which is printed where a
/// completion is read.
const home_stack_size: aegis.units.Bytes(usize) = if (builtin.target.os.tag == .windows) options_.default_stack_size else .fromRaw(256 << 10);

/// An identity a lock is held by: a task's address, or a thread's id
/// marked in its low bit; never dereferenced.
pub const Holder = enum(usize) { none = 0, _ };

/// Standard error, held by a task (which may move between threads) or a
/// thread outside the runtime; its writer runs on the runtime's `Io`.
pub const Stderr = struct {
    mutex: Io.Mutex = .init,
    /// Who holds it, so a holder may lock it again (`depth`).
    holder: aegis.Atomic(Holder) = .init(.none),
    depth: u32 = 0,
    /// Filled when first locked: `File.stderr` is a call on some systems.
    writer: Io.File.Writer = .{
        .io = undefined,
        .interface = Io.File.Writer.initInterface(&.{}),
        .file = undefined,
        .mode = .streaming,
    },
    ready: bool = false,
    mode: Io.Terminal.Mode = .no_color,
};

/// How a runtime's loops are built: the system's backend, or one given
/// per processor (reactor's tests: the seeded fake and a virtual clock).
pub const Construction = union(enum) {
    native,
    custom: struct {
        backends: *Backends,
        clock: clock.Source,
    },
};

/// What makes each processor's custom backend, kept in the record that
/// makes them, which `backendFor` finds by `@fieldParentPtr`.
pub const Backends = struct {
    backendFor: *const fn (b: *Backends, processor: u16) *backend.Custom,
};

/// Builds everything and starts the threads the options name. The calling
/// thread becomes the home thread. `c` must not move. A failure undoes what
/// came before it: nothing is left to deinit.
pub fn init(c: *Core, gpa: Allocator, options: Options, how: Construction, vtable: *const Io.VTable) InitError!void {
    try c.build(gpa, options, how, vtable);
    errdefer c.deinit();
    try c.launch();
}

/// Everything but the threads: stacks reserved, tables, loops, lanes, and
/// the calling thread seated as the home processor's.
fn build(c: *Core, gpa: Allocator, options: Options, how: Construction, vtable: *const Io.VTable) InitError!void {
    if (comptime !Scheduler.supported) return error.BackendUnavailable;
    if (!options.threads.available()) return error.CpuUnavailable;
    const workers: u16 = options.workers orelse options_.defaultWorkers(builtin.target.os.tag, std.Thread.getCpuCount() catch 1);
    // The home processor and one for each worker: the count is the caller's, to its top.
    const count = (aegis.int.Checked(u16).init(workers).add(1) catch return error.SystemResources).raw();
    c.* = .{
        .gpa = gpa,
        .options = options,
        .vtable = vtable,
        .scheduler = undefined,
        .processors = try gpa.alloc(Processor, count),
        .root = .{ .kind = .root, .policy = .{ .home = true, .home_thread = true } },
        .lanes = undefined,
        .lookup = undefined,
        .jobs = undefined,
        .csprngs = undefined,
        .kept = undefined,
    };
    errdefer gpa.free(c.processors);
    if (builtin.target.os.tag == .linux) c.kept = try .init(gpa);
    errdefer if (builtin.target.os.tag == .linux) c.kept.deinit(gpa);
    c.csprngs = try gpa.alloc(Io.Threaded.Csprng, count);
    errdefer gpa.free(c.csprngs);
    @memset(c.csprngs, .uninitialized);

    var stacks = Stacks.init(gpa, .{ .count = options.max_tasks, .size = options.stack_size, .classes = options.stack_classes }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooManyTasks => error.TooManyTasks,
        error.SystemResources => error.SystemResources,
    };
    errdefer stacks.deinit();
    var records = try Records.init(gpa, options.max_tasks);
    errdefer records.deinit(gpa);
    var trims = try Trims.init(gpa, options.max_tasks, count);
    errdefer trims.deinit(gpa);
    c.scheduler = .{
        .processors = c.processors,
        .root = &c.root,
        .stacks = stacks,
        .stack_size = options.stack_size,
        .records = records,
        .trims = trims,
        .scheduling = if (workers == 0) .per_core else options.scheduling,
        .measure_stacks = options.measure_stacks,
        .measure_busy = options.measure_busy,
        .budget_ops = options.budget_ops,
        .budget = clock.spanOf(options.budget_time),
        .home_thread = std.Thread.getCurrentId(),
        .threads = options.threads,
    };

    var made: usize = 0;
    if (builtin.target.os.tag == .windows) c.jobs = try Notifications.init(gpa, options.max_jobs);
    errdefer if (builtin.target.os.tag == .windows) c.jobs.deinit(gpa);
    errdefer for (c.processors[0..made]) |*p| p.loop.backend.deinit(gpa);
    for (c.processors, 0..) |*p, i| {
        p.* = .{ .scheduler = &c.scheduler, .index = @intCast(i), .loop = undefined };
        try c.buildLoop(p, how);
        if (options.measure_busy) p.made_at = p.loop.clock.awake();
        if (comptime builtin.target.os.tag == .windows and Scheduler.supported) if (p.loop.backend == .iocp) {
            p.loop.backend.iocp.notifications = &c.jobs;
        };
        loop_internal.setBatchSink(&p.loop, .{ .context = c, .complete = batch.completed });
        made += 1;
    }
    // A handle's entries arrive on one port for its life; the home loop's
    // is served only while the root waits in the runtime. With workers,
    // the handles it binds go to the first worker's port.
    if (comptime builtin.target.os.tag == .windows and Scheduler.supported) if (c.processors.len > 1 and c.processors[0].loop.backend == .iocp) {
        c.processors[0].loop.backend.iocp.binds_to = c.processors[1].loop.backend.iocp.port;
    };

    try c.lanes.init(gpa, options.offload, .{ .environ = options.environ, .argv0 = options.argv0, .max_jobs = (jobsFor(options.max_tasks, options.max_lookups) catch return error.TooManyTasks).raw(), .cpus = if (options.threads.cpus.len != 0) sys_thread.Cpus.now() else null });
    errdefer c.lanes.deinit(gpa);
    try c.lanes.prepare();

    try c.initMonitor(workers);
    errdefer c.deinitMonitor();
    c.lookup = try Lookup.init(gpa, options.max_lookups);
    errdefer c.lookup.deinit(gpa, &c.lanes);

    const home = &c.processors[0];
    c.home_stack = shuttle.Stack.init(.{ .size = home_stack_size }) catch return error.SystemResources;
    errdefer c.home_stack.deinit();
    // The home thread's scheduler is the home processor's, on a stack of
    // its own: the root, on the thread's own, switches to it to wait.
    const own = Scheduler.seatNow();
    own.context = shuttle.handoff.init(&c.home_stack, *Processor, homeScheduler, home) catch return error.SystemResources;
    own.task = &c.root;
    c.root.seat_context = &own.context;
    c.root.processor_loop = &home.loop;
    home.current = &c.root;
    Scheduler.enter(home);
    home.holdFrom(own);
}

/// The monitor, as the options ask, and the spare pool handoff draws on.
/// Handoff needs a poller any thread may wait on (epoll, kqueue, IOCP) and
/// workers to hand from; then the processors are lent while tasks run their
/// own code, and the slots lend them between calls.
fn initMonitor(c: *Core, workers: u16) InitError!void {
    const kind = c.backendKind();
    const handable = kind == .epoll or kind == .kqueue or kind == .iocp;
    const on = c.options.monitor orelse (workers > 0 and handable);
    if (!on) return;
    const handoff = handable and workers > 0;
    // Enough for every processor to go to a spare once while the thread
    // that lent it still runs its task.
    const cap: u16 = if (handoff) c.options.spares orelse @intCast(c.processors.len) else 0;
    c.scheduler.spares = try .init(c.gpa, c.processors.len, cap);
    errdefer c.scheduler.spares.deinit();
    const monitor = try c.gpa.create(Scheduler.Monitor);
    errdefer c.gpa.destroy(monitor);
    monitor.* = try .init(c.gpa, c.processors.len, handoff, c.options.handoff_after, c.options.report_after);
    c.scheduler.monitor = monitor;
    if (!handoff) return;
    for (c.processors) |*p| p.lends = true;
    _ = Scheduler.lending.fetchAddWrapping(.fromRaw(1), .monotonic);
}

fn deinitMonitor(c: *Core) void {
    if (c.processors[0].lends) _ = Scheduler.lending.fetchSubWrapping(.fromRaw(1), .monotonic);
    if (c.scheduler.monitor) |m| {
        m.deinit(c.gpa);
        c.gpa.destroy(m);
        c.scheduler.spares.deinit();
        c.scheduler.monitor = null;
    }
}

fn buildLoop(c: *Core, p: *Processor, how: Construction) InitError!void {
    switch (how) {
        // Workers' rings are built here, owned by their threads.
        .native => try p.loop.init(c.gpa, .{
            .backend = c.options.backend,
            // Every task may wait on one processor (`per_core`, or none idle
            // to take some), in an operation and its deadline: each loop
            // takes them all, though a ring's queues are sized for its share.
            .max_ops = @max(2 *| c.options.max_tasks, 256),
            .usual_ops = @max(2 *| c.options.max_tasks / @as(u32, @intCast(c.processors.len)), 256),
            .submission_entries = c.options.ring_entries,
            .uring_off = c.options.uring_off,
            .sqpoll = c.options.sqpoll,
            .zero_copy_min = c.options.zero_copy_min,
            .registered_pools = c.options.registered_pools,
            .kept = if (builtin.target.os.tag == .linux) &c.kept else null,
            .owner = if (p.index == 0) .caller else .adopter,
        }),
        .custom => |custom| loop_internal.initWith(&p.loop, c.gpa, .{ .custom = custom.backends.backendFor(custom.backends, p.index) }, custom.clock, 1 << 16),
    }
}

/// The home processor's scheduler, entered the first time the root waits,
/// once that switch has run what the root asked.
fn homeScheduler(home: *Processor) noreturn {
    while (true) {
        home.schedule();
        // The home processor went to another thread while a task here sat
        // in a blocking call: it comes back when the root runs again.
        Scheduler.reclaim(home);
    }
}

/// Starts each worker on its processor, and the monitor. The threads made
/// before one the system refuses are `deinit`'s to join.
fn launch(c: *Core) error{SystemResources}!void {
    for (c.processors[1..]) |*p| p.thread = try spawn(512 << 10, Processor.work, .{p});
    if (c.scheduler.monitor) |m| m.thread = try spawn(256 << 10, Scheduler.watch, .{&c.scheduler});
    // Back to the host: the root runs its own code.
    if (c.processors[0].lends) Scheduler.toUser(&c.root);
}

/// Tests only: asked before each thread `launch` makes; false refuses it, as
/// a system with no thread left does.
pub var thread_for_test: aegis.Atomic(?*const fn () bool) = .init(null);

fn spawn(stack_size: usize, comptime body: anytype, args: anytype) error{SystemResources}!std.Thread {
    if (builtin.is_test) if (thread_for_test.load(.acquire)) |granted| if (!granted()) return error.SystemResources;
    // TSan’s thread-local storage needs more than the small normal OS stack.
    const size = if (builtin.sanitize_thread) (std.Thread.SpawnConfig{}).stack_size else stack_size;
    return std.Thread.spawn(.{ .stack_size = size }, body, args) catch error.SystemResources;
}

pub fn run(c: *Core, mode: Loop.RunMode) void {
    assert(Scheduler.current() == &c.root, "Scheduler.current() == &c.root");
    const Serve = struct {
        after: Scheduler.After = .{ .run = serveRoot },
        mode: Loop.RunMode,
        fn serveRoot(after: *Scheduler.After, t: *Task) void {
            const serve: *@This() = @alignCast(@fieldParentPtr("after", after)); // safe: the field belongs to this record
            Scheduler.processorOf(t).?.serving = .{ .mode = serve.mode };
        }
    };
    var serve: Serve = .{ .mode = mode };
    Scheduler.park(&serve.after);
    // Back to the host, which may now wait on the loop's handle: work
    // handed to the home processor from here on wakes the loop, and work
    // handed to it before this was set makes the handle ready now.
    const p = Scheduler.processorOf(&c.root).?;
    _ = p.remote.away.raise(.seq_cst);
    if (p.hasWork()) p.loop.wake();
}

/// Ends and joins every thread `launch` made.
fn stop(c: *Core) void {
    // The home processor back first, should it have gone to a spare while
    // the host ran its own code; it stays held from here.
    _ = Scheduler.fromUser();
    assert(c.scheduler.stacks.inUse() == 0, "c.scheduler.stacks.inUse() == 0");
    // The monitor first: it reads the seats of the threads that end next.
    if (c.scheduler.monitor) |m| m.stop();
    _ = c.scheduler.stopping.raise(.release);
    c.scheduler.wakeAll();
    // Spares, and workers waiting as spares, see the stop.
    if (c.scheduler.monitor != null) c.scheduler.spares.stop();
    for (c.processors[1..]) |*p| if (p.thread) |t| t.join();
    // A thread of none of them may have woken the last task.
    c.scheduler.awaitVisits();
}

/// From the home thread, once every task has ended.
pub fn deinit(c: *Core) void {
    c.stop();
    Scheduler.leave();
    c.deinitMonitor();
    c.lookup.deinit(c.gpa, &c.lanes);
    c.lanes.deinit(c.gpa);
    const own = Scheduler.seatNow();
    own.context.deinit(&c.home_stack);
    own.* = .{};
    // The home processor's trim timer, on the loop this thread owns; each
    // worker's stopped its own as it ended (`Scheduler.serveThread`).
    c.scheduler.trims.stop(0);
    c.scheduler.trims.deinit(c.gpa);
    for (c.processors) |*p| p.loop.deinit();
    c.home_stack.deinit();
    c.scheduler.stacks.deinit();
    c.scheduler.records.deinit(c.gpa);
    if (builtin.target.os.tag == .windows) c.jobs.deinit(c.gpa);
    if (builtin.target.os.tag == .linux) c.kept.deinit(c.gpa);
    c.gpa.free(c.csprngs);
    c.gpa.free(c.processors);
    c.* = undefined;
}

pub fn io(c: *Core) Io {
    return .{ .userdata = c, .vtable = c.vtable };
}

/// The core an `Io.userdata` is.
pub fn of(userdata: ?*anyopaque) *Core {
    // std.Io implementation contract: the vtable's functions get back the userdata `io` gave, a `Core`, as `?*anyopaque`. Not covered: Runtime.recognize and native.runtimeOf, which read it after `slots.isRuntime`, wait on aegis's ptr+vtable exception
    return @ptrCast(@alignCast(userdata.?));
}

/// The kernel mechanism under this runtime; null for a test's own backend.
pub fn backendKind(c: *const Core) ?backend.Kind {
    return c.processors[0].loop.kind();
}

/// The jobs a runtime's lanes take: every task and lookup it allows, and one more.
fn jobsFor(tasks: u32, lookups: u32) aegis.int.Checked(u32).AddError!aegis.int.Checked(u32) {
    const asked = try aegis.int.Checked(u32).init(tasks).add(lookups);
    return asked.add(1);
}
