//! Where two tasks wait for each other, each on its thread, so that what
//! follows overlaps.
const std = @import("std");
const aegis = @import("aegis");

const Meeting = @This();

here: aegis.Atomic(Here) = .init(.neither),

const Here = enum(u8) { neither, one, both };

pub fn meet(m: *Meeting) void {
    if (m.here.cmpxchgStrong(.neither, .one, .acq_rel, .acquire) != null) m.here.store(.both, .release);
    while (m.here.load(.acquire) != .both) std.atomic.spinLoopHint();
}
