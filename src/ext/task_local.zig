//! A value a task carries for the code it calls: a request's id for a log
//! line, a trace's span, a user, where passing it through every function
//! between would put it in the signatures of code that does not use it.
//!
//! ```zig
//! var request: reactor.TaskLocal(Request) = .{};
//!
//! try request.with(io, .{ .id = id }, serve, .{ io, stream });
//! // Anywhere below `serve`, in the same task:
//! if (request.get()) |r| log.info("{d}: done", .{r.id});
//! ```
const std = @import("std");
const Io = std.Io;

const Local = @import("../scheduler/Local.zig");
const locals = @import("../ops/locals.zig");
const slots = @import("../runtime/slots.zig");

/// A value of type `T` for each task. Declare it as a container-level `var`:
/// its address tells it from every other.
///
/// A task that is started has no values, whoever starts it and wherever it
/// runs, as it may outlive the call that set them. Its first function can
/// set them again:
///
/// ```zig
/// var child = try io.concurrent(Request.run, .{ io, request.get().?.* });
/// // where `run` begins with: return request.with(io, r, serve, .{io});
/// ```
///
/// Nor does a function `blocking` runs on a runtime's thread for blocking
/// calls see the values of the task that waits for it: hand it what it needs.
pub fn TaskLocal(comptime T: type) type {
    return struct {
        const Self = @This();

        /// So that no two have one address.
        unused: u8 = 0,

        /// `function(args...)` on the calling task, with `value` what `get`
        /// gives in it and in all it calls. The value from before is back
        /// when it returns, whether with a result, an error or `Canceled`.
        ///
        /// In a task a runtime started, `io` may be any: the runtime's, a
        /// layer over it, another. Elsewhere (a runtime's root, a task or
        /// thread of `Io.Threaded`) the value is the thread's, and `io` is
        /// the runtime's or an `Io.Threaded`'s own: under any other, whose
        /// tasks may share the thread, `error.NoTaskLocals`. So is a call
        /// from a stack that is not its task's, as a simulation's tasks
        /// inside one of a runtime's are. In both cases `function` is not
        /// called.
        ///
        /// A scheduler that is neither, handed the `Io` of the thread it runs
        /// on by one of its tasks, stops the program at the end of `with`
        /// if the task was moved, or another's `with` begun, meanwhile.
        pub fn with(local: *Self, io: Io, value: T, comptime function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) With(@TypeOf(function)) {
            const place: locals.Place = .now();
            switch (place) {
                .task => {},
                .thread => if (!keepsToThread(io)) return error.NoTaskLocals,
                .foreign => return error.NoTaskLocals,
            }
            const held = value;
            var set: Local = .{ .key = local, .value = @ptrCast(&held), .previous = null }; // safe: `get` reads it back under this address as the `T` it is
            place.put(&set);
            defer place.drop(&set);
            return @call(.auto, function, args);
        }

        /// The value the calling task has; null where it has none. It is
        /// there until the `with` that set it returns.
        ///
        /// `Io.Threaded` runs an `async` function on its caller's stack when
        /// it has no thread to spare, and such a one sees its caller's
        /// values; under a runtime it sees none, on whatever stack.
        pub fn get(local: *const Self) ?*const T {
            return @ptrCast(@alignCast(locals.find(local) orelse return null)); // safe: `with` alone sets a value under this address, from a `T`
        }
    };
}

/// What `with` returns: the function's result, and its own error.
fn With(comptime F: type) type {
    const R = @typeInfo(F).@"fn".return_type.?;
    return switch (@typeInfo(R)) {
        .error_union => |e| (e.error_set || error{NoTaskLocals})!e.payload,
        else => error{NoTaskLocals}!R,
    };
}

/// Whether the code that has `io` runs on its thread's own stack until it
/// returns, where no task of a runtime's runs.
fn keepsToThread(io: Io) bool {
    return slots.isRuntime(io.vtable) or io.vtable == Io.Threaded.global_single_threaded.io().vtable;
}
