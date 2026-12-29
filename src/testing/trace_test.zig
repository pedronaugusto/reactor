//! std's stack traces and file calls on a task of the default stack: each in a
//! child, as one that outgrows the stack ends the process. And what such stacks
//! cost.
const builtin = @import("builtin");
const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const Again = @import("Again.zig");
const Runtime = @import("../Runtime.zig");
const windows = std.os.windows;
const is_windows = builtin.target.os.tag == .windows;

const What = enum { unexpected, panic };

/// Some 256 KiB of a program's own frames, and then what prints a trace.
noinline fn deep(depth: usize, what: What) usize {
    var frame: [2048]u8 = undefined;
    const bytes: *volatile [2048]u8 = &frame;
    for (0..frame.len) |i| bytes[i] = @truncate(depth + i);
    if (depth > 0) return deep(depth - 1, what) + bytes[17];
    switch (what) {
        .unexpected => {
            const err: anyerror = if (is_windows) windows.unexpectedStatus(.CONNECTION_RESET) else std.posix.unexpectedErrno(.CONNRESET);
            if (err != error.Unexpected) return 0;
        },
        .panic => @panic("deep in a task"),
    }
    return bytes[0];
}

fn onTask(io: Io, what: What) Io.Cancelable!usize {
    const n = deep(120, what);
    // The task goes on, and can still park.
    try io.sleep(.fromMilliseconds(1), .awake);
    return n;
}

fn child(what: What) !void {
    var r: Runtime = undefined;
    try r.init(testing.allocator, .{ .workers = 0, .max_tasks = 2, .offload = .none });
    defer r.deinit();
    var future = try r.io().concurrent(onTask, .{ r.io(), what });
    std.mem.doNotOptimizeAway(try future.await(r.io()));
    try Io.File.stdout().writeStreamingAll(testing.io, "the task went on\n");
}

fn run(name: []const u8, variable: []const u8) !std.process.RunResult {
    var again: Again = try .init(name, variable);
    defer again.deinit();
    const result = try std.process.run(testing.allocator, testing.io, .{ .argv = &.{again.path}, .environ_map = &again.environ });
    errdefer {
        testing.allocator.free(result.stdout);
        testing.allocator.free(result.stderr);
    }
    errdefer std.debug.print("the child ended {any} and said:\n{s}\n", .{ result.term, result.stderr });
    for ([_][]const u8{ "Stack overflow", "recursive panic" }) |lost| try testing.expect(std.mem.find(u8, result.stderr, lost) == null);
    return result;
}

const unexpected_name = "an unexpected error on a task of the default stack prints its trace, and the task goes on";
test "an unexpected error on a task of the default stack prints its trace, and the task goes on" {
    const variable = "REACTOR_UNEXPECTED_CHILD";
    if (try Again.is(variable)) return child(.unexpected);
    const result = try run(unexpected_name, variable);
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    try testing.expect(std.mem.find(u8, result.stdout, "the task went on") != null);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    if (is_windows and std.options.unexpected_error_tracing) try testing.expect(std.mem.find(u8, result.stderr, "trace_test.zig") != null);
}

const panic_name = "a panic deep in a task of the default stack prints its trace";
test "a panic deep in a task of the default stack prints its trace" {
    const variable = "REACTOR_PANIC_CHILD";
    if (try Again.is(variable)) return child(.panic);
    const result = try run(panic_name, variable);
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    try testing.expect(std.mem.find(u8, result.stdout, "the task went on") == null);
    try testing.expect(std.mem.find(u8, result.stderr, "deep in a task") != null);
    // A build with no debug information has no lines to print.
    if (is_windows and builtin.optimize.runtimeSafety()) try testing.expect(std.mem.find(u8, result.stderr, "trace_test.zig") != null);
}

/// Opens, stats and renames a file by path. With no lane to run on, std's
/// frames for each path are on the stack of the task this runs on.
fn byPath(io: Io, dir: Io.Dir) !void {
    const file = try dir.createFile(io, "one", .{});
    file.close(io);
    const opened = try dir.openFile(io, "one", .{});
    opened.close(io);
    try testing.expectEqual(Io.File.Kind.file, (try dir.statFile(io, "one", .{})).kind);
    try dir.rename("one", dir, "two", io);
    try testing.expectError(error.FileNotFound, dir.statFile(io, "one", .{}));
}

const by_path_name = "a task of the default stack opens, stats and renames a file with no lane to do it on";
test "a task of the default stack opens, stats and renames a file with no lane to do it on" {
    const variable = "REACTOR_BY_PATH_CHILD";
    if (try Again.is(variable)) {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var r: Runtime = undefined;
        try r.init(testing.allocator, .{ .workers = 0, .max_tasks = 2, .offload = .none });
        defer r.deinit();
        var future = try r.io().concurrent(byPath, .{ r.io(), tmp.dir });
        try future.await(r.io());
        return Io.File.stdout().writeStreamingAll(testing.io, "the file was renamed\n");
    }
    const result = try run(by_path_name, variable);
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    try testing.expect(std.mem.find(u8, result.stdout, "the file was renamed") != null);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
}

/// The memory this process has committed.
fn committed() !usize {
    var counters: windows.PROCESS.VM_COUNTERS = undefined;
    const status = windows.ntdll.NtQueryInformationProcess(windows.GetCurrentProcess(), .VmCounters, &counters, @sizeOf(windows.PROCESS.VM_COUNTERS), null);
    if (status != .SUCCESS) return error.NoCounters;
    return counters.PagefileUsage;
}

/// What a runtime of the default 16,384 tasks commits as it is made.
fn cost(options: Runtime.Options) !usize {
    const before = try committed();
    var r: Runtime = undefined;
    try r.init(std.heap.page_allocator, options);
    defer r.deinit();
    return try committed() -| before;
}

test "the default stacks of a runtime are reserved, and commit no more than small ones" {
    if (!is_windows) return error.SkipZigTest;
    // The first runtime of a process loads what every later one finds.
    _ = try cost(.{ .workers = 0, .offload = .none });
    const small = try cost(.{ .workers = 0, .offload = .none, .stack_size = .fromRaw(64 << 10) });
    const default = try cost(.{ .workers = 0, .offload = .none });
    errdefer std.debug.print("committed at init: {d} bytes with stacks of 64 KiB, {d} with the default\n", .{ small, default });
    try testing.expect(default <= small + (1 << 20));
}
