//! A look at a socket that neither waits nor takes anything: the one call
//! on a socket no `Io` slot makes, behind reactor's seam.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const seam = @import("seam");
const system = @import("system.zig");

const os = builtin.target.os.tag;

/// What a look at an idle socket finds.
pub const Peek = seam.Peek;

/// Look at a socket without waiting and without taking anything from it:
/// one `recv` with `MSG_PEEK` and `MSG_DONTWAIT`, a few times cheaper than
/// a readiness check through the `Io`. Null where there is no answer: on
/// Windows and WASI, which have no such call, and under an `Io` whose
/// sockets are not the system's (a test's hook answers then, null by
/// default). A caller takes null as its cue to read through the `Io`.
pub fn peek(io: Io, handle: Io.net.Socket.Handle) ?Peek {
    const sys = system.of(io) orelse {
        const hook = seam.hookOf(io).?; // no system is had only under a hooked Io
        return hook.peek(hook.ctx, handle);
    };
    if (os == .windows or os == .wasi) return null;
    return switch (sys.call(.socket_peek, .{handle})) {
        .idle => .idle,
        .readable => .readable,
        .closed => .closed,
    };
}
