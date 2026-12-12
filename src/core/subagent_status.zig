//! Rows own their bounded text; a view borrows rows from its publishing owner.
const std = @import("std");
pub const Text = @import("background_status.zig").Command;
pub const Phase = enum { running, stopping, completed, blocked, failed, canceled, interrupted };
/// Guarded, by-value summary. Control IDs, prompts and raw argument objects
/// are never inferred from a display label.
pub const Caption = struct {
    title: Text,
    detail: Text = .{},
    model: Text = .{},
};
pub const archive_limit = 16;
pub const recent_limit = 8;
pub const Note = struct {
    pub const Kind = enum { success, failed, canceled, output, text };
    kind: Kind = .text,
    text: Text = .{},
};
pub const Activity = struct {
    task: Text = .{},
    model: Text = .{},
    live: Text = .{},
    thinking: bool = false,
    recent: [recent_limit]Note = @splat(.{}),
    count: usize = 0,
    omitted: bool = false,
    /// Reports collected by the root between calls have no get_subagent_result row.
    automatic: bool = false,

    pub fn push(self: *Activity, kind: Note.Kind, value: Text) void {
        if (value.len == 0) return;
        if (self.count == recent_limit) {
            std.mem.copyForwards(Note, self.recent[0 .. recent_limit - 1], self.recent[1..]);
            self.count -= 1;
            self.omitted = true;
        }
        self.recent[self.count] = .{ .kind = kind, .text = value };
        self.count += 1;
    }
};
pub const Row = struct {
    id: u64 = 0,
    name: Text = .{},
    phase: Phase = .running,
    /// The panel can collapse a redundant wait hint without parsing a caption.
    waiting_for_model: bool = false,
    detail: Text = .{},
    activity: Activity = .{},
    /// Same-host awake clock, sampled at worker admission; null if never run.
    started_ms: ?u64 = null,
    /// Execution-owner awake clock of the tool described by detail; never the last tool.
    tool_started_ms: ?u64 = null,
    /// Frozen at the terminal transition (including cancellation and failure).
    duration_ms: ?u64 = null,
    /// Parent notifications not committed to the child's inbox; not a report count.
    unread: usize = 0,
};

/// Complete registry in launch order. A clone owns its slice independently.
pub const View = struct {
    rows: []const Row = &.{},
    /// Collected jobs in completion-delivery order. Never part of the active panel.
    archive: []const Row = &.{},
    revision: u64 = 0,

    pub fn find(self: View, id: u64) ?*const Row {
        for (self.rows) |*row| if (row.id == id) return row;
        for (self.archive) |*row| if (row.id == id) return row;
        return null;
    }

    pub fn deinit(self: View, a: std.mem.Allocator) void {
        a.free(self.rows);
        a.free(self.archive);
    }

    pub fn clone(self: View, a: std.mem.Allocator) !View {
        const rows = try a.dupe(Row, self.rows);
        errdefer a.free(rows);
        return .{ .rows = rows, .archive = try a.dupe(Row, self.archive), .revision = self.revision };
    }

    pub fn eql(self: View, other: View) bool {
        if (self.revision != other.revision or self.rows.len != other.rows.len or self.archive.len != other.archive.len) return false;
        for (self.archive, other.archive) |*l, *r| if (!std.meta.eql(l.*, r.*)) return false;
        for (self.rows, other.rows) |*l, *r| if (!std.meta.eql(l.*, r.*)) return false;
        return true;
    }
};
