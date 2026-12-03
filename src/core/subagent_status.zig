//! Rows own their bounded text; a view borrows rows from its publishing owner.
const std = @import("std");
pub const Text = @import("background_status.zig").Command;
pub const Phase = enum { running, stopping, completed, blocked, failed, canceled, interrupted };
pub const Row = struct {
    id: u64 = 0,
    name: Text = .{},
    phase: Phase = .running,
    detail: Text = .{},
    unread: usize = 0,
};

/// Complete registry in launch order. A clone owns its slice independently.
pub const View = struct {
    rows: []const Row = &.{},
    revision: u64 = 0,

    pub fn clone(self: View, a: std.mem.Allocator) !View {
        return .{ .rows = try a.dupe(Row, self.rows), .revision = self.revision };
    }

    pub fn eql(self: View, other: View) bool {
        if (self.revision != other.revision or self.rows.len != other.rows.len) return false;
        for (self.rows, other.rows) |*l, *r| if (!std.meta.eql(l.*, r.*)) return false;
        return true;
    }
};
