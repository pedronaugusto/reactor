//! Source layers, lowest first. Every production source has one place;
//! a layer imports only from the ones below it.
const gantry = @import("gantry");

pub const layers: []const gantry.rules.Layer = &.{
    .{ .name = "seam", .patterns = &.{
        "src/seam.zig",
    } },
    .{ .name = "system calls", .patterns = &.{
        "src/sys.zig",
        "src/sys/crash.zig",
        "src/sys/socket.zig",
        "src/sys/file.zig",
        "src/sys/afd.zig",
        "src/sys/windows.zig",
        "src/sys/dial.zig",
        "src/sys/BufferRing.zig",
        "src/sys/Notify.zig",
        "src/sys/poll.zig",
        "src/sys/process.zig",
        "src/sys/win32.zig",
        "src/sys/getaddrinfo.zig",
        "src/sys/lookup_windows.zig",
        "src/sys/winsock/unix.zig",
        "src/sys/pipe_windows.zig",
        "src/sys/receive.zig",
        "src/sys/message.zig",
        "src/sys/multicast.zig",
        "src/sys/interfaces.zig",
        "src/sys/sendfile.zig",
        "src/sys/options.zig",
        "src/sys/raw.zig",
        "src/sys/winsock.zig",
        "src/sys/message/windows.zig",
        "src/sys/datagram.zig",
        "src/sys/peer.zig",
        "src/sys/unix_datagram.zig",
        "src/sys/thread.zig",
    } },
    .{ .name = "time and lanes", .patterns = &.{
        "src/Wheel.zig",
        "src/clock.zig",
        "src/Lanes.zig",
        "src/lanes/SlotPool.zig",
        "src/sync.zig",
        "src/sync/Raised.zig",
        "src/sync/FreeList.zig",
    } },
    .{ .name = "backends", .patterns = &.{
        "src/backend.zig",
        "src/backend/Custom.zig",
        "src/backend/op.zig",
        "src/backend/pending.zig",
        "src/backend/slab.zig",
        "src/backend/kernel_time.zig",
        "src/backend/Uring.zig",
        "src/backend/uring/results.zig",
        "src/backend/uring/scratch.zig",
        "src/backend/uring/vectors.zig",
        "src/backend/Iocp.zig",
        "src/backend/iocp/results.zig",
        "src/backend/iocp/scratch.zig",
        "src/backend/uring/Accept.zig",
        "src/backend/uring/Receive.zig",
        "src/backend/uring/Kept.zig",
        "src/backend/uring/Files.zig",
        "src/backend/uring/descriptors.zig",
        "src/backend/uring/Buffers.zig",
        "src/backend/iocp/Notifications.zig",
        "src/backend/wait.zig",
        "src/backend/readiness.zig",
        "src/backend/readiness/calls.zig",
        "src/backend/readiness/closes.zig",
        "src/backend/readiness/records.zig",
        "src/backend/readiness/Waiter.zig",
        "src/backend/readiness/Epoll.zig",
        "src/backend/readiness/Kqueue.zig",
    } },
    .{ .name = "loop", .patterns = &.{
        "src/Loop.zig",
        "src/loop/internal.zig",
    } },
    .{ .name = "scheduler", .patterns = &.{
        "src/Scheduler.zig",
        "src/scheduler/Task.zig",
        "src/scheduler/stacks.zig",
        "src/scheduler/Records.zig",
        "src/scheduler/Trims.zig",
        "src/scheduler/run_queue.zig",
        "src/scheduler/inbox.zig",
        "src/scheduler/Monitor.zig",
        "src/scheduler/Spares.zig",
        "src/scheduler/stage.zig",
        "src/scheduler/Threads.zig",
        "src/scheduler/Local.zig",
        "src/scheduler/waited.zig",
    } },
    .{ .name = "operations", .patterns = &.{
        "src/ops.zig",
        "src/ops/perform.zig",
        "src/ops/futex.zig",
        "src/ops/tasks.zig",
        "src/ops/locals.zig",
        "src/ops/batch.zig",
        "src/ops/lane_call.zig",
        "src/ops/readiness.zig",
        "src/ops/resolve.zig",
        "src/ops/timeout.zig",
        "src/ops/resolve/order.zig",
        "src/ops/lookup/windows.zig",
        "src/ops/Lookup.zig",
    } },
    .{ .name = "runtime", .patterns = &.{
        "src/Runtime.zig",
        "src/runtime/Core.zig",
        "src/runtime/options.zig",
        "src/runtime/route.zig",
        "src/runtime/slots.zig",
        "src/runtime/io_ops.zig",
        "src/runtime/send_file.zig",
        "src/runtime/child.zig",
        "src/runtime/files.zig",
    } },
    .{ .name = "extensions", .patterns = &.{
        "src/ext.zig",
        "src/ext/native.zig",
        "src/ext/kernel.zig",
        "src/ext/tasks.zig",
        "src/ext/task_local.zig",
        "src/ext/Overlapped.zig",
        "src/ext/Process.zig",
        "src/ext/wait.zig",
        "src/ext/Job.zig",
        "src/ext/blocking.zig",
        "src/ext/Signals.zig",
        "src/ext/Interval.zig",
        "src/ext/net.zig",
        "src/ext/net/owned.zig",
        "src/ext/net/connect.zig",
        "src/ext/net/pipe.zig",
        "src/ext/net/options.zig",
        "src/ext/net/listen.zig",
        "src/ext/net/bind.zig",
        "src/ext/net/multicast.zig",
        "src/ext/net/interfaces.zig",
        "src/ext/net/resolve.zig",
        "src/ext/net/abort.zig",
        "src/ext/net/reset.zig",
        "src/ext/net/peek.zig",
        "src/ext/net/unix.zig",
        "src/ext/net/unix/datagram.zig",
        "src/ext/net/relay.zig",
        "src/ext/net/Deadlines.zig",
        "src/ext/net/system.zig",
        "src/ext/net/system/bounded.zig",
        "src/ext/net/message.zig",
        "src/ext/net/Receiver.zig",
        "src/ext/net/receiver/Groups.zig",
        "src/ext/net/receiver/Registrations.zig",
    } },
    .{ .name = "public", .patterns = &.{
        "src/reactor.zig",
    } },
};

pub const entries: []const []const u8 = &.{};

/// The seam in front of reactor's raw socket calls is a module of its
/// own, so `reactor` and `reactor.testing` share one; `reactor.testing` is
/// the tests' (`src/testing.zig`, test support).
pub const modules: []const gantry.NamedModule = &.{
    .{ .name = "seam", .path = "src/seam.zig", .from = "src/**" },
    .{ .name = "reactor.testing", .path = "src/testing.zig", .from = "src/**" },
};

pub const references: []const gantry.rules.ReferenceRule = &.{
    .{
        .name = "named dependencies",
        .unresolved_only = true,
        .except_targets = &.{
            "aegis",
            // Tests only: airlock's syncs through `syncLane`.
            "airlock",
            "builtin",
            "shakedown",
            "shuttle",
            // The death test selects one test through its portable runner.
            "preflight_order",
            "preflight_runner_options",
            "std",
        },
    },
    .{ .name = "source siblings", .suffix = ".zig", .relative = true, .except_targets = &.{"src/**"} },
    // reactor's networking reaches the system through one door,
    // `src/ext/net/system.zig`, which asks the seam's hook before any raw
    // call: nothing else in `src/ext/net` imports a system binding, the
    // door's own helpers or the waits that poll a handle. The receive
    // groups are the runtime's own rings, reached only on a runtime's task,
    // which no hooked `Io` is.
    .{
        .name = "networking's system calls through its door",
        .from = "src/ext/net/**",
        .target = "src/sys/**",
        .except_from = &.{ "src/ext/net/system.zig", "src/ext/net/system/**", "src/ext/net/receiver/**" },
    },
    .{
        .name = "networking's raw helpers behind its door",
        .from = "src/ext/net/**",
        .target = "src/ext/net/system/**",
        .except_from = &.{ "src/ext/net/system.zig", "src/ext/net/system/**" },
    },
    .{
        .name = "networking's waits through its door",
        .from = "src/ext/net/**",
        .target = "src/ext/wait.zig",
        .except_from = &.{ "src/ext/net/system.zig", "src/ext/net/system/**" },
    },
};

/// Tokens only their owners may spell: a raw call on a socket or a named
/// pipe is the system bindings', the backends' and the networking door's,
/// and the door's key is the door's alone, so no entry point makes leave
/// for a raw call without asking the seam.
pub const owned: []const gantry.rules.TokenRule = &.{
    .{
        .name = "raw socket and pipe calls",
        .tokens = &.{
            "sendto",
            "recvfrom",
            "recvmsg",
            "sendmsg",
            "setsockopt",
            "NtDeviceIoControlFile",
            "GetLastError",
            "CreateFileW",
            "CreateNamedPipeW",
            "LocalFree",
            "ConvertStringSecurityDescriptorToSecurityDescriptorW",
        },
        .owners = &.{
            "src/sys/**",
            "src/backend/**",
            "src/ext/net/system.zig",
            "src/ext/net/system/**",
            // Job objects and processes are Windows' own, apart from networking.
            "src/ext/Job.zig",
            "src/ext/Process.zig",
            // Tests reach the system to check what reactor did there.
            "src/*_test.zig",
        },
    },
    .{ .name = "the networking door's key", .tokens = &.{"door_key"}, .owners = &.{"src/ext/net/system.zig"} },
};

pub const required = blk: {
    var count: usize = 0;
    for (layers) |layer| count += layer.patterns.len;
    var paths: [count][]const u8 = undefined;
    var i: usize = 0;
    for (layers) |layer| for (layer.patterns) |path| {
        paths[i] = path;
        i += 1;
    };
    break :blk paths;
};
