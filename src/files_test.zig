//! Fixed-file cache lifetime on a real ring.
const builtin = @import("builtin");
const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const Files = @import("backend/uring/Files.zig");
const Kept = @import("backend/uring/Kept.zig");

test "a positional read of a write-only file reports its missing read capability" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const Runtime = @import("Runtime.zig");
    var runtime: Runtime = undefined;
    runtime.init(testing.allocator, .{ .backend = .io_uring, .workers = 0, .max_tasks = 32 }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => return err,
    };
    defer runtime.deinit();
    const io = runtime.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "write-only", .{});
    defer file.close(io);
    var byte: [1]u8 = undefined;
    try testing.expectError(error.NotOpenForReading, file.readPositional(io, &.{&byte}, 0));
    // Two buffers go as another entry than one, with the same errors.
    var other: [1]u8 = undefined;
    try testing.expectError(error.NotOpenForReading, file.readPositional(io, &.{ &byte, &other }, 0));
}

/// A runtime on io_uring with no thread but the test's, which counts what
/// its one ring is given.
const Ring = struct {
    runtime: @import("Runtime.zig"),

    fn init(r: *Ring) !void {
        r.runtime.init(testing.allocator, .{ .backend = .io_uring, .workers = 0, .max_tasks = 32 }) catch |err| switch (err) {
            error.BackendUnavailable => return error.SkipZigTest,
            else => return err,
        };
    }

    /// How many entries the ring was ever given, wrapping.
    fn entries(r: *Ring) u32 {
        return r.runtime.core.scheduler.processors[0].loop.backend.io_uring.ring.sq.sqe_tail;
    }
};

test "a file name longer than the file system takes is NameTooLong" {
    if (comptime builtin.target.os.tag != .linux) return error.SkipZigTest;
    var ring: Ring = undefined;
    try ring.init();
    defer ring.runtime.deinit();
    const io = ring.runtime.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const name: [256]u8 = @splat('a');
    try testing.expectError(error.NameTooLong, tmp.dir.openFile(io, &name, .{}));
    try testing.expectError(error.NameTooLong, tmp.dir.createFile(io, &name, .{}));
    try testing.expectError(error.NameTooLong, tmp.dir.openDir(io, &name, .{}));
    try testing.expectError(error.NameTooLong, tmp.dir.statFile(io, &name, .{}));
}

test "a repeated byte is written a buffer at a time, positioned or streamed" {
    if (comptime builtin.target.os.tag != .linux) return error.SkipZigTest;
    var ring: Ring = undefined;
    try ring.init();
    defer ring.runtime.deinit();
    const io = ring.runtime.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const size = 1 << 20;
    const read = try testing.allocator.alloc(u8, size);
    defer testing.allocator.free(read);
    for ([_][]const u8{ "positioned", "streamed" }) |name| {
        const file = try tmp.dir.createFile(io, name, .{});
        defer file.close(io);
        var buffer: [4096]u8 = undefined;
        var writer = if (std.mem.eql(u8, name, "streamed")) file.writerStreaming(io, &buffer) else file.writer(io, &buffer);
        const before = ring.entries();
        try writer.interface.splatByteAll('p', size);
        try writer.interface.flush();
        // Eight pieces an entry: of 512 bytes positioned, of 64 streamed.
        // A byte an entry made more than a million.
        try testing.expect(ring.entries() -% before <= size / 512 + 8);
        try testing.expectEqual(size, (try tmp.dir.readFile(testing.io, name, read)).len);
        try testing.expect(std.mem.allEqual(u8, read, 'p'));
    }
}

test "what a file writer had buffered and the slice after it are one write" {
    if (comptime builtin.target.os.tag != .linux) return error.SkipZigTest;
    var ring: Ring = undefined;
    try ring.init();
    defer ring.runtime.deinit();
    const io = ring.runtime.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const header: [100]u8 = @splat('h');
    const body: [16 << 10]u8 = @splat('b');
    const records = 50;
    const read = try testing.allocator.alloc(u8, records * (header.len + body.len) + 1);
    defer testing.allocator.free(read);
    for ([_][]const u8{ "positioned", "streamed" }) |name| {
        const file = try tmp.dir.createFile(io, name, .{});
        defer file.close(io);
        var buffer: [4096]u8 = undefined;
        var writer = if (std.mem.eql(u8, name, "streamed")) file.writerStreaming(io, &buffer) else file.writer(io, &buffer);
        const before = ring.entries();
        for (0..records) |_| {
            try writer.interface.writeAll(&header);
            try writer.interface.writeAll(&body);
        }
        try writer.interface.flush();
        // Two a record when the header went alone.
        try testing.expect(ring.entries() -% before <= records + 8);
        const written = try tmp.dir.readFile(testing.io, name, read);
        try testing.expectEqual(records * (header.len + body.len), written.len);
        for (0..records) |i| {
            const record = written[i * (header.len + body.len) ..][0 .. header.len + body.len];
            try testing.expect(std.mem.allEqual(u8, record[0..header.len], 'h'));
            try testing.expect(std.mem.allEqual(u8, record[header.len..], 'b'));
        }
    }
}

/// The runtime's `Io`, its positional reads counted.
const CountedReads = struct {
    var calls: usize = 0;
    var inner: *const std.Io.VTable = undefined;

    fn read(userdata: ?*anyopaque, file: std.Io.File, data: []const []u8, offset: u64) std.Io.File.ReadPositionalError!usize {
        calls += 1;
        return inner.fileReadPositional(userdata, file, data, offset);
    }
};

test "small reads through a file reader's buffer fill the buffer" {
    if (comptime builtin.target.os.tag != .linux) return error.SkipZigTest;
    var ring: Ring = undefined;
    try ring.init();
    defer ring.runtime.deinit();
    const real = ring.runtime.io();
    var vtable = real.vtable.*;
    vtable.fileReadPositional = CountedReads.read;
    CountedReads.inner = real.vtable;
    const io: std.Io = .{ .userdata = real.userdata, .vtable = &vtable };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const size = 1 << 20;
    const bytes = try testing.allocator.alloc(u8, size);
    defer testing.allocator.free(bytes);
    for (bytes, 0..) |*b, i| b.* = @truncate(i / 64);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "records", .data = bytes });
    const file = try tmp.dir.openFile(io, "records", .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    CountedReads.calls = 0;
    var record: [64]u8 = undefined;
    for (0..size / record.len) |i| {
        try reader.interface.readSliceAll(&record);
        try testing.expect(std.mem.allEqual(u8, &record, @truncate(i)));
    }
    // A record and a buffer a call; one call a record made 16,384.
    try testing.expect(CountedReads.calls <= size / (record.len + buffer.len) + 8);
}

test "a read of several buffers the ring makes is one entry" {
    if (comptime builtin.target.os.tag != .linux) return error.SkipZigTest;
    const vectors = @import("backend/uring/vectors.zig");
    const perform = @import("ops/perform.zig");
    const Loop = @import("Loop.zig");
    const native = @import("ext/native.zig");
    var ring: Ring = undefined;
    try ring.init();
    defer ring.runtime.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "pieces", .data = "..onetwo" });
    const file = try tmp.dir.openFile(testing.io, "pieces", .{});
    defer file.close(testing.io);
    var one: [3]u8 = undefined;
    var two: [8]u8 = undefined;
    const pieces = [_]std.posix.iovec{ .{ .base = &one, .len = one.len }, .{ .base = &two, .len = two.len } };
    var request: vectors.Positional = .init(.read, file.handle, &pieces, 2);
    var op: Loop.Op = .{ .backend = .{ .kind = .{ .raw = .{ .uring = &request.raw } } } };
    const entered = native.enter();
    defer native.leave(entered);
    const before = ring.entries();
    try perform.run(&op, .{});
    try testing.expect(ring.entries() -% before <= 2); // the wake's poll may be armed with it
    try testing.expectEqual(@as(i32, 6), (try op.backend.result.raw).uring);
    try testing.expectEqualStrings("one", &one);
    try testing.expectEqualStrings("two", two[0..3]);
}

test "removing a fixed file preserves requests not submitted yet" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var owner: struct {
        const Self = @This();
        ring: linux.IoUring,
        pub fn consumePublished(self: *Self) void {
            std.debug.assert(self.ring.flags & linux.IORING_SETUP_SQPOLL == 0);
        }
    } = .{ .ring = linux.IoUring.init(32, 0) catch return error.SkipZigTest };
    defer owner.ring.deinit();
    var kept = try Kept.init(testing.allocator);
    defer kept.deinit(testing.allocator);
    var files = try Files.init(testing.allocator, &owner.ring, 32, true, &kept);
    defer files.deinit(testing.allocator);
    if (!files.enabled) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(testing.io, "fixed", .{ .read = true });
    defer file.close(testing.io);
    kept.record(file.handle);
    try file.writePositionalAll(testing.io, "x", 0);
    var byte: [1]u8 = undefined;
    // The operations before the one that earns the file its slot go by its
    // number.
    for (1..Files.earned) |_| {
        var earlier: linux.io_uring_sqe = undefined;
        earlier.prep_read(file.handle, &byte, 0);
        files.use(&owner.ring, &earlier);
        try testing.expectEqual(file.handle, earlier.fd);
        try testing.expect(!files.contains(file.handle));
    }
    const sqe = try owner.ring.get_sqe();
    sqe.prep_read(file.handle, &byte, 0);
    sqe.user_data = 123;
    files.use(&owner.ring, sqe);
    try testing.expect(files.contains(file.handle));
    try testing.expect(sqe.flags & linux.IOSQE_FIXED_FILE != 0);
    files.remove(&owner, file.handle);
    try testing.expect(!files.contains(file.handle));
    try testing.expectEqual(file.handle, sqe.fd);
    try testing.expectEqual(@as(u8, 0), sqe.flags & linux.IOSQE_FIXED_FILE);
    _ = try owner.ring.submit();
    var cqes: [1]linux.io_uring_cqe = undefined;
    try testing.expectEqual(@as(u32, 1), try owner.ring.copy_cqes(&cqes, 1));
    try testing.expectEqual(@as(i32, 1), cqes[0].res);
    try testing.expectEqual(@as(u8, 'x'), byte[0]);
}

/// One task's close of a file two rings hold, made on the second ring while
/// the first ends its hold: it resumes on the first unless its close keeps it
/// where it began. The second ring's processor is kept busy until then, and
/// the home processor never runs, so no processor takes the task back.
const Migration = struct {
    const Scheduler = @import("Scheduler.zig");
    const Task = @import("scheduler/Task.zig");
    const native = @import("ext/native.zig");

    io: std.Io,
    dir: std.Io.Dir,
    first: *Scheduler.Processor,
    second: *Scheduler.Processor,
    started: std.atomic.Value(bool) = .init(false),
    closed: std.atomic.Value(bool) = .init(false),
    finished: std.atomic.Value(bool) = .init(false),
    /// What the second ring read from the file opened at the closed one's number.
    read: [8]u8 = undefined,
    read_len: usize = 0,
    reused: bool = false,
    held_after: bool = false,

    fn moveTo(target: *Scheduler.Processor) void {
        const Move = struct {
            after: Scheduler.After = .{ .run = moveOver },
            target: *Scheduler.Processor,
            fn moveOver(after: *Scheduler.After, task: *Task) void {
                const move: *@This() = @fieldParentPtr("after", after);
                task.processor_loop = &move.target.loop;
                move.target.pushRemote(task);
            }
        };
        var move: Move = .{ .target = target };
        if (Scheduler.processor() != target) Scheduler.park(&move.after);
    }

    /// Reads `file` on each ring until each holds it in a slot; past its end
    /// a read is an operation all the same.
    fn readOn(m: *Migration, file: std.Io.File, buffer: []u8) !void {
        moveTo(m.first);
        m.started.store(true, .release);
        for ([_]*Scheduler.Processor{ m.first, m.second }) |processor| {
            moveTo(processor);
            for (0..Files.earned) |_| _ = file.readStreaming(m.io, &.{buffer}) catch |err| switch (err) {
                error.EndOfStream => 0,
                else => |e| return e,
            };
        }
    }

    /// Holds the second processor until the closing task is queued back on
    /// it or has closed elsewhere: it spins without parking.
    fn hold(m: *Migration) void {
        while (!m.closed.load(.acquire) and m.second.remote.inbox.isEmpty()) std.atomic.spinLoopHint();
    }

    fn run(m: *Migration) !void {
        defer m.finished.store(true, .release);
        const task = Scheduler.current().?;
        var old = try m.dir.openFile(m.io, "old", .{});
        var old_open = true;
        defer if (old_open) old.close(m.io);
        var buffer: [5]u8 = undefined;
        task.pins += 1;
        try m.readOn(old, &buffer);
        try testing.expect(m.first.loop.backend.io_uring.files.contains(old.handle));
        try testing.expect(m.second.loop.backend.io_uring.files.contains(old.handle));
        var holder = try m.io.concurrent(hold, .{m});
        task.pins -= 1;
        const number = old.handle;
        old_open = false;
        old.close(m.io);
        m.closed.store(true, .release);
        holder.await(m.io);
        m.held_after = m.first.loop.backend.io_uring.files.contains(number) or m.second.loop.backend.io_uring.files.contains(number);
        task.pins += 1;
        defer task.pins -= 1;
        moveTo(m.second);
        const new = try m.dir.openFile(m.io, "new", .{});
        defer new.close(m.io);
        m.reused = new.handle == number;
        m.read_len = new.readStreaming(m.io, &.{&m.read}) catch |err| switch (err) {
            error.EndOfStream => 0,
            else => |e| return e,
        };
    }
};

test "a close removes the file from every ring that held it, whichever processor its aborts resume the task on, so a reused number reads its own file" {
    if (comptime builtin.target.os.tag != .linux) return error.SkipZigTest;
    const Runtime = @import("Runtime.zig");
    var runtime: Runtime = undefined;
    runtime.init(testing.allocator, .{ .backend = .io_uring, .workers = 2, .monitor = false, .max_tasks = 32, .stack_size = .fromRaw(256 << 10) }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => return err,
    };
    defer runtime.deinit();
    const io = runtime.io();
    const core = Migration.native.runtimeOf(io).?;
    if (!core.processors[1].loop.backend.io_uring.files.enabled) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "old", .data = "old.." });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "new", .data = "new.." });
    var m: Migration = .{ .io = io, .dir = tmp.dir, .first = &core.processors[1], .second = &core.processors[2] };
    var closing = try io.concurrent(Migration.run, .{&m});
    // The home processor runs the task until it moves to a worker; then the
    // home thread stays out of the runtime until it is done, so its
    // processor takes nothing from the workers.
    while (!m.started.load(.acquire)) try io.sleep(.fromMilliseconds(1), .awake);
    while (!m.finished.load(.acquire)) try testing.io.sleep(.fromMilliseconds(1), .awake);
    try closing.await(io);
    try testing.expect(m.reused);
    try testing.expectEqualStrings("new..", m.read[0..m.read_len]);
    try testing.expect(!m.held_after);
}

// A descriptor opened and closed outside the `Io`, as airlock's temps
// are (a raw `openat`, writes through the `Io`, a raw `close` for its
// EIO), then a second file opened outside it that gets the same number:
// the second's writes through the `Io` go to the second file.
test "a descriptor number another file reuses, opened and closed outside the Io, writes to its own file" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const Runtime = @import("Runtime.zig");
    var runtime: Runtime = undefined;
    runtime.init(testing.allocator, .{ .backend = .io_uring, .workers = 0, .max_tasks = 32 }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => return err,
    };
    defer runtime.deinit();
    const io = runtime.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const flags: linux.O = .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .CLOEXEC = true };
    const first_fd: linux.fd_t = @intCast(linux.openat(tmp.dir.handle, "first", flags, 0o600));
    try testing.expect(first_fd >= 0);
    const first: std.Io.File = .{ .handle = first_fd, .flags = .{ .nonblocking = false } };
    try first.writePositionalAll(io, "first", 0);
    _ = linux.close(first_fd);
    const second_fd: linux.fd_t = @intCast(linux.openat(tmp.dir.handle, "second", flags, 0o600));
    try testing.expect(second_fd >= 0);
    defer _ = linux.close(second_fd);
    // The kernel gives the lowest free number: the one just closed.
    if (second_fd != first_fd) return error.SkipZigTest;
    const second: std.Io.File = .{ .handle = second_fd, .flags = .{ .nonblocking = false } };
    try second.writePositionalAll(io, "second", 0);
    var buffer: [16]u8 = undefined;
    try testing.expectEqualStrings("first", try tmp.dir.readFile(testing.io, "first", &buffer));
    try testing.expectEqualStrings("second", try tmp.dir.readFile(testing.io, "second", &buffer));
}

test "a file earns a fixed-file slot by its operations, and its close lets go of the number" {
    if (comptime builtin.target.os.tag != .linux) return error.SkipZigTest;
    var r: Ring = undefined;
    try r.init();
    defer r.runtime.deinit();
    const core = &r.runtime.core;
    const ring = core.scheduler.processors[0].loop.backend.io_uring;
    if (!ring.features.fixed_files) return error.SkipZigTest;
    const io = r.runtime.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "kept", .{ .read = true });
    try testing.expect(core.kept.contains(file.handle));
    // A file written once, or a few times, costs no registration.
    for (1..Files.earned) |_| {
        try file.writePositionalAll(io, "kept", 0);
        try testing.expect(!ring.files.contains(file.handle));
    }
    try file.writePositionalAll(io, "kept", 0);
    try testing.expect(ring.files.contains(file.handle));
    const handle = file.handle;
    file.close(io);
    try testing.expect(!core.kept.contains(handle));
    try testing.expect(!ring.files.contains(handle));
    // The number's next file starts over.
    const next = try tmp.dir.createFile(io, "next", .{});
    defer next.close(io);
    if (next.handle != handle) return error.SkipZigTest;
    try next.writePositionalAll(io, "next", 0);
    try testing.expect(!ring.files.contains(handle));
}
