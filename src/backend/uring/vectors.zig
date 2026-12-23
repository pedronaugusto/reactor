//! The pieces of a read or a write as the kernel takes them, and a
//! positional request of several of them in one submission entry.
const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;

const op = @import("../op.zig");

/// The non-empty buffers of a read, at most the iovec array's length.
pub fn gather(iovecs: []posix.iovec, data: []const []u8) usize {
    var n: usize = 0;
    for (data) |d| {
        if (n == iovecs.len) break;
        if (d.len == 0) continue;
        iovecs[n] = .{ .base = d.ptr, .len = d.len };
        n += 1;
    }
    return n;
}

/// A write's buffers as `Threaded` lays them out: the header, the data,
/// and the splat (a one-byte pattern expanded through `splat_buffer`).
pub fn scatter(iovecs: []posix.iovec, splat_buffer: []u8, header: []const u8, data: []const []const u8, splat: usize) usize {
    var n: usize = 0;
    const add = struct {
        fn f(v: []posix.iovec, count: *usize, bytes: []const u8) void {
            if (bytes.len == 0 or count.* == v.len) return;
            v[count.*] = .{ .base = @constCast(bytes.ptr), .len = bytes.len };
            count.* += 1;
        }
    }.f;
    add(iovecs, &n, header);
    if (data.len == 0) return n;
    for (data[0 .. data.len - 1]) |d| add(iovecs, &n, d);
    const pattern = data[data.len - 1];
    switch (splat) {
        0 => {},
        1 => add(iovecs, &n, pattern),
        else => if (pattern.len == 1) {
            const len = @min(splat, splat_buffer.len);
            @memset(splat_buffer[0..len], pattern[0]);
            var remaining = splat;
            while (remaining > 0 and n < iovecs.len) {
                const chunk = @min(remaining, len);
                add(iovecs, &n, splat_buffer[0..chunk]);
                remaining -= chunk;
            }
        } else for (0..@min(splat, iovecs.len)) |_| add(iovecs, &n, pattern),
    }
    return n;
}

/// A positional read into, or write of, several pieces: one entry where
/// `read_at` and `write_at` would take one each. The request and the pieces
/// are its caller's, in place until its completion.
pub const Positional = struct {
    /// What the operation names; the record it is in is found from it.
    raw: op.UringRequest,
    way: Way,
    pieces: []const posix.iovec,
    offset: u64,

    pub const Way = enum { read, write };

    pub fn init(way: Way, file: linux.fd_t, pieces: []const posix.iovec, offset: u64) Positional {
        return .{ .raw = .{ .prepare = prepare, .descriptor = file }, .way = way, .pieces = pieces, .offset = offset };
    }

    fn prepare(raw: *op.UringRequest, sqe: *linux.io_uring_sqe) void {
        const p: *Positional = @fieldParentPtr("raw", raw);
        const opcode: linux.IORING_OP = switch (p.way) {
            .read => .READV,
            .write => .WRITEV,
        };
        sqe.prep_rw(opcode, raw.descriptor.?, @intFromPtr(p.pieces.ptr), p.pieces.len, p.offset); // safe: the kernel reads the pieces, which outlive the request
    }
};

test "a splat of one byte fills every piece left, and a write of a header alone is one" {
    var iovecs: [4]posix.iovec = undefined;
    var filled: [16]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 4), scatter(&iovecs, &filled, "head", &.{"x"}, 1000));
    try std.testing.expectEqual(@as(usize, 4), iovecs[0].len);
    for (iovecs[1..]) |piece| try std.testing.expectEqualStrings("xxxxxxxxxxxxxxxx", piece.base[0..piece.len]);
    try std.testing.expectEqual(@as(usize, 2), scatter(&iovecs, &filled, "", &.{"x"}, 20));
    try std.testing.expectEqual(@as(usize, 20), iovecs[0].len + iovecs[1].len);
    try std.testing.expectEqual(@as(usize, 1), scatter(&iovecs, &filled, "head", &.{}, 0));
    try std.testing.expectEqual(@as(usize, 0), scatter(&iovecs, &filled, "", &.{""}, 1));
}
