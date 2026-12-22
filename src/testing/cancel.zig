//! A task's own cancel, waited for by the task.
const std = @import("std");

/// Computes until the calling task's cancel is asked for, and leaves it asked
/// for: the task's next cancelation point reports it. No clock says when the
/// cancel is in, so nothing depends on how soon the canceler runs.
pub fn requested(io: std.Io) void {
    while (true) : (std.atomic.spinLoopHint()) {
        io.checkCancel() catch |err| switch (err) {
            error.Canceled => return io.recancel(),
        };
    }
}
