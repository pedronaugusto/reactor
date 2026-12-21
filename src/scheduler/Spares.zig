//! Threads without a processor: workers whose processor was handed on while
//! they sat in a blocking call, and the spares the monitor starts on demand
//! to take such a processor. A handed processor waits here until a thread
//! takes it; a thread waits here until a processor comes or the runtime
//! stops. Everything is sized at `init`; threads are the system's, started
//! with no allocator.
const builtin = @import("builtin");
const std = @import("std");
const aegis = @import("aegis");
const assert = aegis.assert.invariant;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Raised = @import("../sync/Raised.zig");

/// Threads without a processor, for a scheduler whose processors are `Item`s.
pub fn Of(comptime Item: type) type {
    return struct {
        const Spares = @This();

        /// What the lock guards.
        const State = struct {
            /// The processors waiting for a thread (`Item`s), the last
            /// posted taken first.
            waiting: aegis.bounded.Buffer(*Item),
            /// Threads waiting here for a processor.
            idle: u32 = 0,
            /// Threads started that have not come to wait yet.
            starting: u32 = 0,
            /// The spares started, joined at stop.
            threads: aegis.bounded.Buffer(std.Thread),
        };

        state: aegis.BlockingGuarded(State),
        /// The most spares that may be started.
        cap: u32,
        /// Moves on every post and at stop, a count that wraps: what waiting
        /// threads wait on.
        signal: aegis.Atomic(aegis.units.Count(Spares, u32)) = .init(.fromRaw(0)),

        pub fn init(gpa: Allocator, processors: usize, cap: u16) Allocator.Error!Spares {
            var waiting = try fixed(*Item, gpa, processors);
            errdefer waiting.deinit(noCleanup(*Item));
            var threads = try fixed(std.Thread, gpa, cap);
            errdefer threads.deinit(noCleanup(std.Thread));
            return .{ .state = .init(.{ .waiting = waiting, .threads = threads }), .cap = cap };
        }

        pub fn deinit(sp: *Spares) void {
            const state = sp.state.teardown();
            assert(state.threads.len() == 0, "state.threads.len() == 0");
            state.waiting.deinit(noCleanup(*Item));
            state.threads.deinit(noCleanup(std.Thread));
            sp.* = undefined;
        }

        /// A buffer of exactly `n` entries, which never grows.
        fn fixed(comptime T: type, gpa: Allocator, n: usize) Allocator.Error!aegis.bounded.Buffer(T) {
            return aegis.bounded.Buffer(T).initAllocated(gpa, n, n) catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.CapacityExceeded => unreachable, // unreachable: the capacity is its own maximum
            };
        }

        /// What `Buffer` runs on each element it still holds when it is cleared: nothing, since a
        /// processor is borrowed and a joined thread is spent.
        fn noCleanup(comptime T: type) fn (*T) void {
            return struct {
                fn run(_: *T) void {}
            }.run;
        }

        fn system() Io {
            return Io.Threaded.global_single_threaded.io();
        }

        /// Whether a thread will take a processor posted now: one waits here and
        /// is not promised already, or is on its way, or one could be started
        /// (`start` then starts it, running `body(context)`).
        pub fn reserve(sp: *Spares, body: anytype, context: anytype) bool {
            var held = sp.state.acquireUncancelable(system());
            defer held.deinit(system());
            const state = held.value();
            if (state.idle + state.starting > state.waiting.len()) return true;
            if (state.threads.len() == sp.cap) return false;
            var thread = std.Thread.spawn(.{ .stack_size = if (builtin.sanitize_thread) (std.Thread.SpawnConfig{}).stack_size else 512 << 10 }, body, .{ context, null }) catch return false;
            state.threads.append(&thread) catch aegis.assert.never("fewer threads than `cap`, checked above");
            state.starting += 1;
            return true;
        }

        /// Hands processor `p` to the next thread that waits; `reserve` promised one.
        pub fn post(sp: *Spares, p: *Item) void {
            var pointer = p;
            var held = sp.state.acquireUncancelable(system());
            held.value().waiting.append(&pointer) catch aegis.assert.invariant(false, "a processor was posted that no spare was promised for");
            _ = sp.signal.fetchAddWrapping(.fromRaw(1), .release);
            held.deinit(system());
            sp.signal.wake(system(), 1);
        }

        /// Tests only: called by a waiting thread that found no processor and
        /// no stop, with the state's lock held, where a test stops the runtime.
        pub var window_for_test: aegis.Atomic(?*const fn () void) = .init(null);

        /// A processor for the calling thread, or null once `stopping` is set.
        /// `fresh`: the thread was just started as a spare.
        pub fn wait(sp: *Spares, stopping: *const Raised, fresh: bool) ?*Item {
            var held = sp.state.acquireUncancelable(system());
            const state = held.value();
            if (fresh) state.starting -= 1;
            state.idle += 1;
            while (true) {
                var p: *Item = undefined;
                state.waiting.pop(&p) catch |err| switch (err) {
                    // No processor yet: the thread waits for one, unless stopping.
                    error.Empty => {
                        // Read before `stopping`: a stop raises that first and
                        // moves the signal after, so one missed below has not
                        // moved the signal yet, and the wait sees it move.
                        const seen = sp.signal.load(.acquire);
                        if (stopping.raised(.acquire)) {
                            state.idle -= 1;
                            held.deinit(system());
                            return null;
                        }
                        if (builtin.is_test) if (window_for_test.load(.acquire)) |window| window();
                        held.deinit(system());
                        sp.signal.waitUncancelable(system(), seen);
                        held = sp.state.acquireUncancelable(system());
                        continue;
                    },
                };
                state.idle -= 1;
                held.deinit(system());
                return p;
            }
        }

        /// At stop, `stopping` raised before: every waiting thread returns, and
        /// every started spare is joined.
        pub fn stop(sp: *Spares) void {
            _ = sp.signal.fetchAddWrapping(.fromRaw(1), .release);
            sp.signal.wake(system(), std.math.maxInt(u32));
            // Joined outside the lock: a spare leaving needs it to see the stop.
            while (sp.started()) |thread| thread.join();
        }

        /// A started spare not joined yet, taken off the list; null once
        /// every one is.
        fn started(sp: *Spares) ?std.Thread {
            var held = sp.state.acquireUncancelable(system());
            defer held.deinit(system());
            var thread: std.Thread = undefined;
            held.value().threads.pop(&thread) catch |err| switch (err) {
                error.Empty => return null,
            };
            return thread;
        }
    };
}
