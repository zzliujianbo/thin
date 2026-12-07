//! Idle-age policy for the serialized inference connection pool. libcurl owns
//! sockets and their liveness checks; Thin only expires the entire idle cache.
const std = @import("std");
const Io = std.Io;

pub const idle_limit_ms = 30_000;

pub fn expired(last: ?Io.Timestamp, now: Io.Timestamp) bool {
    const before = last orelse return true;
    const age = @as(i128, now.nanoseconds) - @as(i128, before.nanoseconds);
    return age < 0 or age >= @as(i128, idle_limit_ms) * std.time.ns_per_ms;
}
