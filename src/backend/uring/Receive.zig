//! One receive into a buffer the kernel picks, from a group it holds, once
//! the bytes are there: a request its caller waits for in its own frame, so
//! a socket nobody is receiving on takes no buffer, and nothing of it is the
//! kernel's once the wait is over. Not multishot: such a request goes on
//! filling buffers while its reader is busy, as many as the peer sends for,
//! and a cancel comes after the kernel has taken them.
const Receive = @This();
const std = @import("std");
const linux = std.os.linux;
const BufferRing = @import("../../sys/BufferRing.zig");
const receive = @import("../../sys/receive.zig");
const op = @import("../op.zig");

/// What the operation names; the record it is in is found from it.
raw: op.UringRequest,
group: BufferRing.Id,
/// The most it takes: the length of a group's buffer.
length: u32,

pub fn init(socket: linux.fd_t, group: BufferRing.Id, length: u32) Receive {
    return .{ .raw = .{ .prepare = prepare, .descriptor = socket }, .group = group, .length = length };
}

fn prepare(raw: *op.UringRequest, sqe: *linux.io_uring_sqe) void {
    const r: *Receive = @fieldParentPtr("raw", raw);
    sqe.prep_recv(raw.descriptor.?, &.{}, 0);
    // Named, as a length of zero is a whole buffer only from Linux 6.0 on.
    sqe.len = r.length;
    sqe.flags |= linux.IOSQE_BUFFER_SELECT;
    sqe.buf_index = r.group.raw(); // c-os-boundary: the submission entry names the group
}

/// The place in its group of the buffer a completion took, the caller's to
/// give back; null when it took none.
pub fn picked(cqe: linux.io_uring_cqe) ?u32 {
    if (cqe.flags & linux.IORING_CQE_F_BUFFER == 0) return null;
    return @as(u16, @truncate(cqe.flags >> 16));
}

/// The bytes a completion says came, 0 at the end of the stream, or why none
/// did.
pub fn came(cqe: linux.io_uring_cqe) receive.Error!usize {
    return switch (cqe.err()) {
        .SUCCESS => @intCast(cqe.res),
        // Canceled though nobody here asked, or not open by then: closed.
        .CANCELED, .BADF => error.SocketUnconnected,
        else => |e| receive.failed(e),
    };
}
