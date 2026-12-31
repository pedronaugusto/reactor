//! Spawn options std.Io cannot express. A foreign Io supports only defaults.
const std = @import("std");
const aegis = @import("aegis");
const Io = std.Io;
const native = @import("native.zig");
const tasks = @import("../ops/tasks.zig");

pub const Priority = @import("../scheduler/Task.zig").Priority;
pub const Options = struct {
    stack_size: ?aegis.units.Bytes(usize) = null,
    priority: Priority = .normal,
    /// Keeps the task on the runtime's home thread, the one that called
    /// `init` and runs the root, for what a thread owns: a window, a C
    /// library that keeps its state by thread. It runs when the root waits in
    /// the `Io` or calls `run`, and never beside it.
    home_thread: bool = false,
};
pub const ConcurrentError = Io.ConcurrentError;

/// As `Io.concurrent`, with a private stack reservation and a latency class
/// for the one task: `function(args...)` on a task of its own, its result
/// the future's. A null `stack_size` is the runtime's own; any other takes a
/// stack at least that large from those `Runtime.Options` reserved.
/// `ConcurrencyUnavailable` when none is free, or when `io` is not a runtime
/// and an option is not its default.
pub fn concurrent(io: Io, comptime function: anytype, args: std.meta.ArgsTuple(@TypeOf(function)), options: Options) ConcurrentError!Io.Future(@typeInfo(@TypeOf(function)).@"fn".return_type.?) {
    if (options.stack_size == null and options.priority == .normal and !options.home_thread) return io.concurrent(function, args);
    const core = native.runtimeOf(io) orelse return error.ConcurrencyUnavailable;
    const entered = native.enter();
    defer native.leave(entered);
    const result_type = @typeInfo(@TypeOf(function)).@"fn".return_type.?;
    const Args = @TypeOf(args);
    const Entry = struct {
        fn start(context: *const anyopaque, result: *anyopaque) void {
            const a: *const Args = @ptrCast(@alignCast(context)); // std's Io.concurrent contract hands the start function its arguments as bytes; the task copied Args there with its alignment
            const r: *result_type = @ptrCast(@alignCast(result)); // std's Io.concurrent contract; the task reserved the result's bytes with its alignment
            r.* = @call(.auto, function, a.*);
        }
    };
    const task = try tasks.concurrentWith(&core.scheduler, @sizeOf(result_type), .of(result_type), std.mem.asBytes(&args), .of(Args), Entry.start, @returnAddress(), .{ .stack_size = options.stack_size, .priority = options.priority, .home_thread = options.home_thread });
    return .{ .any_future = @ptrCast(task), .result = undefined }; // std's Io.Future holds an opaque AnyFuture, which reactor's await and cancel read back as the Task
}
