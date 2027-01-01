//! The machine's network interfaces and their addresses, as the system has
//! them now: rtnetlink's two lists on Linux, `getifaddrs` on Darwin and the
//! BSDs, `GetAdaptersAddresses` on Windows.
const builtin = @import("builtin");
const std = @import("std");
const net = std.Io.net;
const windows = std.os.windows;
const linux = std.os.linux;
const Allocator = std.mem.Allocator;

const os = builtin.target.os.tag;

/// Why the system gave no list.
pub const Error = error{ OutOfMemory, SystemResources, AccessDenied, Unsupported, Unexpected };

/// The interfaces of one moment, in the system's order. `deinit` with the
/// allocator that made it.
pub const Interfaces = struct {
    items: []const Interface,
    memory: std.heap.ArenaAllocator.State,

    pub fn deinit(all: *Interfaces, gpa: Allocator) void {
        var arena = all.memory.promote(gpa);
        arena.deinit();
        all.* = undefined;
    }
};

pub const Interface = struct {
    /// As `std.Io.net` and `joinGroup` name it.
    interface: net.Interface,
    /// `eth0`, `en0`; on Windows the name its settings show, in WTF-8.
    name: []const u8,
    /// Turned on by whoever runs the machine. Windows does not tell this from `running`.
    up: bool,
    /// Able to carry traffic: a cable in, a network joined.
    running: bool,
    loopback: bool,
    /// One other end and no network of its own: a tunnel, a dial-up line.
    point_to_point: bool,
    multicast: bool,
    /// Its hardware address, six bytes on Ethernet and Wi-Fi; empty where it has none.
    hardware: []const u8,
    addresses: []const Address,
};

pub const Address = struct {
    /// The port is 0. An IPv6 address of the link alone (`fe80::/10`) names its interface, as a connect to it needs.
    address: net.IpAddress,
    /// How many of its first bits are the network's.
    prefix: u8,
};

/// The interfaces now, in memory of `gpa`'s.
pub fn list(gpa: Allocator) Error!Interfaces {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    var found: Found = .{ .arena = arena.allocator() };
    switch (os) {
        .linux => try netlink(gpa, &found),
        .windows => try adapters(gpa, &found),
        .freebsd, .netbsd, .openbsd, .dragonfly => try ifaddrs(&found),
        else => if (comptime os.isDarwin()) try ifaddrs(&found) else return error.Unsupported,
    }
    const items = try found.finish();
    return .{ .items = items, .memory = arena.state };
}

/// The list as it is put together.
const Found = struct {
    arena: Allocator,
    drafts: std.ArrayList(Draft) = .empty,
    /// The kernel said the list changed while it gave it.
    interrupted: bool = false,

    const Draft = struct {
        index: u32 = 0,
        name: []const u8,
        flags: Flags = .{},
        hardware: []const u8 = "",
        addresses: std.ArrayList(Address) = .empty,
    };

    const Flags = struct { up: bool = false, running: bool = false, loopback: bool = false, point_to_point: bool = false, multicast: bool = false };

    /// The interface of that name, a new one where there is none yet.
    fn named(f: *Found, name: []const u8) error{OutOfMemory}!*Draft {
        for (f.drafts.items) |*draft| if (std.mem.eql(u8, draft.name, name)) return draft;
        const draft = try f.drafts.addOne(f.arena);
        draft.* = .{ .name = try f.arena.dupe(u8, name) };
        return draft;
    }

    fn numbered(f: *Found, index: u32) ?*Draft {
        for (f.drafts.items) |*draft| if (draft.index == index) return draft;
        return null;
    }

    /// `bytes` is an IPv4 or an IPv6 address, by its length.
    fn address(f: *Found, draft: *Draft, bytes: []const u8, prefix: u8) error{OutOfMemory}!void {
        const at: net.IpAddress = switch (bytes.len) {
            4 => .{ .ip4 = .{ .bytes = bytes[0..4].*, .port = 0 } },
            16 => .{ .ip6 = .{ .bytes = bytes[0..16].*, .port = 0, .interface = if (ofLink(bytes)) .{ .index = draft.index } else .none } },
            else => return,
        };
        try draft.addresses.append(f.arena, .{ .address = at, .prefix = prefix });
    }

    fn finish(f: *Found) error{OutOfMemory}![]const Interface {
        const items = try f.arena.alloc(Interface, f.drafts.items.len);
        for (items, f.drafts.items) |*item, *draft| item.* = .{
            .interface = .{ .index = draft.index },
            .name = draft.name,
            .up = draft.flags.up,
            .running = draft.flags.running,
            .loopback = draft.flags.loopback,
            .point_to_point = draft.flags.point_to_point,
            .multicast = draft.flags.multicast,
            .hardware = draft.hardware,
            .addresses = draft.addresses.items,
        };
        return items;
    }
};

/// Whether an IPv6 address holds on its link alone.
fn ofLink(bytes: []const u8) bool {
    return bytes[0] == 0xfe and bytes[1] & 0xc0 == 0x80;
}

/// The flags every Unix gives an interface by one number, and multicast's, which differs.
fn unixFlags(flags: u32) Found.Flags {
    const multicast: u32 = if (os == .linux) 0x1000 else 0x8000;
    return .{ .up = flags & 0x1 != 0, .loopback = flags & 0x8 != 0, .point_to_point = flags & 0x10 != 0, .running = flags & 0x40 != 0, .multicast = flags & multicast != 0 };
}

// Linux.

/// The parts of rtnetlink's answers read here, by the kernel's numbers.
const rtnetlink = struct {
    const Header = extern struct { len: u32, kind: u16, flags: u16, seq: u32, port: u32 };
    const Link = extern struct { family: u8 = 0, gap: u8 = 0, hardware: u16 = 0, index: u32 = 0, flags: u32 = 0, change: u32 = 0 };
    const Addressed = extern struct { family: u8, prefix: u8, flags: u8, scope: u8, index: u32 };
    const failed = 2;
    const done = 3;
    const new_link = 16;
    const get_link = 18;
    const new_address = 20;
    const get_address = 22;
    /// The interfaces changed while they were listed.
    const interrupted = 0x10;

    const Attributes = struct {
        bytes: []const u8,

        const Attribute = struct { kind: u16, value: []const u8 };

        fn next(a: *Attributes) ?Attribute {
            if (a.bytes.len < 4) return null;
            const len = std.mem.readInt(u16, a.bytes[0..2], builtin.target.cpu.arch.endian());
            if (len < 4 or len > a.bytes.len) return null;
            const found: Attribute = .{ .kind = std.mem.readInt(u16, a.bytes[2..4], builtin.target.cpu.arch.endian()) & 0x3fff, .value = a.bytes[4..len] };
            a.bytes = a.bytes[@min(std.mem.alignForward(usize, len, 4), a.bytes.len)..];
            return found;
        }
    };
};

const Answer = enum { more, done, interrupted };

/// One datagram of a list's answer, `seq` its request's. Messages of no
/// concern, or of a kernel's to come, are passed over. A list the kernel
/// changed is read to its end too: until then it answers no other request.
fn read(found: *Found, datagram: []const u8, seq: u32) (error{OutOfMemory} || Refusal)!Answer {
    var rest = datagram;
    while (rest.len >= @sizeOf(rtnetlink.Header)) {
        const header = std.mem.bytesToValue(rtnetlink.Header, rest[0..@sizeOf(rtnetlink.Header)]);
        if (header.len < @sizeOf(rtnetlink.Header) or header.len > rest.len) return error.Unexpected;
        const body = rest[@sizeOf(rtnetlink.Header)..header.len];
        rest = rest[@min(std.mem.alignForward(usize, header.len, 4), rest.len)..];
        if (header.seq != seq) continue;
        if (header.flags & rtnetlink.interrupted != 0) found.interrupted = true;
        switch (header.kind) {
            rtnetlink.done => {
                // The list's own result: below zero the kernel gave it up part of the way.
                const code = if (body.len < 4) 0 else std.mem.bytesToValue(i32, body[0..4]);
                if (code < 0) return refusal(code);
                return if (found.interrupted) .interrupted else .done;
            },
            rtnetlink.failed => return refusal(if (body.len < 4) 0 else std.mem.bytesToValue(i32, body[0..4])),
            rtnetlink.new_link => try readLink(found, body),
            rtnetlink.new_address => try readAddress(found, body),
            else => {},
        }
    }
    return .more;
}

const Refusal = error{ SystemResources, AccessDenied, Unexpected };

/// A kernel's refusal, an errno below zero. Android's gives an application no list of its own.
fn refusal(code: i32) Refusal {
    return switch (code) {
        -1, -13 => error.AccessDenied,
        -12, -105 => error.SystemResources,
        else => error.Unexpected,
    };
}

fn readLink(found: *Found, body: []const u8) error{OutOfMemory}!void {
    if (body.len < @sizeOf(rtnetlink.Link)) return;
    const link = std.mem.bytesToValue(rtnetlink.Link, body[0..@sizeOf(rtnetlink.Link)]);
    var name: []const u8 = "";
    var hardware: []const u8 = "";
    var attributes: rtnetlink.Attributes = .{ .bytes = body[@sizeOf(rtnetlink.Link)..] };
    while (attributes.next()) |attribute| switch (attribute.kind) {
        1 => hardware = attribute.value, // IFLA_ADDRESS
        3 => name = std.mem.sliceTo(attribute.value, 0), // IFLA_IFNAME
        else => {},
    };
    if (name.len == 0) return;
    const draft = try found.named(name);
    draft.index = link.index;
    draft.flags = unixFlags(link.flags);
    draft.hardware = try found.arena.dupe(u8, if (std.mem.allEqual(u8, hardware, 0)) "" else hardware);
}

fn readAddress(found: *Found, body: []const u8) error{OutOfMemory}!void {
    if (body.len < @sizeOf(rtnetlink.Addressed)) return;
    const at = std.mem.bytesToValue(rtnetlink.Addressed, body[0..@sizeOf(rtnetlink.Addressed)]);
    // An interface made between the two lists is not in the first.
    const draft = found.numbered(at.index) orelse return;
    var own: ?[]const u8 = null;
    var attributes: rtnetlink.Attributes = .{ .bytes = body[@sizeOf(rtnetlink.Addressed)..] };
    while (attributes.next()) |attribute| switch (attribute.kind) {
        // IFA_ADDRESS, the other end's on a line of two ends, where IFA_LOCAL is its own.
        1 => own = own orelse attribute.value,
        2 => own = attribute.value,
        else => {},
    };
    try found.address(draft, own orelse return, at.prefix);
}

fn netlink(gpa: Allocator, found: *Found) Error!void {
    // The kernel fills at most this much of one datagram.
    const buffer = try gpa.alloc(u8, 32 << 10);
    defer gpa.free(buffer);
    const opened = linux.socket(linux.AF.NETLINK, linux.SOCK.RAW | linux.SOCK.CLOEXEC, linux.NETLINK.ROUTE);
    const fd: i32 = switch (std.posix.errno(opened)) {
        .SUCCESS => @intCast(opened),
        else => |e| return refusal(-@as(i32, @backingInt(e))),
    };
    defer _ = linux.close(fd);
    var seq: u32 = 0;
    changed: while (true) {
        found.drafts = .empty;
        found.interrupted = false;
        for ([_]u16{ rtnetlink.get_link, rtnetlink.get_address }) |kind| {
            seq += 1;
            try ask(fd, kind, seq);
            while (true) switch (try read(found, try receive(fd, buffer), seq)) {
                .more => {},
                .done => break,
                .interrupted => continue :changed,
            };
        }
        return;
    }
}

/// Asks for a whole list. What is left of an earlier one's answer is told apart by `seq`.
fn ask(fd: i32, kind: u16, seq: u32) Error!void {
    const Request = extern struct { header: rtnetlink.Header, link: rtnetlink.Link = .{} };
    // NLM_F_REQUEST and NLM_F_DUMP.
    const request: Request = .{ .header = .{ .len = @sizeOf(Request), .kind = kind, .flags = 0x301, .seq = seq, .port = 0 } };
    const kernel: linux.sockaddr.nl = .{ .pid = 0, .groups = 0 };
    while (true) switch (std.posix.errno(linux.sendto(fd, std.mem.asBytes(&request), @sizeOf(Request), 0, @ptrCast(&kernel), @sizeOf(linux.sockaddr.nl)))) { // safe: sendto reads an address of the family it begins with
        .SUCCESS => return,
        .INTR => {},
        else => |e| return refusal(-@as(i32, @backingInt(e))),
    };
}

/// The kernel's next datagram: its answer is ready when `ask` returns, so none is waited for.
fn receive(fd: i32, buffer: []u8) Error![]const u8 {
    while (true) {
        var from: linux.sockaddr.nl = .{ .pid = 0, .groups = 0 };
        var from_len: linux.socklen_t = @sizeOf(linux.sockaddr.nl);
        const got = linux.recvfrom(fd, buffer.ptr, buffer.len, linux.MSG.TRUNC, @ptrCast(&from), &from_len); // safe: recvfrom writes an address of the socket's own family there
        switch (std.posix.errno(got)) {
            .SUCCESS => {},
            .INTR => continue,
            else => |e| return refusal(-@as(i32, @backingInt(e))),
        }
        // Any process may send here; the kernel's port is 0.
        if (from.pid != 0) continue;
        if (got > buffer.len) return error.Unexpected;
        return buffer[0..got];
    }
}

// Darwin and the BSDs.

const bsd = struct {
    const Entry = extern struct {
        next: ?*Entry,
        name: [*:0]const u8,
        flags: c_uint,
        address: ?*const Named,
        mask: ?*const Named,
        // The other end or the broadcast address, and more; the C library allocates it.
    };

    /// The start of every socket address: its length and family.
    const Named = extern struct { len: u8, family: u8 };

    /// `AF_LINK`'s: the interface's number, and after its name its hardware address.
    const Link = extern struct { len: u8, family: u8, index: u16 align(1), kind: u8, name_len: u8, address_len: u8, selector_len: u8 };
    const af_link = 18;

    extern "c" fn getifaddrs(first: *?*Entry) c_int;
    extern "c" fn freeifaddrs(first: ?*Entry) void;
};

fn ifaddrs(found: *Found) Error!void {
    var first: ?*bsd.Entry = null;
    if (bsd.getifaddrs(&first) != 0) return switch (std.posix.errno(@as(c_int, -1))) {
        .NOMEM, .NOBUFS, .MFILE, .NFILE => error.SystemResources,
        .ACCES, .PERM => error.AccessDenied,
        else => error.Unexpected,
    };
    defer bsd.freeifaddrs(first);
    // An address needs its interface's number, which the interface's own entry has.
    var at = first;
    while (at) |entry| : (at = entry.next) {
        const draft = try found.named(std.mem.span(entry.name));
        draft.flags = unixFlags(entry.flags);
        const address = whole(entry.address orelse continue);
        if (address.len > 1 and address[1] == bsd.af_link) try readBsdLink(found, draft, address);
    }
    at = first;
    while (at) |entry| : (at = entry.next) {
        const address = whole(entry.address orelse continue);
        if (address.len < 2) continue;
        const draft = try found.named(std.mem.span(entry.name));
        const start: usize, const len: usize = switch (address[1]) {
            std.posix.AF.INET => .{ 4, 4 },
            std.posix.AF.INET6 => .{ 8, 16 },
            else => continue,
        };
        if (address.len < start + len) continue;
        var bytes: [16]u8 = undefined;
        @memcpy(bytes[0..len], address[start..][0..len]);
        if (len == 16) bytes = unscoped(bytes);
        try found.address(draft, bytes[0..len], if (entry.mask) |mask| maskPrefix(whole(mask), start, len) else @intCast(8 * len));
    }
}

/// An IPv6 address without the interface: the BSDs' kernels keep a link
/// address's in its second pair of bytes, and some of their C libraries leave
/// it there.
fn unscoped(bytes: [16]u8) [16]u8 {
    var plain = bytes;
    if (ofLink(&plain)) @memset(plain[2..4], 0);
    return plain;
}

test "a link address loses the interface a BSD's kernel keeps in it, and no other address a byte" {
    const kept = [_]u8{ 0xfe, 0x80, 0, 4 } ++ @as([11]u8, @splat(0)) ++ [_]u8{1};
    try testing.expectEqual([_]u8{ 0xfe, 0x80 } ++ @as([13]u8, @splat(0)) ++ [_]u8{1}, unscoped(kept));
    const wide = [_]u8{ 0x20, 0x01, 0x0d, 0xb8 } ++ @as([11]u8, @splat(0)) ++ [_]u8{1};
    try testing.expectEqual(wide, unscoped(wide));
}

fn whole(address: *const bsd.Named) []const u8 {
    return @as([*]const u8, @ptrCast(address))[0..address.len]; // safe: a socket address is as long as its first byte says
}

fn readBsdLink(found: *Found, draft: *Found.Draft, address: []const u8) error{OutOfMemory}!void {
    if (address.len < @sizeOf(bsd.Link)) return;
    const link = std.mem.bytesToValue(bsd.Link, address[0..@sizeOf(bsd.Link)]);
    draft.index = link.index;
    const start = @sizeOf(bsd.Link) + @as(usize, link.name_len);
    if (address.len < start + link.address_len) return;
    const hardware = address[start..][0..link.address_len];
    draft.hardware = try found.arena.dupe(u8, if (std.mem.allEqual(u8, hardware, 0)) "" else hardware);
}

/// The ones a mask begins with. The kernel cuts a mask after its last byte that is not zero.
fn maskPrefix(mask: []const u8, start: usize, len: usize) u8 {
    var ones: u8 = 0;
    for (mask[@min(start, mask.len)..@min(start + len, mask.len)]) |byte| {
        const here = @clz(~byte);
        ones += here;
        if (here != 8) break;
    }
    return ones;
}

// Windows.

const iphlpapi = struct {
    const Adapter = extern struct {
        len: u32 align(8),
        index: u32,
        next: ?*Adapter,
        id: ?[*:0]const u8,
        first_unicast: ?*Unicast,
        first_anycast: ?*anyopaque,
        first_multicast: ?*anyopaque,
        first_dns_server: ?*anyopaque,
        dns_suffix: ?[*:0]const u16,
        description: ?[*:0]const u16,
        name: ?[*:0]const u16,
        hardware: [8]u8,
        hardware_len: u32,
        flags: u32,
        mtu: u32,
        kind: u32,
        status: i32,
        index6: u32,
        // And more, not read.
    };
    const Unicast = extern struct {
        len: u32 align(8),
        flags: u32,
        next: ?*Unicast,
        address: SocketAddress,
        prefix_origin: i32,
        suffix_origin: i32,
        state: i32,
        valid: u32,
        preferred: u32,
        lease: u32,
        prefix: u8,

        /// `SOCKET_ADDRESS`, padded to a pointer's width.
        const SocketAddress = extern struct { bytes: ?[*]const u8, len: i32 };
    };
    /// No anycast, multicast or name server addresses.
    const skipped = 0x2 | 0x4 | 0x8;
    const no_multicast = 0x10;
    const kind_ppp = 23;
    const kind_loopback = 24;
    const kind_tunnel = 131;
    const status_up = 1;

    extern "iphlpapi" fn GetAdaptersAddresses(family: u32, flags: u32, reserved: ?*anyopaque, first: ?*anyopaque, size: *u32) callconv(.winapi) u32;
};

fn adapters(gpa: Allocator, found: *Found) Error!void {
    var size: u32 = 16 << 10;
    while (true) {
        const buffer = try gpa.alignedAlloc(u8, .of(iphlpapi.Adapter), size);
        defer gpa.free(buffer);
        switch (iphlpapi.GetAdaptersAddresses(0, iphlpapi.skipped, null, buffer.ptr, &size)) {
            0 => {},
            // The list has grown past the buffer, and past what an earlier answer asked for.
            111 => continue,
            // No adapter has an address; none is no error.
            232 => return,
            5 => return error.AccessDenied,
            8, 14 => return error.SystemResources,
            else => return error.Unexpected,
        }
        var at: ?*iphlpapi.Adapter = @ptrCast(buffer.ptr);
        while (at) |adapter| : (at = adapter.next) try readAdapter(found, adapter);
        return;
    }
}

fn readAdapter(found: *Found, adapter: *const iphlpapi.Adapter) error{OutOfMemory}!void {
    const wide = std.mem.span(adapter.name orelse return);
    const draft = try found.drafts.addOne(found.arena);
    draft.* = .{
        // 0 where the adapter has no IPv4, or no IPv6.
        .index = if (adapter.index != 0) adapter.index else adapter.index6,
        .name = try std.unicode.wtf16LeToWtf8Alloc(found.arena, wide),
        .flags = .{
            .up = adapter.status == iphlpapi.status_up,
            .running = adapter.status == iphlpapi.status_up,
            .loopback = adapter.kind == iphlpapi.kind_loopback,
            .point_to_point = adapter.kind == iphlpapi.kind_ppp or adapter.kind == iphlpapi.kind_tunnel,
            .multicast = adapter.flags & iphlpapi.no_multicast == 0,
        },
        .hardware = try found.arena.dupe(u8, adapter.hardware[0..@min(adapter.hardware_len, adapter.hardware.len)]),
    };
    var at = adapter.first_unicast;
    while (at) |unicast| : (at = unicast.next) {
        const address = (unicast.address.bytes orelse continue)[0..@intCast(@max(unicast.address.len, 0))];
        if (address.len < 2) continue;
        switch (std.mem.bytesToValue(u16, address[0..2])) {
            2 => if (address.len >= 8) try found.address(draft, address[4..8], unicast.prefix),
            23 => if (address.len >= 24) try found.address(draft, address[8..24], unicast.prefix),
            else => {},
        }
    }
}

const testing = std.testing;

/// A datagram of rtnetlink's, message by message.
const Written = struct {
    bytes: [512]u8 align(4) = @splat(0),
    len: usize = 0,
    began: usize = 0,

    fn begin(w: *Written, kind: u16, flags: u16, seq: u32, body: []const u8) void {
        w.began = w.len;
        w.put(std.mem.asBytes(&rtnetlink.Header{ .len = 0, .kind = kind, .flags = flags, .seq = seq, .port = 0 }));
        w.put(body);
        w.end();
    }

    fn attribute(w: *Written, kind: u16, value: []const u8) void {
        w.put(std.mem.asBytes(&@as(u16, @intCast(4 + value.len))));
        w.put(std.mem.asBytes(&kind));
        w.put(value);
        w.end();
        w.len = std.mem.alignForward(usize, w.len, 4);
    }

    fn end(w: *Written) void {
        @memcpy(w.bytes[w.began..][0..4], std.mem.asBytes(&@as(u32, @intCast(w.len - w.began))));
    }

    fn put(w: *Written, bytes: []const u8) void {
        @memcpy(w.bytes[w.len..][0..bytes.len], bytes);
        w.len += bytes.len;
    }
};

test "rtnetlink's two lists are one, an address with its own end and its interface" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var found: Found = .{ .arena = arena.allocator() };
    var links: Written = .{};
    links.begin(rtnetlink.new_link, 2, 1, std.mem.asBytes(&rtnetlink.Link{ .index = 7, .flags = 0x51 }));
    links.attribute(3, "tun0\x00");
    links.attribute(1, &.{ 2, 0, 0, 0, 0, 9 });
    // Another request's, which is not read.
    links.begin(rtnetlink.new_link, 2, 9, std.mem.asBytes(&rtnetlink.Link{ .index = 8 }));
    links.attribute(3, "old0\x00");
    links.begin(rtnetlink.done, 2, 1, &.{ 0, 0, 0, 0 });
    try testing.expectEqual(.done, try read(&found, links.bytes[0..links.len], 1));
    var addresses: Written = .{};
    addresses.begin(rtnetlink.new_address, 2, 2, std.mem.asBytes(&rtnetlink.Addressed{ .family = 2, .prefix = 24, .flags = 0, .scope = 0, .index = 7 }));
    addresses.attribute(1, &.{ 10, 0, 0, 2 });
    addresses.attribute(2, &.{ 10, 0, 0, 1 });
    const link_local = [16]u8{ 0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 5 };
    addresses.begin(rtnetlink.new_address, 2, 2, std.mem.asBytes(&rtnetlink.Addressed{ .family = 10, .prefix = 64, .flags = 0, .scope = 253, .index = 7 }));
    addresses.attribute(1, &link_local);
    addresses.begin(rtnetlink.new_address, 2, 2, std.mem.asBytes(&rtnetlink.Addressed{ .family = 2, .prefix = 8, .flags = 0, .scope = 0, .index = 70 }));
    addresses.attribute(1, &.{ 127, 0, 0, 1 });
    try testing.expectEqual(.more, try read(&found, addresses.bytes[0..addresses.len], 2));
    const items = try found.finish();
    try testing.expectEqual(1, items.len);
    try testing.expectEqualStrings("tun0", items[0].name);
    try testing.expect(items[0].up and items[0].running and items[0].point_to_point and !items[0].loopback);
    try testing.expectEqualSlices(u8, &.{ 2, 0, 0, 0, 0, 9 }, items[0].hardware);
    try testing.expectEqual(2, items[0].addresses.len);
    try testing.expectEqual([4]u8{ 10, 0, 0, 1 }, items[0].addresses[0].address.ip4.bytes);
    try testing.expectEqual(24, items[0].addresses[0].prefix);
    try testing.expectEqual(7, items[0].addresses[1].address.ip6.interface.index);
}

test "a list the kernel changed, refused or cut short is no list" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var found: Found = .{ .arena = arena.allocator() };
    // Said in the middle of the list, whose end is waited for all the same.
    var changed: Written = .{};
    changed.begin(rtnetlink.new_link, 2 | rtnetlink.interrupted, 1, std.mem.asBytes(&rtnetlink.Link{ .index = 7 }));
    changed.attribute(3, "eth0\x00");
    try testing.expectEqual(.more, try read(&found, changed.bytes[0..changed.len], 1));
    var last: Written = .{};
    last.begin(rtnetlink.done, 2, 1, &.{ 0, 0, 0, 0 });
    try testing.expectEqual(.interrupted, try read(&found, last.bytes[0..last.len], 1));
    var refused: Written = .{};
    refused.begin(rtnetlink.failed, 0, 1, std.mem.asBytes(&@as(i32, -13)));
    try testing.expectError(error.AccessDenied, read(&found, refused.bytes[0..refused.len], 1));
    try testing.expectError(error.Unexpected, read(&found, refused.bytes[0 .. refused.len - 1], 1));
    // Given up after a link, said by the message that ends it.
    var half: Written = .{};
    half.begin(rtnetlink.new_link, 2, 2, std.mem.asBytes(&rtnetlink.Link{ .index = 8 }));
    half.attribute(3, "eth1\x00");
    half.begin(rtnetlink.done, 2, 2, std.mem.asBytes(&@as(i32, -12)));
    try testing.expectError(error.SystemResources, read(&found, half.bytes[0..half.len], 2));
}

test "an address of Windows' has its prefix where Windows puts it" {
    const Unicast = iphlpapi.Unicast;
    // `IP_ADAPTER_UNICAST_ADDRESS_LH`, by the widths of a pointer.
    try testing.expectEqual(if (@sizeOf(usize) == 8) 56 else 44, @offsetOf(Unicast, "prefix"));
}

test "a mask cut after its last byte counts as its whole" {
    try testing.expectEqual(20, maskPrefix(&.{ 8, 2, 0, 0, 255, 255, 240, 0 }, 4, 4));
    try testing.expectEqual(8, maskPrefix(&.{ 5, 0, 0, 0, 255 }, 4, 4));
    try testing.expectEqual(0, maskPrefix(&.{}, 4, 4));
    try testing.expectEqual(128, maskPrefix(&(@as([8]u8, @splat(0)) ++ @as([16]u8, @splat(255))), 8, 16));
}
