//! Where two tasks wait for each other, each on its thread, so that what
//! follows overlaps. Neither lets go of its thread, so both are started before
//! one of them waits here: the last task started stays with the worker that
//! started it, and on io_uring no other takes it.
const std = @import("std");
const aegis = @import("aegis");

const Meeting = @This();

here: aegis.Atomic(Here) = .init(.neither),

const Here = enum(u8) { neither, one, both };

pub fn meet(m: *Meeting) void {
    if (m.here.cmpxchgStrong(.neither, .one, .acq_rel, .acquire) != null) m.here.store(.both, .release);
    while (m.here.load(.acquire) != .both) std.atomic.spinLoopHint();
}

/// Lets a task that waits here go on alone: the other never started.
pub fn callOff(m: *Meeting) void {
    m.here.store(.both, .release);
}
