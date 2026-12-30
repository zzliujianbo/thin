//! Per-task progress reports and the latest safe tool result preview.
const std = @import("std");
const Edit = @import("../util/tool_observations.zig").Edit;
const presentation = @import("presentation.zig");
const theme = @import("theme.zig");
const Allocator = std.mem.Allocator;
const Lines = std.ArrayList([]const u8);

/// Only live stage rows expand. The transcript still owns one record per call.
pub const BatchRows = struct {
    const max_commands = @import("../core/protocol.zig").BatchProgress.max_commands;
    group: ?@import("../presentation/batch.zig").Batch = null,
    chosen: [max_commands]bool = @splat(false),

    const Priority = enum { first_running, failure, running, queued, other };

    /// Reserve one running command before failures so both remain visible
    /// when only two rows fit. Select across batches, then draw in slot order.
    pub fn select(groups: []BatchRows, limit: usize) usize {
        var used: usize = 0;
        for (std.meta.tags(Priority)) |priority| {
            var slot = groups.len;
            while (slot != 0) {
                slot -= 1;
                const detail = &groups[slot];
                const batch = detail.group orelse continue;
                if (batch.rejection != null) continue;
                for (batch.rows, 0..) |row, index| {
                    if (used == limit) return used;
                    if (detail.chosen[index] or row.command.len == 0 or row.not_started) continue;
                    const rank: Priority = switch (row.phase orelse .skipped) {
                        .running => if (used == 0) .first_running else .running,
                        .failed, .timed_out, .cleanup_failed => .failure,
                        .queued => .queued,
                        else => .other,
                    };
                    if (rank != priority) continue;
                    detail.chosen[index] = true;
                    used += 1;
                }
            }
        }
        return used;
    }

    pub fn append(self: *const BatchRows, a: Allocator, lines: *Lines, columns: usize, clock: ?presentation.ToolClock) !void {
        const batch = self.group orelse return;
        for (batch.rows, 0..) |row, index| {
            if (self.chosen[index]) try lines.append(a, try presentation.batchChild(a, row, index, columns, clock));
        }
    }
};

pub const Highlight = union(enum) {
    edit: Edit,
    search: u64,
    matches: u64,
    test_passed,

    pub fn height(self: *const Highlight) usize {
        return switch (self.*) {
            .edit => |*pair| @as(usize, @intFromBool(pair.before.len != 0)) + @intFromBool(pair.after.len != 0),
            else => 1,
        };
    }

    pub fn append(self: *const Highlight, a: Allocator, lines: *Lines, columns: usize, zh: bool) !void {
        const prefix = "      ";
        const width = columns -| prefix.len;
        switch (self.*) {
            .edit => |*pair| {
                if (pair.before.len != 0) try lines.append(a, try std.mem.concat(a, u8, &.{
                    theme.diff_removed, prefix, "- ", try presentation.singleLine(a, pair.before.slice(), width -| 2), theme.reset,
                }));
                if (pair.after.len != 0) try lines.append(a, try std.mem.concat(a, u8, &.{
                    theme.diff_added, prefix, "+ ", try presentation.singleLine(a, pair.after.slice(), width -| 2), theme.reset,
                }));
            },
            else => {
                const label = switch (self.*) {
                    .test_passed => if (zh) "测试命令通过" else "Test command passed",
                    .matches => |n| if (zh) try std.fmt.allocPrint(a, "匹配 {d} 行", .{n}) else try std.fmt.allocPrint(a, "{d} matching line{s}", .{ n, if (n == 1) "" else "s" }),
                    .search => |n| if (zh) try std.fmt.allocPrint(a, "返回 {d} 条结果", .{n}) else try std.fmt.allocPrint(a, "{d} result{s} returned", .{ n, if (n == 1) "" else "s" }),
                    .edit => unreachable,
                };
                try lines.append(a, try std.mem.concat(a, u8, &.{
                    if (self.* == .test_passed) theme.success else theme.muted, prefix,
                    "↳ ",
                    try presentation.singleLine(a, label, width -| 2),          theme.reset,
                }));
            },
        }
    }
};

/// Only committed, nonblank prose becomes a phase. Retain it independently
/// of the three rolling call ids so resizing can reveal previous phases.
pub const Reports = struct {
    const Report = struct {
        label: []const u8,
        succeeded: bool = false,
        unresolved: usize = 0,
    };
    const Failure = struct { key: u64, row: usize };
    pub const Rows = std.ArrayList(Report);
    rows: Rows = .empty,
    pending: std.ArrayList(Failure) = .empty,
    transition_ms: ?u64 = null,

    pub fn takeRows(self: *Reports, a: Allocator) Rows {
        const rows = self.rows;
        self.pending.deinit(a);
        self.* = .{};
        return rows;
    }

    pub fn freeRows(rows: Rows, a: Allocator) void {
        for (rows.items) |row| a.free(row.label);
        var owned = rows;
        owned.deinit(a);
    }

    pub fn clear(self: *Reports, a: Allocator) void {
        freeRows(self.takeRows(a), a);
    }

    pub fn add(self: *Reports, a: Allocator, prose: []const u8, started_ms: ?u64) !void {
        const label = try reportLabel(a, prose);
        errdefer a.free(label);
        if (label.len == 0 or self.repeatsLast(label)) {
            a.free(label);
            return;
        }
        try self.rows.append(a, .{ .label = label });
        self.transition_ms = started_ms;
    }

    fn reportLabel(a: Allocator, prose: []const u8) ![]const u8 {
        return presentation.singleLine(a, std.mem.trim(u8, prose, " \t\r\n"), 512);
    }

    fn repeatsLast(self: *const Reports, label: []const u8) bool {
        return self.rows.items.len != 0 and std.mem.eql(u8, self.rows.getLast().label, label);
    }

    pub fn observeResult(self: *Reports, a: Allocator, key: ?u64, success: bool) void {
        if (self.rows.items.len == 0) return;
        const index = self.rows.items.len - 1;
        const row = &self.rows.items[index];
        if (!success) {
            if (key) |id| {
                for (self.pending.items) |failure| {
                    if (failure.row == index and failure.key == id) return;
                }
                // Losing correlation must never erase a known failure.
                self.pending.append(a, .{ .key = id, .row = index }) catch {};
            }
            row.unresolved += 1;
            return;
        }
        row.succeeded = true;
        const id = key orelse return;
        var i = self.pending.items.len;
        while (i > 0) {
            i -= 1;
            if (self.pending.items[i].key != id) continue;
            const resolved = &self.rows.items[self.pending.swapRemove(i).row];
            resolved.unresolved -= 1;
            resolved.succeeded = true;
        }
    }

    fn render(a: Allocator, row: Report, columns: usize, active: bool, tone: []const u8) ![]const u8 {
        const marker = if (columns < 4) "" else if (row.unresolved != 0)
            theme.warning ++ "! " ++ theme.reset
        else if (active)
            theme.current_step_dot.tone ++ theme.current_step_dot.glyph ++ " " ++ theme.reset
        else if (row.succeeded)
            theme.success ++ "✓ "
        else
            theme.muted ++ "· ";
        const line = try presentation.singleLine(a, row.label, if (marker.len == 0) columns else columns - 2);
        return std.mem.concat(a, u8, &.{ marker, if (active) "" else tone, line, theme.reset });
    }

    fn appendRows(rows: []const Report, a: Allocator, lines: *Lines, columns: usize, limit: usize, current: bool, fade: ?u64) !void {
        const first = rows.len -| limit;
        const next = rows.len -| @intFromBool(current);
        for (rows[first..], first..) |row, index| {
            const tone = if (index + 1 == next) theme.phaseTone(fade) else theme.muted;
            try lines.append(a, try render(a, row, columns, index == next, tone));
        }
    }

    pub fn append(self: *const Reports, a: Allocator, lines: *Lines, columns: usize, limit: usize, now: u64) !void {
        try appendRows(self.rows.items, a, lines, columns, limit, true, if (self.transition_ms) |start| now -| start else null);
    }

    pub fn history(rows: []const Report, a: Allocator, columns: usize) ![]const []const u8 {
        var lines: Lines = .empty;
        try appendRows(rows, a, &lines, columns, rows.len, false, null);
        return lines.items;
    }

    /// Paint previous rows, returning the live row separately so only it
    /// can acknowledge the draft. A preview never mutates saved reports.
    pub fn preview(self: *const Reports, a: Allocator, lines: *Lines, columns: usize, limit: usize, prose: []const u8, fade: ?u64) ![]const u8 {
        const label = try reportLabel(a, prose);
        const rows = self.rows.items;
        const repeated = self.repeatsLast(label);
        const end = rows.len - @intFromBool(repeated);
        try appendRows(rows[0..end], a, lines, columns, limit, false, if (repeated) null else fade);
        return render(a, if (repeated) rows[end] else .{ .label = label }, columns, true, "");
    }
};
