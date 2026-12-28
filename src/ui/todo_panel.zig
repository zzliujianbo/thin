//! Timed completion and a five-item window around the current step.
const std = @import("std");
const todo = @import("../core/todo.zig");
const theme = @import("theme.zig");
const max_visible = 5;

fn mark(status: todo.Status, busy: bool) []const u8 {
    return switch (status) {
        .pending => "○",
        .in_progress => if (busy) "●" else "Ⅱ",
        .completed => "✓",
        .blocked => "!",
    };
}

fn tone(status: todo.Status) []const u8 {
    return switch (status) {
        .pending => theme.reset,
        .in_progress => theme.strong ++ theme.brand,
        .completed => theme.muted,
        .blocked => theme.failure,
    };
}

pub fn document(a: std.mem.Allocator, list: *const todo.List, busy: bool) ![]u8 {
    if (list.len == 0) return a.dupe(u8, "No Todos");
    var out = std.Io.Writer.Allocating.init(a);
    defer out.deinit();
    try out.writer.print("Todo  {d}/{d}", .{ list.completed(), list.len });
    for (list.rows[0..list.len]) |*row| try out.writer.print("\n{s} {s}", .{ mark(row.status, busy), row.text() });
    return out.toOwnedSlice();
}

pub const Panel = struct {
    list: todo.List = .{},
    collapsed: bool = false,
    done: usize = 0,
    focus: usize = 0,
    hide_at: ?u64 = null,
    busy: bool = false,

    pub fn observe(self: *Panel, list: *const todo.List, now: u64, busy: bool) bool {
        // A stopped turn cannot certify completion. Show a paused step
        // without changing the list the model committed or its saved status.
        const changed = self.busy != busy;
        self.busy = busy;
        if (self.list.eql(list)) {
            if (self.hide_at) |end| if (now >= end) {
                self.hide_at = null;
                return true;
            };
            return changed and list.len != 0 and list.rows[self.focus].status == .in_progress;
        }
        const fresh = self.list.len == 0;
        self.list = list.*;
        self.done = list.completed();
        self.hide_at = if (list.len != 0 and self.done == list.len and (!fresh or busy)) now +| 2000 else null;
        self.focus = 0;
        for (list.rows[0..list.len], 0..) |row, i| {
            if (row.status == .in_progress) {
                self.focus = i;
                break;
            }
            if (list.rows[self.focus].status == .completed) self.focus = i;
        }
        return true;
    }

    pub fn desired(self: *const Panel) usize {
        if (self.hide_at != null) return 1;
        if (self.done == self.list.len) return 0;
        return if (self.collapsed) 1 else 1 + @min(max_visible, self.list.len);
    }

    const Line = struct { text: []const u8, color: []const u8 };
    pub fn line(self: *const Panel, a: std.mem.Allocator, index: usize, height: usize) !Line {
        const total = self.list.len;
        if (self.done == total) return .{ .text = try std.fmt.allocPrint(a, "✓ Todo  {d}/{d}", .{ total, total }), .color = theme.success };
        if (height == 1) {
            const row = &self.list.rows[self.focus];
            return .{ .text = try std.fmt.allocPrint(a, "Todo  {d}/{d}  {s} {s}", .{ self.done, total, mark(row.status, self.busy), row.text() }), .color = tone(row.status) };
        }
        const first = @min(self.focus -| (max_visible / 2), total -| max_visible);
        if (index == 0) return .{
            .text = if (total > max_visible)
                try std.fmt.allocPrint(a, "Todo  {d}/{d}  ·  {d}–{d}  ·  /todo", .{ self.done, total, first + 1, first + max_visible })
            else
                try std.fmt.allocPrint(a, "Todo  {d}/{d}", .{ self.done, total }),
            .color = theme.strong,
        };
        const row = &self.list.rows[first + index - 1];
        return .{ .text = try std.fmt.allocPrint(a, "{s} {s}", .{ mark(row.status, self.busy), row.text() }), .color = tone(row.status) };
    }
};
