//! reactor: an evented `std.Io` for Zig, and the loop under it.
//!
//! `Runtime` is a complete `std.Io` on each kernel's own completion queue,
//! with stackful tasks on a work-stealing scheduler; it can run with no
//! thread of its own, driven by a host's loop. `Loop` is one thread's
//! completion engine, usable alone inside any host loop.
//!
//! The extensions take any `Io` and say what `std.Io` cannot: waits on
//! kernel objects, blocking calls off the workers, signals, and the
//! networking calls `std.Io` cannot keep everywhere. On a runtime they are
//! native; on any other `Io` they take the best path its slots allow.
const ext = @import("ext.zig");

/// One thread's completion engine: no threads, no allocation after `init`.
pub const Loop = @import("Loop.zig");
/// N loops plus stackful tasks: the `std.Io`.
pub const Runtime = @import("Runtime.zig");

/// What `wait` and `waitAny` wait on.
pub const Waitable = ext.wait.Waitable;
pub const WaitError = ext.wait.WaitError;
pub const wait = ext.wait.wait;
pub const waitAny = ext.wait.waitAny;
/// The most members one `waitAny` takes.
pub const wait_max = ext.wait.max;
/// A wake-up any thread can send to a task waiting on it.
pub const Wake = ext.Wake;
/// A process a wait reports once it has ended; it never reaps.
pub const Process = ext.Process;
/// A Windows job object's messages.
pub const Job = ext.Job;
/// Calls that can take milliseconds, off the workers.
pub const blocking = ext.blocking.blocking;
/// Adapter for a library's raw device flush calls.
pub const syncLane = ext.blocking.syncLane;
/// A library's `Blocking` that runs its jobs through `syncLane`.
pub const syncLaneFor = ext.blocking.syncLaneFor;
/// Signals and console control events, to several listeners each.
pub const Signals = ext.Signals;
/// A repeating timer, with a rule for the ticks nobody waited for.
pub const Interval = ext.Interval;
/// Connect with a timeout, bounded lookups, multicast, aborts, deadlines, receivers.
pub const net = ext.net;
/// Times an extension took the path for an `Io` that is not a runtime.
pub const fallbacks = ext.native.fallbacks;

/// Backend-native requests, with the runtime's cancellation and deadlines.
pub const kernel = ext.kernel;

/// Per-task stack reservation, latency class, and a place on the home thread.
pub const TaskOptions = ext.tasks.Options;
/// `Io.concurrent` with those options for its one task.
pub const concurrent = ext.tasks.concurrent;
/// A value a task carries for the code it calls.
pub const TaskLocal = ext.task_local.TaskLocal;
