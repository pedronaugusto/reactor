//! One value a `TaskLocal.with` under way has set, in that call's frame:
//! what holds it, the value, and the one set before it on the same task or
//! thread.
const Local = @This();

/// The `TaskLocal`, told from every other by its address.
key: *const anyopaque,
value: *const anyopaque,
previous: ?*Local,
