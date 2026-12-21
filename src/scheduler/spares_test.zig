const std = @import("std");
const testing = std.testing;
const Raised = @import("../sync/Raised.zig");

const Item = struct { id: u32 };
const Spares = @import("Spares.zig").Of(Item);

/// A stop as `Spares.stop` makes it, with no spare to join, from a thread
/// that is about to wait.
const Stop = struct {
    var spares: Spares = undefined;
    var stopping: Raised = .{};

    fn window() void {
        Spares.window_for_test.store(null, .release);
        _ = stopping.raise(.release);
        _ = spares.signal.fetchAddWrapping(.fromRaw(1), .release);
        spares.signal.wake(std.Io.Threaded.global_single_threaded.io(), std.math.maxInt(u32));
    }
};

/// Hands a processor to a wait that slept through its stop.
fn rescue(done: *std.atomic.Value(bool), item: *Item) void {
    for (0..5000) |_| {
        if (done.load(.acquire)) return;
        testing.io.sleep(.fromMilliseconds(1), .awake) catch return;
    }
    Stop.spares.post(item);
}

test "a thread about to wait for a processor as the runtime stops returns" {
    Stop.spares = try .init(testing.allocator, 1, 0);
    defer Stop.spares.deinit();
    Stop.stopping = .{};
    var item: Item = .{ .id = 1 };
    var done: std.atomic.Value(bool) = .init(false);
    const thread = try std.Thread.spawn(.{}, rescue, .{ &done, &item });
    defer {
        done.store(true, .release);
        thread.join();
    }
    Spares.window_for_test.store(&Stop.window, .release);
    defer Spares.window_for_test.store(null, .release);
    try testing.expectEqual(@as(?*Item, null), Stop.spares.wait(&Stop.stopping, false));
}
