//! Owned, bounded display data; reading it never consumes an instruction or result.
pub const Text = @import("background_status.zig").Command;
pub const Phase = enum { running, stopping, completed, blocked, failed, canceled, interrupted };
pub const Row = struct {
    id: u64 = 0,
    name: Text = .{},
    phase: Phase = .running,
    detail: Text = .{},
    unread: usize = 0,
};

/// First entries in launch order. Overflow is a display limit, not a job limit.
pub const View = struct {
    rows: [3]Row = @splat(.{}),
    len: usize = 0,
    total: usize = 0,
    revision: u64 = 0,
};
