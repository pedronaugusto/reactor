//! The threads a runtime makes for its tasks: what the system calls them,
//! the CPUs its workers are held to, and what the host does as each starts
//! and ends. `Runtime.Options.threads`; read while the runtime lives.
const Threads = @This();

const std = @import("std");
const aegis = @import("aegis");
const system = @import("../sys/thread.zig");

/// The first part of each thread's name: `name-1` the first worker,
/// `name-s1` the first spare, `name-m` the monitor. Cut to what the system
/// keeps of a name (15 bytes on Linux), the end whole. null: unnamed.
name: ?[]const u8 = null,
/// Holds each worker to one of these CPUs, by the system's own numbers: the
/// first worker to the first, and from the first again where there are more
/// workers. Not the home thread, which is the host's, nor the monitor, a
/// spare or a lane's threads. Empty: the system places them. A CPU the
/// process may not use, or any on a system that holds no thread to one
/// (`holds_cpus`), is `error.CpuUnavailable` from `init`. On Linux and
/// FreeBSD a thread or a process a task starts by itself begins held so too.
/// On Windows with more than 64 CPUs the home thread and the lanes' stay in
/// the group of 64 they were in.
cpus: []const u16 = &.{},
/// Called on each thread as it starts and ends.
hooks: ?*Hooks = null,

/// Whether this system holds a thread to a CPU: Linux, FreeBSD and Windows.
pub const holds_cpus = system.holds_cpus;

/// One of the runtime's threads.
pub const Thread = struct {
    kind: Kind,
    /// From 1, among those of its kind. A spare's comes round after 65,535, to 0.
    number: u16,

    pub const Kind = enum {
        /// Runs tasks from the start.
        worker,
        /// Runs tasks in a worker's place while one computes or sits in a
        /// blocking call; started when first needed.
        spare,
        /// Watches the others, and runs no task.
        monitor,
    };
};

/// What the host does on the runtime's own threads, kept in a record of the
/// host's, which each function finds from `hooks` by `@fieldParentPtr`.
/// Neither is a task: they make no call on the runtime's `Io`. Several
/// threads may be in either at once. Every one started has ended when the
/// runtime's `deinit` returns, or its `init` fails.
pub const Hooks = struct {
    /// Before the thread runs its first task.
    started: ?*const fn (hooks: *Hooks, thread: Thread) void = null,
    /// After its last.
    ending: ?*const fn (hooks: *Hooks, thread: Thread) void = null,
};

/// Whether the system holds a thread to each of `cpus`, asked by trying
/// each on the calling thread, which goes on where it might before.
pub fn available(t: *const Threads) bool {
    if (t.cpus.len == 0) return true;
    const before = system.Cpus.now() orelse return false;
    defer _ = before.hold();
    for (t.cpus) |cpu| {
        const only = system.Cpus.only(cpu) orelse return false;
        if (!only.hold()) return false;
    }
    return true;
}

/// On the thread itself, before anything it runs.
pub fn begin(t: *const Threads, thread: Thread) void {
    if (t.name) |first| {
        var buffer: [system.name_max + 1]u8 = undefined;
        system.name(named(&buffer, first, thread));
    }
    // A CPU taken from the process since `init` tried it is no reason to
    // stop: the thread runs where the system puts it.
    if (thread.kind == .worker and t.cpus.len != 0) if (system.Cpus.only(t.cpus[(thread.number - 1) % t.cpus.len])) |only| {
        _ = only.hold();
    };
    if (t.hooks) |hooks| if (hooks.started) |started| started(hooks, thread);
}

/// On the thread itself, after everything it ran.
pub fn end(t: *const Threads, thread: Thread) void {
    if (t.hooks) |hooks| if (hooks.ending) |ending| ending(hooks, thread);
}

/// `thread`'s name in `buffer`, `first` cut where the whole is too long, at
/// a character's start.
fn named(buffer: []u8, first: []const u8, thread: Thread) [:0]const u8 {
    var room: [8]u8 = undefined;
    const last = switch (thread.kind) {
        .worker => std.mem.print(&room, "-{d}", .{thread.number}),
        .spare => std.mem.print(&room, "-s{d}", .{thread.number}),
        .monitor => std.mem.print(&room, "-m", .{}),
    } catch |err| switch (err) {
        error.NoSpaceLeft => aegis.assert.never("two bytes and a u16's five digits fit in eight"),
    };
    var kept = @min(first.len, buffer.len -| (1 + last.len));
    while (kept > 0 and kept < first.len and first[kept] & 0xc0 == 0x80) kept -= 1;
    @memcpy(buffer[0..kept], first[0..kept]);
    @memcpy(buffer[kept..][0..last.len], last);
    buffer[kept + last.len] = 0;
    return buffer[0 .. kept + last.len :0];
}

test "a thread's name keeps its end, and is cut between characters" {
    var buffer: [16]u8 = undefined;
    try std.testing.expectEqualStrings("pool-1", named(&buffer, "pool", .{ .kind = .worker, .number = 1 }));
    try std.testing.expectEqualStrings("a-long-nam-s123", named(&buffer, "a-long-name-for-it", .{ .kind = .spare, .number = 123 }));
    try std.testing.expectEqualStrings("twelve-bytes-m", named(&buffer, "twelve-bytes\u{e9}", .{ .kind = .monitor, .number = 1 }));
}
