//! A small, reversible summary of calls outside the live tool window.
//! No history records, commands, paths or result bodies are retained here.
const std = @import("std");
const stats = @import("../util/line_stats.zig");
const Edit = @import("../util/tool_observations.zig").Edit;
const tools = @import("../presentation/tools.zig");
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

const Group = enum { read, edit, search, test_command, shell, tool };

pub const Fact = struct {
    group: Group,
    ok: bool,
    read: ?u64 = null,
    changes: ?stats.Changes = null,

    pub fn from(kind: tools.Kind, result: *const @import("../core/tool_execution.zig").Execution, outcome: tools.Outcome) Fact {
        const file = result.file_stats orelse stats.File{};
        return .{
            .group = switch (kind) {
                .read => .read,
                .write, .edit => .edit,
                .bash => if (result.test_passed != null) .test_command else if (result.search_count != null) .search else .shell,
                .memory => if (result.search_count != null) .search else .tool,
                else => .tool,
            },
            .ok = outcome == .success,
            .read = file.read,
            .changes = file.changes,
        };
    }
};

const Summary = struct {
    group: Group,
    count: u32 = 0,
    unsuccessful: u32 = 0,
    complete: bool = true,
    read: u64 = 0,
    changes: stats.Changes = .{},

    fn add(self: *Summary, fact: Fact) void {
        self.count +|= 1;
        if (!fact.ok) {
            self.unsuccessful +|= 1;
            return;
        }
        switch (fact.group) {
            .read => if (fact.read) |n| {
                self.read +|= n;
            } else {
                self.complete = false;
            },
            .edit => if (fact.changes) |c| {
                self.changes.modified +|= c.modified;
                self.changes.added +|= c.added;
                self.changes.removed +|= c.removed;
            } else {
                self.complete = false;
            },
            else => {},
        }
    }

    fn line(self: *const Summary, a: Allocator, columns: usize, zh: bool) ![]const u8 {
        const label: []const u8 = switch (self.group) {
            .read => if (zh) "读取文件" else "File reads",
            .edit => if (zh) "修改文件" else "File edits",
            .search => if (zh) "搜索" else "Searches",
            .test_command => if (zh) "测试命令" else "Test commands",
            .shell => if (zh) "命令调用" else "Shell calls",
            .tool => if (zh) "工具调用" else "Tool calls",
        };
        var buf: [192]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        if (zh) try w.print("{s} {d} 次", .{ label, self.count }) else try w.print("{s} · {d}", .{ label, self.count });
        if (self.unsuccessful != 0) {
            if (zh) try w.print(" · {d} 次未成功", .{self.unsuccessful}) else try w.print(" · {d} unsuccessful", .{self.unsuccessful});
        } else if (self.complete) switch (self.group) {
            .read => if (zh) try w.print(" · {d} 行", .{self.read}) else try w.print(" · {d} lines", .{self.read}),
            .edit => try w.print(" · ~{d} +{d} -{d}", .{ self.changes.modified, self.changes.added, self.changes.removed }),
            else => {},
        };
        return std.mem.concat(a, u8, &.{
            if (self.unsuccessful == 0) theme.success ++ "✓ " else theme.warning ++ "! ",
            theme.muted,
            try presentation.singleLine(a, w.buffered(), columns -| 2),
            theme.reset,
        });
    }
};

pub const History = struct {
    groups: [2]Summary = undefined,
    len: usize = 0,
    boundary: bool = false,

    pub fn fold(self: *History, fact: Fact) void {
        if (self.len == 0 or self.boundary or self.groups[self.len - 1].group != fact.group) {
            if (self.len == self.groups.len) {
                self.groups[0] = self.groups[1];
                self.len -= 1;
            }
            self.groups[self.len] = .{ .group = fact.group };
            self.len += 1;
            self.boundary = false;
        }
        self.groups[self.len - 1].add(fact);
    }

    pub fn append(self: *const History, a: Allocator, lines: *Lines, budget: usize, columns: usize, zh: bool) !usize {
        // One rollover alone isn't a useful summary. Keep the first transition
        // from thinking to preview and completion at a stable height.
        if (self.len == 1 and self.groups[0].count == 1 and !self.boundary) return 0;
        const count = @min(self.len, budget);
        for (self.groups[self.len - count .. self.len]) |*group| try lines.append(a, try group.line(a, columns, zh));
        return count;
    }
};
