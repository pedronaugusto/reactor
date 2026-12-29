//! A bounded per-ring regular-file cache. Registering sockets or pipes can
//! defer EOF until unrelated requests release a retired resource node.
//! Entries are published for close
//! routing; only the ring's owner updates the kernel table. Only a
//! descriptor its owner keeps (`Kept`) gets a slot: a slot stands for the
//! file it was made with, and only the owner sees when that file's number
//! goes to another.
//!
//! A slot costs three system calls (what the file is, its registration, its
//! removal) and saves each operation the kernel's look at the descriptor,
//! so a file gets one at its `earned`th operation on the ring: one written
//! once and closed is used by its number.
const Files = @This();
const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const Kept = @import("Kept.zig");
const descriptors = @import("descriptors.zig");
const Descriptor = descriptors.Descriptor;

/// How many operations on a ring earn a file its slot there.
pub const earned = 8;

/// How many more before one that could not have a slot is tried again: by
/// then its number may be another file's, closed on another ring.
const retry = 4096;

/// What the ring's owner has seen of a descriptor that has no slot.
const Seen = struct {
    fd: linux.fd_t = -1,
    /// The operations left until it is tried for a slot.
    left: u32 = earned,
};

/// The files the kernel holds for this ring, each in the slot of its index.
slots: []descriptors.Cell,
/// The files on their way to a slot, each where its number falls: one that
/// falls on another's place starts over.
seen: []Seen,
enabled: bool,
/// The descriptors a slot may be made for; none without it.
kept: ?*const Kept,

pub fn init(gpa: Allocator, ring: *linux.IoUring, count: u32, wanted: bool, kept: ?*const Kept) Allocator.Error!Files {
    const slots = try gpa.alloc(descriptors.Cell, count);
    errdefer gpa.free(slots);
    const seen = try gpa.alloc(Seen, count);
    @memset(seen, .{});
    for (slots) |*slot| slot.* = .init(.empty);
    var enabled = wanted;
    if (wanted) ring.register_files_sparse(count) catch {
        enabled = false;
    };
    return .{ .slots = slots, .seen = seen, .enabled = enabled and kept != null, .kept = kept };
}

pub fn deinit(f: *Files, gpa: Allocator) void {
    gpa.free(f.seen);
    gpa.free(f.slots);
    f.* = undefined;
}

/// Whether the ring holds `fd` in a slot, which a close elsewhere must take
/// down; from any thread.
pub fn contains(f: *const Files, fd: linux.fd_t) bool {
    const start = @as(u32, @bitCast(fd)) % f.slots.len;
    for (0..@min(8, f.slots.len)) |offset| {
        const found = f.slots[(start + offset) % f.slots.len].load(.acquire);
        if (found == .empty) return false;
        if (found == Descriptor.of(fd)) return true;
    }
    return false;
}

/// An operation on `sqe`'s descriptor: by its slot once it has earned one.
/// Full or unsupported tables use the ordinary descriptor.
pub fn use(f: *Files, ring: *linux.IoUring, sqe: *linux.io_uring_sqe) void {
    if (!f.enabled or sqe.fd < 0) return;
    if (!f.kept.?.contains(sqe.fd)) return;
    const fd = sqe.fd;
    var vacant: ?u32 = null;
    const start = @as(u32, @bitCast(fd)) % f.slots.len;
    for (0..@min(8, f.slots.len)) |offset| {
        const i: u32 = @intCast((start + offset) % f.slots.len);
        const found = f.slots[i].load(.monotonic);
        if (found == Descriptor.of(fd)) return fix(sqe, i);
        if (!found.named() and vacant == null) vacant = i;
        if (found == .empty) break;
    }
    const seen = f.seenOf(fd);
    if (seen.fd != fd) seen.* = .{ .fd = fd };
    seen.left -= 1;
    if (seen.left > 0) return;
    // No regular file, no room, or one the kernel refuses: by its number.
    seen.left = retry;
    const index = vacant orelse return;
    if (!regular(fd)) return;
    const registered = if (ring.register_files_update(index, &.{fd})) |_| true else |err| switch (err) {
        // One the kernel refuses goes by its number, as a file with no room
        // does; the operation itself says what is wrong with the file.
        error.FileDescriptorInvalid,
        error.FilesAlreadyRegistered,
        error.FilesEmpty,
        error.UserFdQuotaExceeded,
        error.SystemResources,
        error.RingShuttingDownOrAlreadyRegisteringFiles,
        error.Unexpected,
        => false,
    };
    if (!registered) return;
    seen.* = .{};
    f.slots[index].store(.of(fd), .release);
    fix(sqe, index);
}

/// `sqe` names its file by slot `index`.
fn fix(sqe: *linux.io_uring_sqe, index: u32) void {
    sqe.fd = @intCast(index);
    sqe.flags |= linux.IOSQE_FIXED_FILE;
}

fn seenOf(f: *Files, fd: linux.fd_t) *Seen {
    return &f.seen[@as(u32, @bitCast(fd)) % f.seen.len];
}

/// Accepted requests retain their file references. Unsubmitted requests
/// revert to the ordinary descriptor before its slot is removed; only
/// this thread publishes submissions. SQPOLL first acquires published requests.
pub fn remove(f: *Files, u: anytype, fd: linux.fd_t) void {
    // The number's next file starts over. One closed on another ring leaves
    // its count here, and the next file of the number earns its slot sooner.
    const seen = f.seenOf(fd);
    if (seen.fd == fd) seen.* = .{};
    const start = @as(u32, @bitCast(fd)) % f.slots.len;
    for (0..@min(8, f.slots.len)) |offset| {
        const i = (start + offset) % f.slots.len;
        const slot = &f.slots[i];
        const found = slot.load(.monotonic);
        if (found == .empty) return;
        if (found != Descriptor.of(fd)) continue;
        u.consumePublished();
        var head = @atomicLoad(u32, u.ring.sq.head, .acquire);
        while (head != u.ring.sq.sqe_tail) : (head +%= 1) {
            const sqe = &u.ring.sq.sqes[head & u.ring.sq.mask];
            if (sqe.flags & linux.IOSQE_FIXED_FILE == 0 or sqe.fd != i) continue;
            sqe.fd = fd;
            sqe.flags &= ~@as(u8, linux.IOSQE_FIXED_FILE);
        }
        u.ring.register_files_update(@intCast(i), &.{-1}) catch |err| std.debug.panic("reactor: removing a fixed file failed: {t}", .{err});
        slot.store(.tombstone, .release);
        return;
    }
}

fn regular(fd: linux.fd_t) bool {
    var stat: linux.Statx = undefined;
    while (true) switch (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &stat))) {
        .SUCCESS => return linux.S.ISREG(stat.mode),
        .INTR => continue,
        else => return false,
    };
}
