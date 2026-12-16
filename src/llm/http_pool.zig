//! Idle-age policy for the serialized inference connection pool. libcurl owns
//! sockets and their liveness checks; Thin only expires the entire idle cache.
const std = @import("std");
const Io = std.Io;

pub const idle_limit_ms = 30_000;
// A tool can leave the upstream idle for seconds while its result is pending.
// Refresh before sending it, while a new connection is still safe.
pub const tool_idle_limit_ms = 5_000;

pub fn idleMs(last: ?Io.Timestamp, now: Io.Timestamp) ?u64 {
    const before = last orelse return null;
    const age = @as(i128, now.nanoseconds) - @as(i128, before.nanoseconds);
    if (age < 0) return null;
    return std.math.cast(u64, @divTrunc(age, std.time.ns_per_ms));
}

pub fn expired(idle_ms: ?u64, after_tool_call: bool) bool {
    const limit: u64 = if (after_tool_call) tool_idle_limit_ms else idle_limit_ms;
    return (idle_ms orelse return true) >= limit;
}
