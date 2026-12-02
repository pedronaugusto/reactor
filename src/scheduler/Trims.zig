//! Idle stack trimming on each parked task's owning loop. One timer per
//! processor serves its candidates; quick reuse only unlinks a record.
const Trims = @This();
const std = @import("std");
const aegis = @import("aegis");
const Io = std.Io;
const Task = @import("Task.zig");
const Loop = @import("../Loop.zig");
const timers = @import("../backend/op.zig");
const Records = @import("Records.zig");
const shuttle = @import("shuttle");

/// How many stacks were trimmed, over the runtime's life.
pub const Count = aegis.units.Count(Trims, u64);

pub const Record = struct {
    task: ?*Task = null,
    bucket: *Bucket = undefined,
    next: ?*Record = null,
    prev: ?*Record = null,
    queued: bool = false,
    deadline: Io.Timestamp = .zero,
    keep_from: usize = 0,
};
pub const Bucket = struct {
    op: Loop.Op = .{ .backend = .{ .kind = .{ .timer = .{ .raw = .zero, .clock = .awake } } } },
    completion: Loop.Completion = .{ .run = fired },
    loop: ?*Loop = null,
    head: ?*Record = null,
    tail: ?*Record = null,
    armed: bool = false,
    records: *Records = undefined,
    counter: *aegis.Atomic(Count) = undefined,
    /// The stacks, which a task names by its number.
    pool: *const shuttle.Pool = undefined,

    fn schedule(bucket: *Bucket) void {
        if (bucket.armed) return;
        const first = bucket.head orelse return;
        bucket.op.backend.kind = .{ .timer = .{ .raw = first.deadline, .clock = .awake } };
        bucket.op.completion = &bucket.completion;
        // A refused timer leaves the bucket unarmed: the next insert retries.
        bucket.armed = if (bucket.loop.?.submit(&bucket.op)) |_| true else |err| switch (err) {
            error.QueueFull, error.SystemResources, error.Unexpected => false,
        };
    }
};
records: []Record,
buckets: []Bucket,

pub fn init(gpa: std.mem.Allocator, count: u32, processors: u16) std.mem.Allocator.Error!Trims {
    const records = try gpa.alloc(Record, count);
    errdefer gpa.free(records);
    const buckets = try gpa.alloc(Bucket, processors);
    for (records) |*record| record.* = .{};
    for (buckets) |*bucket| bucket.* = .{};
    return .{ .records = records, .buckets = buckets };
}
pub fn deinit(trims: *Trims, gpa: std.mem.Allocator) void {
    for (trims.records) |*record| aegis.assert.invariant(record.task == null, "record.task == null");
    // Each processor's timer was stopped by the thread that held it (`stop`).
    for (trims.buckets) |*bucket| {
        aegis.assert.invariant(bucket.head == null, "bucket.head == null");
        aegis.assert.invariant(!bucket.armed, "!bucket.armed");
    }
    gpa.free(trims.buckets);
    gpa.free(trims.records);
    trims.* = undefined;
}

/// At stop, on the thread that holds `processor`, which owns its loop: the
/// shared timer, which can outlast its last candidate by up to a second, is
/// canceled there, while the loop is alive. A canceled timer trims nothing.
pub fn stop(trims: *Trims, processor: u16) void {
    const bucket = &trims.buckets[processor];
    aegis.assert.invariant(bucket.head == null, "bucket.head == null");
    if (bucket.armed) bucket.loop.?.cancel(&bucket.op);
    aegis.assert.invariant(!bucket.armed, "!bucket.armed");
}

/// Off-stack before publishing the wake hook: retain the task on its loop
/// and append in monotonic deadline order. Timer submission is best effort.
pub fn arm(trims: *Trims, loop: *Loop, processor: u16, task: *Task, records: *Records, pool: *const shuttle.Pool, counter: *aegis.Atomic(Count), sp: usize) void {
    const record = &trims.records[task.stack.?.raw()];
    const bucket = &trims.buckets[processor];
    aegis.assert.invariant(record.task == null, "record.task == null");
    bucket.loop = loop;
    bucket.records = records;
    bucket.pool = pool;
    bucket.counter = counter;
    record.* = .{
        .task = task,
        .bucket = bucket,
        .prev = bucket.tail,
        .queued = true,
        .deadline = loop.clock.now(.awake).addDuration(.fromSeconds(1)),
        .keep_from = sp -| 256,
    };
    if (bucket.tail) |tail| tail.next = record else bucket.head = record;
    bucket.tail = record;
    task.pins += 1;
    task.execution.trim_pending = true;
    bucket.schedule();
}

/// Before resume on the pinned loop: remove its candidate and release the
/// pin. The shared timer remains armed for its original deadline.
pub fn beforeRun(trims: *Trims, loop: *Loop, task: *Task) void {
    const record = &trims.records[task.stack.?.raw()];
    aegis.assert.invariant(record.task == task, "record.task == task");
    aegis.assert.invariant(record.bucket.loop == loop, "record.bucket.loop == loop");
    if (record.queued) unlink(record);
    record.task = null;
    task.pins -= 1;
    task.execution.trim_pending = false;
}

fn unlink(record: *Record) void {
    const bucket = record.bucket;
    if (record.prev) |prev| prev.next = record.next else bucket.head = record.next;
    if (record.next) |next| next.prev = record.prev else bucket.tail = record.prev;
    record.next = null;
    record.prev = null;
    record.queued = false;
}

fn fired(c: *Loop.Completion, loop: *Loop, op: *Loop.Op) void {
    const bucket: *Bucket = @alignCast(@fieldParentPtr("completion", c)); // safe: the init-reserved bucket owns this timer
    bucket.armed = false;
    // A canceled trim timer trims nothing; the next insert arms it.
    if (!timers.expired(op.backend.result.timer)) return;
    const now = loop.clock.now(.awake);
    while (bucket.head) |record| {
        if (record.deadline.nanoseconds > now.nanoseconds) break;
        unlink(record);
        const task = record.task.?;
        bucket.pool.stackOf(task.stack.?.raw()).discard(record.keep_from);
        bucket.records.trimmed(task, task.stack_top - record.keep_from);
        _ = bucket.counter.fetchAddWrapping(.fromRaw(1), .monotonic);
        // The pin survives trimming until resume: foreign wakes still
        // route here, and no other processor reuses this record.
    }
    bucket.schedule();
}
