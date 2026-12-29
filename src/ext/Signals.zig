//! Signals and console control events, delivered to every listener that
//! asked for them. What a signal means stays with its owner: `child` is
//! conduit's reaper's, `window_change` visor's.
//!
//! reactor installs a handler for a signal when its first listener starts
//! and puts the previous one back when its last stops. The handler marks
//! the signal in each listener's set and sets the listener's `Notify` (one
//! `write`, safe in a handler); `next` waits on that like any other
//! descriptor, so on a runtime it is a cancelation point that holds no
//! thread. On Windows the console's control handler does the same for
//! Ctrl+C, Ctrl+Break, closing the console, logoff and shutdown. Those last
//! three end the process: while the handler that told a listener of one has
//! not returned, the system gives the process time to act on it (5 s for a
//! close), so the handler never returns, and the process ends when it exits
//! by itself or that time is up.
const Signals = @This();

const builtin = @import("builtin");
const std = @import("std");
const aegis = @import("aegis");
const seam = @import("seam");
const posix = std.posix;
const Io = std.Io;
const windows = std.os.windows;

const Notify = @import("../sys/Notify.zig");
const win32 = @import("../sys/win32.zig");
const wait = @import("wait.zig");
const Raised = @import("../sync/Raised.zig");
const Wake = wait.Wake;

const is_windows = builtin.target.os.tag == .windows;

pub const Signal = enum(u4) {
    /// SIGINT; Ctrl+C on Windows.
    interrupt,
    /// SIGTERM.
    terminate,
    /// SIGHUP.
    hangup,
    /// SIGQUIT; Ctrl+Break on Windows.
    quit,
    /// SIGUSR1.
    user1,
    /// SIGUSR2.
    user2,
    /// SIGWINCH.
    window_change,
    /// SIGCHLD.
    child,
    /// Windows: the console is closing. The process ends once it exits, or
    /// the system's time for it is up.
    close,
    /// Windows: the user is logging off; the process ends as at a `close`.
    logoff,
    /// Windows: the system is shutting down; the process ends as at a
    /// `close`.
    shutdown,

    /// Whether the system ends the process as the handler of it returns.
    fn endsProcess(s: Signal) bool {
        return switch (s) {
            .close, .logoff, .shutdown => true,
            .interrupt, .terminate, .hangup, .quit, .user1, .user2, .window_change, .child => false,
        };
    }
};

const signal_count = @typeInfo(Signal).@"enum".field_names.len;

/// Listeners one signal tells at most.
pub const max_per_signal = 8;
/// Listeners alive at once, process-wide.
pub const max_listeners = 32;

/// The listener's place in the process-wide table; not to be touched.
listener: *Listener,

pub const StartError = error{ TooManyListeners, Unsupported } || Notify.OpenError;

/// A listener told of every delivery of each of `which`. Installs the
/// process-wide handlers on first use.
pub fn start(io: Io, which: []const Signal) StartError!Signals {
    // A hooked `Io`'s processes are not the system's, nor are their signals.
    if (seam.hookOf(io) != null) return error.Unsupported;
    for (which) |s| if (number(s) == null) return error.Unsupported;
    var held = registry.acquireUncancelable(system());
    defer held.deinit(system());
    const l = for (&listeners) |*l| {
        if (!l.used) break l;
    } else return error.TooManyListeners;
    var set: Set = .empty;
    for (which) |s| set.insert(s);
    // Room in every signal's table before anything changes.
    var it = set.iterator();
    while (it.next()) |s| if (freeSlot(s) == null) return error.TooManyListeners;
    // The place is taken once nothing can fail: a listener that never started
    // has nobody to stop it.
    const notify: Notify = try .open();
    l.* = .{ .used = true, .notify = notify, .wanted = set };
    l.wake = .{ .signaled = .{ .system = l.notify } };
    it = set.iterator();
    while (it.next()) |s| {
        const first = count(s) == 0;
        table[@backingInt(s)][freeSlot(s).?].store(.of(l), .release);
        if (first) install(held.value(), s);
    }
    return .{ .listener = l };
}

/// Stops listening; a signal no listener wants any more gets its previous
/// handler back. A signal that arrives meanwhile reaches this listener or that
/// handler. What was delivered here and not taken by `next` is let go of.
pub fn stop(s: *Signals, io: Io) void {
    const l = s.listener;
    {
        var held = registry.acquireUncancelable(system());
        defer held.deinit(system());
        // The previous handler first, while this listener is still told: from
        // here on a signal is the previous one's, or was this listener's.
        var it = l.wanted.iterator();
        if (!is_windows) while (it.next()) |sig| if (count(sig) == 1) restore(held.value(), sig);
        it = l.wanted.iterator();
        while (it.next()) |sig| {
            for (&table[@backingInt(sig)]) |*slot| if (slot.load(.acquire) == Slot.of(l)) slot.store(.none, .seq_cst);
        }
        // A handler running now may still hold `l`: wait for it to leave.
        // Sequentially consistent with the handler's count and load, so that
        // either it saw the slot empty or this sees it counted.
        while (!in_handler.load(.seq_cst).eql(.fromRaw(0))) std.atomic.spinLoopHint();
        if (is_windows) releaseConsole(held.value());
    }
    // Keep the record reserved while the close may yield.
    l.notify.close(io);
    var held = registry.acquireUncancelable(system());
    defer held.deinit(system());
    l.used = false;
    s.* = undefined;
}

/// The wake this listener's deliveries set, to wait on beside other members
/// of a `waitAny` set (`.wake`): when it reports, `next` with a zero timeout
/// takes what was delivered. Valid until `stop`.
pub fn wake(s: *const Signals) *Wake {
    return &s.listener.wake;
}

pub const NextError = error{ Timeout, Unexpected } || Io.Cancelable;

/// The next signal delivered since the last `next`, lowest first when
/// several were; waits until `timeout` for one.
pub fn next(s: *Signals, io: Io, timeout: Io.Timeout) NextError!Signal {
    // A canceled task gets Canceled whether or not a signal is waiting, as std's operations
    // do (Threaded's `Syscall.start`): a loop on signals that keep coming is still canceled.
    try io.checkCancel();
    const l = s.listener;
    const deadline = aegis.units.clampTimeout(timeout).toDeadline(io);
    while (true) {
        if (l.take()) |sig| return sig;
        wait.wait(io, .{ .wake = &l.wake }, deadline) catch |err| return switch (err) {
            error.Timeout => error.Timeout,
            error.Canceled => error.Canceled,
            error.Unsupported, error.Unexpected => error.Unexpected,
        };
    }
}

const Set = std.EnumSet(Signal);

/// One listener: the signals delivered and not yet taken, and the
/// `Notify` the handler sets.
pub const Listener = struct {
    used: bool = false,
    notify: Notify = undefined,
    /// The same kernel object as a member of a wait; see `wake`.
    wake: Wake = undefined,
    wanted: Set = .empty,
    delivered: aegis.Atomic(Delivered) = .init(.none),

    fn take(l: *Listener) ?Signal {
        var bits = l.delivered.load(.acquire);
        while (bits.lowest()) |sig| {
            bits = l.delivered.cmpxchgWeak(bits, bits.without(sig), .acq_rel, .acquire) orelse return sig;
        }
        return null;
    }
};

/// The signals delivered to a listener and not yet taken, one bit each.
const Delivered = enum(u16) {
    none = 0,
    _,

    fn bit(s: Signal) u16 {
        return @as(u16, 1) << @backingInt(s);
    }

    fn with(d: Delivered, s: Signal) Delivered {
        return @fromBackingInt(@backingInt(d) | bit(s));
    }

    fn without(d: Delivered, s: Signal) Delivered {
        return @fromBackingInt(@backingInt(d) & ~bit(s));
    }

    fn lowest(d: Delivered) ?Signal {
        if (d == .none) return null;
        return @fromBackingInt(@as(u4, @intCast(@ctz(@backingInt(d)))));
    }
};

/// A slot of a signal's table: the listener's place in `listeners`, or none.
const Slot = enum(u8) {
    none = std.math.maxInt(u8),
    _,

    fn of(l: *const Listener) Slot {
        return @fromBackingInt(@intCast(l - &listeners[0]));
    }

    fn listener(s: Slot) ?*Listener {
        if (s == .none) return null;
        return &listeners[@backingInt(s)];
    }
};

/// Handlers running now.
const Running = aegis.units.Count(Listener, u32);

/// What only `start` and `stop` change, under the registry's lock.
const Registry = struct {
    console_handler: bool = false,
    previous: [signal_count]if (is_windows) void else posix.Sigaction = undefined,
};

// The process-wide table: written under the registry's lock, read by the
// handlers.

var listeners: [max_listeners]Listener = @splat(.{});
// What a signal handler reads to find its listeners, which may take no
// lock: atomic slots, written under the registry's lock.
var table: [signal_count][max_per_signal]aegis.Atomic(Slot) = @splat(@splat(.init(.none)));
var in_handler: aegis.Atomic(Running) = .init(.fromRaw(0));
// Windows: a handler told a listener of an event that ends the process, and
// stays in the system's call of it until the process ends. Raised while that
// handler is counted in `in_handler`.
var ending: Raised = .{};
var registry: aegis.BlockingGuarded(Registry) = .init(.{});

fn system() Io {
    return Io.Threaded.global_single_threaded.io();
}

fn freeSlot(s: Signal) ?usize {
    for (&table[@backingInt(s)], 0..) |*slot, i| if (slot.load(.acquire) == .none) return i;
    return null;
}

fn count(s: Signal) usize {
    var n: usize = 0;
    for (&table[@backingInt(s)]) |*slot| {
        if (slot.load(.acquire) != .none) n += 1;
    }
    return n;
}

/// Tells every listener of `s`. Runs in a signal handler or the console's
/// handler thread: atomics and one `write` per listener, nothing else.
fn deliver(s: Signal) bool {
    _ = in_handler.fetchAddWrapping(.fromRaw(1), .seq_cst);
    defer _ = in_handler.fetchSubWrapping(.fromRaw(1), .release);
    var told = false;
    for (&table[@backingInt(s)]) |*slot| if (slot.load(.seq_cst).listener()) |l| {
        var bits = l.delivered.load(.acquire);
        while (l.delivered.cmpxchgWeak(bits, bits.with(s), .acq_rel, .acquire)) |found| bits = found;
        l.notify.set();
        told = true;
    };
    return told;
}

// POSIX.

fn number(s: Signal) ?if (is_windows) windows.DWORD else posix.SIG {
    if (is_windows) return switch (s) {
        .interrupt => win32.ctrl.c,
        .quit => win32.ctrl.@"break",
        .close => win32.ctrl.close,
        .logoff => win32.ctrl.logoff,
        .shutdown => win32.ctrl.shutdown,
        else => null,
    };
    return switch (s) {
        .interrupt => .INT,
        .terminate => .TERM,
        .hangup => .HUP,
        .quit => .QUIT,
        .user1 => .USR1,
        .user2 => .USR2,
        .window_change => .WINCH,
        .child => .CHLD,
        .close, .logoff, .shutdown => null,
    };
}

fn install(r: *Registry, s: Signal) void {
    if (is_windows) {
        if (!r.console_handler) {
            _ = win32.SetConsoleCtrlHandler(consoleHandler, .TRUE);
            r.console_handler = true;
        }
        return;
    }
    const action: posix.Sigaction = .{
        .handler = .{ .handler = handler },
        .mask = posix.sigemptyset(),
        .flags = posix.SA.RESTART,
    };
    posix.sigaction(number(s).?, &action, &r.previous[@backingInt(s)]);
}

/// POSIX: `s` goes to the handler it had before the first listener.
fn restore(r: *Registry, s: Signal) void {
    posix.sigaction(number(s).?, &r.previous[@backingInt(s)], null);
}

/// Windows: takes the console's handler out once no listener is left; one
/// handler serves every event.
fn releaseConsole(r: *Registry) void {
    for (std.enums.values(Signal)) |s| if (count(s) != 0) return;
    if (!r.console_handler) return;
    // A handler that stays in the system's call may hold the system's
    // list of handlers, and taking it out would wait for it. With no
    // listener left it handles nothing, as if it were out.
    if (ending.raised(.acquire)) return;
    _ = win32.SetConsoleCtrlHandler(consoleHandler, .FALSE);
    r.console_handler = false;
}

fn handler(sig: posix.SIG) callconv(.c) void {
    // A `write` that fails sets errno, which the code the signal
    // interrupted may be about to read.
    const saved = if (builtin.link_libc) std.c._errno().* else 0;
    defer if (builtin.link_libc) {
        std.c._errno().* = saved;
    };
    const s: Signal = switch (sig) {
        .INT => .interrupt,
        .TERM => .terminate,
        .HUP => .hangup,
        .QUIT => .quit,
        .USR1 => .user1,
        .USR2 => .user2,
        .WINCH => .window_change,
        .CHLD => .child,
        else => return,
    };
    if (!deliver(s)) passOn(sig);
}

/// A signal whose handler ran as the last listener left: it goes to the
/// handler put back meanwhile, or the system's default, as this one returns,
/// until when the signal is held back. Not where this one is still in place,
/// put there again by a handler that found it there, which would have it back
/// for ever.
fn passOn(sig: posix.SIG) void {
    var in_place: posix.Sigaction = undefined;
    posix.sigaction(sig, null, &in_place);
    const this: @TypeOf(in_place.handler.handler) = handler;
    if (in_place.handler.handler == this) return;
    posix.raise(sig) catch aegis.assert.never("a signal the system has just delivered is one it takes");
}

fn consoleHandler(kind: windows.DWORD) callconv(.winapi) windows.BOOL {
    const s: Signal = switch (kind) {
        win32.ctrl.c => .interrupt,
        win32.ctrl.@"break" => .quit,
        win32.ctrl.close => .close,
        win32.ctrl.logoff => .logoff,
        win32.ctrl.shutdown => .shutdown,
        else => return .FALSE,
    };
    // Handled when someone listened; else the next handler (the default
    // ends the process).
    _ = in_handler.fetchAddWrapping(.fromRaw(1), .seq_cst);
    const told = deliver(s);
    const stays = told and s.endsProcess();
    if (stays) _ = ending.raise(.release);
    _ = in_handler.fetchSubWrapping(.fromRaw(1), .release);
    // The system ends the process as this returns: it stays, touching
    // nothing, while the listener acts.
    while (stays) win32.Sleep(win32.infinite);
    return if (told) .TRUE else .FALSE;
}

test "a signal whose handler finds no listener left goes to the handler put back" {
    if (is_windows) return error.SkipZigTest;
    const io = std.testing.io;
    const Previous = struct {
        var seen: std.atomic.Value(u32) = .init(0);
        fn see(_: posix.SIG) callconv(.c) void {
            _ = seen.fetchAdd(1, .monotonic);
        }
    };
    const previous: posix.Sigaction = .{ .handler = .{ .handler = Previous.see }, .mask = posix.sigemptyset(), .flags = 0 };
    var before: posix.Sigaction = undefined;
    posix.sigaction(.USR1, &previous, &before);
    defer posix.sigaction(.USR1, &before, null);
    var s = try start(io, &.{.user1});
    try posix.raise(.USR1);
    try std.testing.expectEqual(Signal.user1, try s.next(io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }));
    try std.testing.expectEqual(0, Previous.seen.load(.monotonic));
    s.stop(io);
    // The handler runs late: it was called before `stop`, and looks for its
    // listener after.
    handler(.USR1);
    try std.testing.expectEqual(1, Previous.seen.load(.monotonic));
    try posix.raise(.USR1);
    try std.testing.expectEqual(2, Previous.seen.load(.monotonic));
}

test "Windows: a console's close keeps the process while its listener acts, and the listener stops meanwhile" {
    if (!is_windows) return error.SkipZigTest;
    const io = std.testing.io;
    // The system calls the handler on a thread of its own.
    const Console = struct {
        var returned: std.atomic.Value(bool) = .init(false);
        fn close() void {
            _ = consoleHandler(win32.ctrl.close);
            returned.store(true, .release);
        }
    };
    {
        var s = try start(io, &.{.close});
        defer s.stop(io);
        const thread = try std.Thread.spawn(.{}, Console.close, .{});
        thread.detach();
        try std.testing.expectEqual(Signal.close, try s.next(io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }));
        try io.sleep(.fromMilliseconds(100), .awake);
        try std.testing.expect(!Console.returned.load(.acquire));
    }
    try std.testing.expect(!Console.returned.load(.acquire));
    // Listening goes on, on the handler still in place.
    var again = try start(io, &.{.interrupt});
    defer again.stop(io);
    try std.testing.expect(consoleHandler(win32.ctrl.c) != .FALSE);
    try std.testing.expectEqual(Signal.interrupt, try again.next(io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }));
}
