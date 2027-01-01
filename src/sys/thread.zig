//! What the system keeps of a thread: its name, and the CPUs it may run on.
//! Each call is of the calling thread.
const builtin = @import("builtin");
const std = @import("std");
const windows = std.os.windows;
const linux = std.os.linux;

const os = builtin.target.os.tag;

/// The longest name a thread has here, in bytes.
pub const name_max = std.Thread.max_name_len;

/// Names the calling thread. A name is for whoever reads a debugger or a
/// profile: one the system refuses is left out.
pub fn name(text: [:0]const u8) void {
    switch (os) {
        .linux => _ = linux.prctl(@backingInt(linux.PR.SET_NAME), @intFromPtr(text.ptr), 0, 0, 0),
        .windows => {
            var buffer: [name_max]u16 = undefined;
            _ = windows.ntdll.NtSetInformationThread(windows.GetCurrentThread(), .NameInformation, &windows.UNICODE_STRING.init(wide(&buffer, text)), @sizeOf(windows.UNICODE_STRING));
        },
        .freebsd, .openbsd => std.c.pthread_set_name_np(std.c.pthread_self(), text.ptr),
        // NetBSD's name is a format, with what fills it.
        .netbsd => _ = std.c.pthread_setname_np(std.c.pthread_self(), "%s", @constCast(text.ptr)),
        .dragonfly => _ = std.c.pthread_setname_np(std.c.pthread_self(), text.ptr),
        else => if (comptime os.isDarwin()) {
            _ = std.c.pthread_setname_np(text.ptr);
        },
    }
}

/// `text` in UTF-16; of bytes that are no WTF-8 the ASCII, each other one
/// U+FFFD. `buffer` has a unit for each byte.
fn wide(buffer: []u16, text: []const u8) []u16 {
    const len = std.unicode.wtf8ToWtf16Le(buffer, text) catch {
        for (buffer[0..text.len], text) |*unit, byte| unit.* = if (std.ascii.isAscii(byte)) byte else std.unicode.replacement_character;
        return buffer[0..text.len];
    };
    return buffer[0..len];
}

test "a name is UTF-16 whatever its bytes are" {
    const literal = std.unicode.utf8ToUtf16LeStringLiteral;
    var buffer: [8]u16 = undefined;
    try std.testing.expectEqualSlices(u16, literal("caf\u{e9}-1"), wide(&buffer, "caf\u{e9}-1"));
    try std.testing.expectEqualSlices(u16, literal("caf\u{fffd}-1"), wide(&buffer, "caf\xe9-1"));
}

/// Whether this system holds a thread to the CPUs it is given.
pub const holds_cpus = switch (os) {
    .linux, .freebsd, .windows => true,
    else => false,
};

/// The CPUs a thread may run on.
pub const Cpus = struct {
    set: switch (os) {
        .windows => Affinity,
        else => [words]usize,
    },

    /// 1,024 CPUs, as Linux's and FreeBSD's C libraries count them.
    const words = 1024 / @bitSizeOf(usize);

    /// Windows' `GROUP_AFFINITY`: CPUs of one group, 64 at most.
    const Affinity = extern struct { mask: usize = 0, group: u16 = 0, reserved: [3]u16 = @splat(0) };

    /// `cpu` alone, as the system numbers it, on Windows through its groups
    /// of 64; null past the last a set holds.
    pub fn only(cpu: u16) ?Cpus {
        if (os == .windows) return if (cpu % 64 >= @bitSizeOf(usize)) null else .{ .set = .{ .mask = @as(usize, 1) << @intCast(cpu % 64), .group = cpu / 64 } };
        if (cpu >= words * @bitSizeOf(usize)) return null;
        var cpus: Cpus = .{ .set = @splat(0) };
        cpus.set[cpu / @bitSizeOf(usize)] = @as(usize, 1) << @intCast(cpu % @bitSizeOf(usize));
        return cpus;
    }

    /// The calling thread's; null where the system does not say.
    pub fn now() ?Cpus {
        var cpus: Cpus = .{ .set = undefined };
        const got = switch (os) {
            .linux => std.posix.errno(linux.sched_getaffinity(0, @sizeOf(linux.cpu_set_t), &cpus.set)) == .SUCCESS,
            .freebsd => freebsd.cpuset_getaffinity(freebsd.level_which, freebsd.which_thread, -1, @sizeOf(@TypeOf(cpus.set)), &cpus.set) == 0,
            .windows => GetThreadGroupAffinity(windows.GetCurrentThread(), &cpus.set) != .FALSE,
            else => false,
        };
        return if (got) cpus else null;
    }

    /// Holds the calling thread to these; false where the system refuses.
    /// On Linux and FreeBSD the threads it starts begin with the same.
    pub fn hold(cpus: *const Cpus) bool {
        return switch (os) {
            .linux => std.posix.errno(linux.syscall3(.sched_setaffinity, 0, @sizeOf(linux.cpu_set_t), @intFromPtr(&cpus.set))) == .SUCCESS,
            .freebsd => freebsd.cpuset_setaffinity(freebsd.level_which, freebsd.which_thread, -1, @sizeOf(@TypeOf(cpus.set)), &cpus.set) == 0,
            .windows => SetThreadGroupAffinity(windows.GetCurrentThread(), &cpus.set, null) != .FALSE,
            else => false,
        };
    }
};

const freebsd = struct {
    const level_which = 3; // CPU_LEVEL_WHICH
    const which_thread = 1; // CPU_WHICH_TID, -1 the calling one
    extern "c" fn cpuset_getaffinity(level: c_int, which: c_int, id: i64, size: usize, mask: *[Cpus.words]usize) c_int;
    extern "c" fn cpuset_setaffinity(level: c_int, which: c_int, id: i64, size: usize, mask: *const [Cpus.words]usize) c_int;
};

extern "kernel32" fn GetThreadGroupAffinity(thread: windows.HANDLE, affinity: *Cpus.Affinity) callconv(.winapi) windows.BOOL;
extern "kernel32" fn SetThreadGroupAffinity(thread: windows.HANDLE, affinity: *const Cpus.Affinity, previous: ?*Cpus.Affinity) callconv(.winapi) windows.BOOL;
