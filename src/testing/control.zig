//! Control messages as each system lays them out, written and read by a
//! test: reactor carries their bytes and knows only their numbers.
const builtin = @import("builtin");
const std = @import("std");
const reactor = @import("../reactor.zig");

const Kind = reactor.net.ControlKind;
const os = builtin.target.os.tag;

/// `cmsghdr`, whose length counts the header too: a long on Linux and
/// Windows, elsewhere 4 bytes.
const Header = extern struct { len: if (os == .linux or os == .windows) usize else u32, level: i32, type: i32 };

/// `CMSG_ALIGN`'s: Darwin's is 4 bytes.
const alignment = if (os.isDarwin()) 4 else @sizeOf(usize);
/// Where a payload starts, as `CMSG_DATA` has it.
const data_at = std.mem.alignForward(usize, @sizeOf(Header), alignment);

/// Room for a payload of `len` bytes, as `CMSG_SPACE` counts it.
pub fn space(len: usize) usize {
    return data_at + std.mem.alignForward(usize, len, alignment);
}

/// One control message at the start of `buffer`: its bytes.
pub fn put(buffer: []align(8) u8, kind: Kind, payload: []const u8) []const u8 {
    const whole = buffer[0..space(payload.len)];
    @memset(whole, 0);
    const header: Header = .{ .len = @intCast(data_at + payload.len), .level = kind.level, .type = kind.type };
    @memcpy(whole[0..@sizeOf(Header)], std.mem.asBytes(&header));
    @memcpy(whole[data_at..][0..payload.len], payload);
    return whole;
}

/// The payload of the first message of `kind` in `control`; null for none.
pub fn find(control: []const u8, kind: Kind) ?[]const u8 {
    var rest = control;
    while (rest.len >= @sizeOf(Header)) {
        const header = std.mem.bytesToValue(Header, rest[0..@sizeOf(Header)]);
        const len: usize = @intCast(header.len);
        if (len < data_at or len > rest.len) return null;
        if (header.level == kind.level and header.type == kind.type) return rest[data_at..len];
        rest = rest[@min(std.mem.alignForward(usize, len, alignment), rest.len)..];
    }
    return null;
}

/// The number in a payload that is a byte, a `u16` or a C int.
pub fn number(payload: []const u8) !u32 {
    return switch (payload.len) {
        1 => payload[0],
        2 => std.mem.bytesToValue(u16, payload[0..2]),
        4 => std.mem.bytesToValue(u32, payload[0..4]),
        else => error.NotANumber,
    };
}
