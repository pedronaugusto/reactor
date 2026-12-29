//! Named pipes against the real kernel, on std's `Io.Threaded` and on the
//! IOCP runtime: a server's listener and accept, a client's connect, bytes
//! both ways, the refusals by name, a read bounded on a runtime, and
//! deadlines that say where they cannot be kept. Off Windows, each call
//! says the system has none.
const builtin = @import("builtin");
const std = @import("std");
const testing = std.testing;
const Io = std.Io;

const reactor = @import("reactor.zig");
const net = reactor.net;
const pipe = net.pipe;
const Runtime = @import("Runtime.zig");
const supported = @import("Scheduler.zig").supported;
const cancel = @import("testing/cancel.zig");

fn skipOffWindows() !void {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
}

fn within(span: Io.Duration) Io.Timeout {
    return .{ .duration = .{ .raw = span, .clock = .awake } };
}

/// A pipe name of this run's own, so runs side by side do not meet.
fn uniqueName(io: Io, buffer: []u8) []const u8 {
    var random: [8]u8 = undefined;
    io.random(&random);
    return std.mem.print(buffer, "\\\\.\\pipe\\reactor-test-{x}", .{&random}) catch unreachable; // unreachable: the buffer holds the name
}

test "off Windows a named pipe is NamedPipeUnsupported, and a read of one unbounded" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    try testing.expectError(error.NamedPipeUnsupported, net.connectPipe(io, "\\\\.\\pipe\\x", .{}));
    try testing.expectError(error.NamedPipeUnsupported, net.listenPipe(io, "\\\\.\\pipe\\x", .{ .security = .token_default }));
    var buffer: [8]u8 = undefined;
    try testing.expectEqual(pipe.Readiness.unbounded, try pipe.readPipe(io, .stdin(), &buffer, .none));
}

const Served = struct {
    fn echoOnce(io: Io, listener: *net.PipeListener, out: *anyerror!void) void {
        out.* = serve(io, listener);
    }

    /// Accept one client, read its line, answer with the line reversed.
    fn serve(io: Io, listener: *net.PipeListener) !void {
        var accepted = try listener.accept(io);
        defer accepted.deinit(io);
        const conn = accepted.borrow().*;
        var buffer: [64]u8 = undefined;
        var r = conn.readerStreaming(io, &buffer);
        const line = try r.interface.takeDelimiterInclusive('\n');
        var reversed: [64]u8 = undefined;
        for (line[0 .. line.len - 1], 0..) |c, i| reversed[line.len - 2 - i] = c;
        reversed[line.len - 1] = '\n';
        try conn.writeStreamingAll(io, reversed[0..line.len]);
    }
};

/// A client and a server on `io`: a line each way.
fn roundTrip(io: Io, security: pipe.Security) !void {
    var name_buffer: [64]u8 = undefined;
    const name = uniqueName(io, &name_buffer);
    var listener = try net.listenPipe(io, name, .{ .security = security });
    defer listener.deinit(io);
    // A second server for the same name is refused.
    try testing.expectError(error.AddressInUse, net.listenPipe(io, name, .{ .security = .token_default }));
    try speak(io, name, &listener);
}

/// A client's line to `listener`'s next accept, and its answer.
fn speak(io: Io, name: []const u8, listener: *net.PipeListener) !void {
    var served: anyerror!void = {};
    var task = io.concurrent(Served.echoOnce, .{ io, listener, &served }) catch return error.SkipZigTest;
    var connected = try net.connectPipe(io, name, .{ .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } } });
    defer connected.deinit(io);
    const client = connected.borrow().*;
    try client.writeStreamingAll(io, "named pipe\n");
    var buffer: [64]u8 = undefined;
    var r = client.readerStreaming(io, &buffer);
    try testing.expectEqualStrings("epip deman\n", try r.interface.takeDelimiterInclusive('\n'));
    task.await(io);
    try served;
}

/// A client that connects and closes before the accept, as a health probe
/// does, then one that stays: twice, so the instance made after the first
/// accept is left the same way.
fn passesOverTheGone(io: Io) !void {
    var name_buffer: [64]u8 = undefined;
    const name = uniqueName(io, &name_buffer);
    var listener = try net.listenPipe(io, name, .{ .security = .token_default });
    defer listener.deinit(io);
    for (0..2) |_| {
        var gone = try net.connectPipe(io, name, .{ .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } } });
        gone.deinit(io);
        try speak(io, name, &listener);
    }
}

test "a client and a server speak over a named pipe on Threaded, its security named" {
    try skipOffWindows();
    try roundTrip(testing.io, .{ .sddl = "D:P(A;;GA;;;OW)(A;;GA;;;SY)" });
    try roundTrip(testing.io, .token_default);
}

test "a client gone before the accept is passed over, and the next one served" {
    try skipOffWindows();
    try passesOverTheGone(testing.io);
    var r: Runtime = undefined;
    try runtime(&r);
    defer r.deinit();
    try passesOverTheGone(r.io());
}

test "a pipe's security is read whole, however many accounts its SDDL names" {
    try skipOffWindows();
    const account = "(A;;GA;;;OW)";
    var text: [3 + 200 * account.len]u8 = undefined;
    @memcpy(text[0..3], "D:P");
    for (0..200) |i| @memcpy(text[3 + i * account.len ..][0..account.len], account);
    try roundTrip(testing.io, .{ .sddl = &text });
    // One the system cannot read is refused by name at that length too.
    text[text.len - 1] = '(';
    try testing.expectError(error.InvalidSecurityDescriptor, net.listenPipe(testing.io, "\\\\.\\pipe\\reactor-test-bad-long-sddl", .{ .security = .{ .sddl = &text } }));
}

test "a pipe nobody made, a name outside the pipe namespace and SDDL the system cannot read are refused by name" {
    try skipOffWindows();
    const io = testing.io;
    try testing.expectError(error.FileNotFound, net.connectPipe(io, "\\\\.\\pipe\\reactor-test-nobody-made-this", .{}));
    try testing.expectError(error.InvalidPipeName, net.connectPipe(io, "C:\\not\\a\\pipe", .{}));
    try testing.expectError(error.InvalidSecurityDescriptor, net.listenPipe(io, "\\\\.\\pipe\\reactor-test-bad-sddl", .{ .security = .{ .sddl = "not sddl" } }));
}

const token = struct {
    const windows = std.os.windows;
    const query: windows.DWORD = 0x0008;

    extern "advapi32" fn ImpersonateNamedPipeClient(server_end: windows.HANDLE) callconv(.winapi) windows.BOOL;
    extern "advapi32" fn RevertToSelf() callconv(.winapi) windows.BOOL;
    extern "advapi32" fn OpenThreadToken(thread: windows.HANDLE, access: windows.DWORD, as_self: windows.BOOL, out: *windows.HANDLE) callconv(.winapi) windows.BOOL;
};

test "a server that takes its client's identity gets the anonymous one, whose token does not open" {
    // Decided as it is compiled: elsewhere there is no library to link.
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const windows = std.os.windows;
    const io = testing.io;
    var name_buffer: [64]u8 = undefined;
    const name = uniqueName(io, &name_buffer);
    var listener = try net.listenPipe(io, name, .{ .security = .token_default });
    defer listener.deinit(io);
    var connected = try net.connectPipe(io, name, .{});
    defer connected.deinit(io);
    var accepted = try listener.accept(io);
    defer accepted.deinit(io);
    // A server takes the identity of whoever wrote what it read last.
    try connected.borrow().writeStreamingAll(io, "x");
    var buffer: [1]u8 = undefined;
    try testing.expectEqual(1, try accepted.borrow().readStreaming(io, &.{&buffer}));
    // Between the two the thread is the client's: nothing but the look at its
    // token runs there.
    const taken = token.ImpersonateNamedPipeClient(accepted.borrow().handle);
    var opened: windows.HANDLE = undefined;
    const did_open = token.OpenThreadToken(windows.GetCurrentThread(), token.query, .TRUE, &opened);
    const refusal = windows.GetLastError();
    const reverted = token.RevertToSelf();
    if (did_open != .FALSE) windows.CloseHandle(opened);
    try testing.expect(reverted != .FALSE);
    try testing.expect(taken != .FALSE);
    try testing.expectEqual(windows.BOOL.FALSE, did_open);
    try testing.expectEqual(windows.Win32Error.CANT_OPEN_ANONYMOUS, refusal);
}

test "a server's disconnect ends its client's read under way" {
    try skipOffWindows();
    const io = testing.io;
    var name_buffer: [64]u8 = undefined;
    const name = uniqueName(io, &name_buffer);
    var listener = try net.listenPipe(io, name, .{ .security = .token_default });
    defer listener.deinit(io);
    const Accepted = struct {
        fn run(task_io: Io, l: *net.PipeListener, out: *?net.owned.File) void {
            out.* = l.accept(task_io) catch null;
        }
    };
    var server: ?net.owned.File = null;
    var accepting = io.concurrent(Accepted.run, .{ io, &listener, &server }) catch return error.SkipZigTest;
    var connected = try net.connectPipe(io, name, .{});
    defer connected.deinit(io);
    accepting.await(io);
    var accepted = server orelse return error.AcceptFailed;
    defer accepted.deinit(io);
    const conn = accepted.borrow().*;
    // The server's own read under way ends when it disconnects.
    const Reading = struct {
        fn run(task_io: Io, file: Io.File) anyerror!usize {
            var buf: [8]u8 = undefined;
            return file.readStreaming(task_io, &.{&buf});
        }
    };
    var reading = io.concurrent(Reading.run, .{ io, conn }) catch return error.SkipZigTest;
    try io.sleep(.fromMilliseconds(50), .awake);
    pipe.disconnect(io, conn);
    try testing.expect(std.meta.isError(reading.await(io)));
}

/// Disconnects `server_end` with this task's cancel asked for and not yet
/// reported, which the next cancelation point still reports.
fn disconnectCanceled(io: Io, server_end: Io.File) Io.Cancelable!void {
    cancel.requested(io);
    pipe.disconnect(io, server_end);
    return io.checkCancel();
}

fn disconnectWithCancelDue(io: Io) !void {
    var name_buffer: [64]u8 = undefined;
    const name = uniqueName(io, &name_buffer);
    var listener = try net.listenPipe(io, name, .{ .security = .token_default });
    defer listener.deinit(io);
    var connected = try net.connectPipe(io, name, .{});
    defer connected.deinit(io);
    var accepted = try listener.accept(io);
    defer accepted.deinit(io);
    var disconnecting = io.concurrent(disconnectCanceled, .{ io, accepted.borrow().* }) catch return error.SkipZigTest;
    try testing.expectError(error.Canceled, disconnecting.cancel(io));
    // A write to a client that is there is taken into the pipe's buffer.
    try testing.expect(std.meta.isError(accepted.borrow().writeStreamingAll(io, "x")));
}

test "a server's disconnect ends its client when its caller's cancel is asked for, and the cancel stays asked for" {
    try skipOffWindows();
    try disconnectWithCancelDue(testing.io);
    var r: Runtime = undefined;
    try runtime(&r);
    defer r.deinit();
    try disconnectWithCancelDue(r.io());
}

test "off a runtime a pipe's readiness wait is unbounded, and a deadline ends its read" {
    try skipOffWindows();
    const io = testing.io;
    var name_buffer: [64]u8 = undefined;
    const name = uniqueName(io, &name_buffer);
    var listener = try net.listenPipe(io, name, .{ .security = .token_default });
    defer listener.deinit(io);
    var connected = try net.connectPipe(io, name, .{});
    defer connected.deinit(io);
    const client = connected.borrow().*;
    var buffer: [8]u8 = undefined;
    try testing.expectEqual(pipe.Readiness.unbounded, try pipe.readPipe(io, client, &buffer, within(.fromMilliseconds(10))));
    // A deadline ends a read off a runtime too, by the Io's own cancel.
    var watch: net.Deadlines.Watch = .initPipe(client);
    var data: [1][]u8 = .{&buffer};
    const read: Io.Operation = .{ .file_read_streaming = .{ .file = client, .data = &data } };
    try testing.expectError(error.Timeout, net.Deadlines.operate(io, &watch, read, .{ .clock = .awake, .raw = Io.Clock.awake.now(io).addDuration(.fromMilliseconds(50)) }));
}

fn runtime(r: *Runtime) !void {
    try skipOffWindows();
    if (!supported) return error.SkipZigTest;
    try r.init(testing.allocator, .{ .workers = 2, .max_tasks = 64, .stack_size = .fromRaw(256 << 10), .environ = testing.environ });
}

test "on the IOCP runtime a pipe speaks, and a read waits a bounded time without taking anything" {
    var r: Runtime = undefined;
    try runtime(&r);
    defer r.deinit();
    const io = r.io();
    try roundTrip(io, .{ .sddl = "D:P(A;;GA;;;OW)(A;;GA;;;SY)" });

    var name_buffer: [64]u8 = undefined;
    const name = uniqueName(io, &name_buffer);
    var listener = try net.listenPipe(io, name, .{ .security = .token_default });
    defer listener.deinit(io);
    const Accepted = struct {
        fn run(task_io: Io, l: *net.PipeListener, out: *?net.owned.File) void {
            out.* = l.accept(task_io) catch null;
        }
    };
    var server: ?net.owned.File = null;
    var accepting = io.concurrent(Accepted.run, .{ io, &listener, &server }) catch return error.SkipZigTest;
    var connected = try net.connectPipe(io, name, .{});
    defer connected.deinit(io);
    const client = connected.borrow().*;
    accepting.await(io);
    var accepted = server orelse return error.AcceptFailed;
    defer accepted.deinit(io);
    const conn = accepted.borrow().*;
    var buffer: [8]u8 = undefined;
    try testing.expectEqual(pipe.Readiness.timed_out, try pipe.readPipe(io, client, &buffer, within(.fromMilliseconds(20))));
    try conn.writeStreamingAll(io, "ok");
    const got = try pipe.readPipe(io, client, &buffer, within(.fromSeconds(5)));
    try testing.expectEqualStrings("ok", buffer[0..got.ready]);
    // A deadline that has passed waits for nothing, and none waits for bytes.
    try testing.expectEqual(pipe.Readiness.timed_out, try pipe.readPipe(io, client, &buffer, .{ .deadline = .now(io, .awake) }));
    try conn.writeStreamingAll(io, "on");
    const rest = try pipe.readPipe(io, client, &buffer, .none);
    try testing.expectEqualStrings("on", buffer[0..rest.ready]);
}

test "on the IOCP runtime a server's disconnect ends its client's stream: a read is the end, a write a broken pipe" {
    var r: Runtime = undefined;
    try runtime(&r);
    defer r.deinit();
    const io = r.io();
    var name_buffer: [64]u8 = undefined;
    const name = uniqueName(io, &name_buffer);
    var listener = try net.listenPipe(io, name, .{ .security = .token_default });
    defer listener.deinit(io);
    const Accepted = struct {
        fn run(task_io: Io, l: *net.PipeListener, out: *?net.owned.File) void {
            out.* = l.accept(task_io) catch null;
        }
    };
    var server: ?net.owned.File = null;
    var accepting = io.concurrent(Accepted.run, .{ io, &listener, &server }) catch return error.SkipZigTest;
    var connected = try net.connectPipe(io, name, .{});
    defer connected.deinit(io);
    const client = connected.borrow().*;
    accepting.await(io);
    var accepted = server orelse return error.AcceptFailed;
    defer accepted.deinit(io);
    pipe.disconnect(io, accepted.borrow().*);
    var buffer: [8]u8 = undefined;
    try testing.expectError(error.EndOfStream, client.readStreaming(io, &.{&buffer}));
    try testing.expectError(error.BrokenPipe, client.writeStreamingAll(io, "gone"));
}
