//! Per-task progress reports and the latest safe tool result preview.
const std = @import("std");
const Edit = @import("../util/tool_observations.zig").Edit;
const presentation = @import("presentation.zig");
const theme = @import("theme.zig");
const Allocator = std.mem.Allocator;
const Lines = std.ArrayList([]const u8);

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
        outcome: enum { unknown, success, attention } = .unknown,
    };
    rows: std.ArrayList(Report) = .empty,

    pub fn clear(self: *Reports, a: Allocator) void {
        for (self.rows.items) |row| a.free(row.label);
        self.rows.deinit(a);
        self.* = .{};
    }

    pub fn add(self: *Reports, a: Allocator, prose: []const u8) !void {
        const label = try reportLabel(a, prose);
        errdefer a.free(label);
        if (label.len == 0 or self.repeatsLast(label)) {
            a.free(label);
            return;
        }
        try self.rows.append(a, .{ .label = label });
    }

    fn reportLabel(a: Allocator, prose: []const u8) ![]const u8 {
        return presentation.singleLine(a, std.mem.trim(u8, prose, " \t\r\n"), 512);
    }

    fn repeatsLast(self: *const Reports, label: []const u8) bool {
        return self.rows.items.len != 0 and std.mem.eql(u8, self.rows.getLast().label, label);
    }

    pub fn observeResult(self: *Reports, success: bool) void {
        if (self.rows.items.len == 0) return;
        const row = &self.rows.items[self.rows.items.len - 1];
        if (!success) row.outcome = .attention else if (row.outcome == .unknown) row.outcome = .success;
    }

    fn render(a: Allocator, row: Report, columns: usize, active: bool) ![]const u8 {
        const marker = if (columns < 4) "" else if (active) theme.prompt_marker ++ "● " ++ theme.reset else switch (row.outcome) {
            .success => theme.success ++ "✓ ",
            .attention => theme.warning ++ "! ",
            .unknown => theme.muted ++ "· ",
        };
        const line = try presentation.singleLine(a, row.label, if (marker.len == 0) columns else columns - 2);
        return std.mem.concat(a, u8, &.{ marker, if (active) "" else theme.muted, line, theme.reset });
    }

    fn appendRows(rows: []const Report, a: Allocator, lines: *Lines, columns: usize, limit: usize, current: bool) !void {
        const first = rows.len -| limit;
        for (rows[first..], first..) |row, index|
            try lines.append(a, try render(a, row, columns, current and index + 1 == rows.len));
    }

    pub fn append(self: *const Reports, a: Allocator, lines: *Lines, columns: usize, limit: usize) !void {
        try appendRows(self.rows.items, a, lines, columns, limit, true);
    }

    /// Paint previous rows, returning the live row separately so only it
    /// can acknowledge the draft. A preview never mutates saved reports.
    pub fn preview(self: *const Reports, a: Allocator, lines: *Lines, columns: usize, limit: usize, prose: []const u8) ![]const u8 {
        const label = try reportLabel(a, prose);
        const rows = self.rows.items;
        const end = rows.len - @intFromBool(self.repeatsLast(label));
        try appendRows(rows[0..end], a, lines, columns, limit, false);
        return render(a, .{ .label = label }, columns, true);
    }
};
