//! Compact duration used by terminal job rows.
const std = @import("std");

pub fn elapsedSeconds(buf: []u8, ms: u64) []const u8 {
    const seconds = ms / 1000;
    return if (seconds < 60) std.fmt.bufPrint(buf, "{d}s", .{seconds}) catch unreachable else std.fmt.bufPrint(buf, "{d}m{d:0>2}s", .{ seconds / 60, seconds % 60 }) catch unreachable;
}
