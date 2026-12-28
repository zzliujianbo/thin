//! Background previews and scrollable snapshots for /jobs, /agents and /usage.
const std = @import("std");
const text = @import("text.zig");
const markdown = @import("markdown.zig");
const presentation = @import("presentation.zig");
const shared = @import("../presentation.zig");
const background_status = @import("../core/background_status.zig");
const elapsedSeconds = @import("elapsed.zig").elapsedSeconds;

pub const DetailKind = enum { jobs, usage, agents, memory, todo };
pub const BackgroundLine = struct {
    text: []const u8,
    next_change_ms: ?u16 = null,
};

/// Frame-owned prefix in launch order. `total` includes jobs outside the
/// captured viewport; /jobs is the explicit full list, not a polling source.
pub const BackgroundWindow = struct {
    jobs: []const background_status.Job,
    total: usize,

    pub fn desired(self: BackgroundWindow) usize {
        if (self.total == 0 or self.jobs.len == 0) return @intFromBool(self.total != 0);
        return 1 + self.jobs.len + @intFromBool(self.jobs.len < self.total);
    }

    pub fn line(self: BackgroundWindow, clock_ms: u64, columns: usize, a: std.mem.Allocator, index: usize, count: usize) !BackgroundLine {
        if (count == 1) return .{ .text = try std.fmt.allocPrint(a, "{d} background {s} · /jobs", .{ self.total, if (self.total == 1) "job" else "jobs" }) };
        if (index == 0) return .{ .text = try std.fmt.allocPrint(a, "Background · {d} active", .{self.total}) };
        if (index == count - 1 and count - 1 < self.total)
            return .{ .text = try std.fmt.allocPrint(a, "  +{d} more · /jobs", .{self.total - (count - 2)}) };
        return backgroundJobLine(clock_ms, columns, a, self.jobs[index - 1]);
    }
};

/// One explicit, read-only owner snapshot. Wrap protected display captions once
/// per terminal width; scrolling and animation never query the owner again.
pub const JobsPanel = struct {
    memory_choice: ?usize = null,
    kind: DetailKind = .jobs,
    epoch: u64 = 0,
    session_id: ?[32]u8 = null,
    launcher: ?[]u8 = null,
    ticket: ?u64 = null,
    document: ?[]u8 = null,
    wrapped: ?markdown.Rendered = null,
    columns: usize = 0,
    top: usize = 0,
    page: usize = 1,

    pub fn loadTodos(self: *JobsPanel, a: std.mem.Allocator, list: *const @import("../core/todo.zig").List, busy: bool) !void {
        const next = try @import("todo_panel.zig").document(a, list, busy);
        if (self.wrapped) |old| markdown.release(a, old);
        self.wrapped = null;
        if (self.document) |old| a.free(old);
        self.document = next;
    }

    pub fn load(self: *JobsPanel, a: std.mem.Allocator, jobs: []const background_status.Job, now: u64) !void {
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        if (jobs.len == 0) try out.writer.writeAll("No running background jobs");
        for (jobs, 0..) |*job, i| {
            if (i != 0) try out.writer.writeByte('\n');
            try out.writer.print("{s} · ", .{job.id.slice()});
            try shared.activity.formatDuration(&out.writer, now -| job.started_ms);
            try out.writer.print(" · {s}", .{job.command.slice()});
        }
        self.document = try out.toOwnedSlice();
    }

    pub fn loadAgents(self: *JobsPanel, a: std.mem.Allocator, view: @import("../core/subagent_status.zig").View, now: u64) !void {
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        const w = &out.writer;
        if (view.rows.len + view.archive.len == 0) try w.writeAll("No subagents in this session");
        for (0..view.rows.len + view.archive.len) |index| {
            const row = if (index < view.rows.len) &view.rows[index] else &view.archive[view.archive.len - 1 - (index - view.rows.len)];
            if (index != 0) try w.writeAll("\n\n");
            try w.print("#{d} {s} · {s}", .{ row.id, row.name.slice(), @tagName(row.phase) });
            if (row.duration_ms orelse if (row.started_ms) |start| now -| start else null) |ms| {
                try w.writeAll(" · ");
                try shared.activity.formatDuration(w, ms);
            }
            const data = &row.activity;
            if (data.model.len > 0) try w.print(" · {s}", .{data.model.slice()});
            if (data.task.len > 0 and !std.mem.eql(u8, data.task.slice(), row.name.slice())) try w.print("\n  {s}", .{data.task.slice()});
            if (data.omitted) try w.writeAll("\n  … earlier activity omitted");
            for (data.recent[0..data.count]) |*note| {
                try w.print("\n  {s} {s}", .{ @import("task_panel.zig").marker(note.kind), note.text.slice() });
            }
            if (data.live.len != 0 and !data.thinking) {
                try w.print("\n  ↳ {s}", .{data.live.slice()});
            } else if (row.detail.len != 0) try w.print("\n  ↳ {s}", .{row.detail.slice()});
        }
        self.document = try out.toOwnedSlice();
    }

    pub fn setMemoryChoice(self: *JobsPanel, a: std.mem.Allocator, selected: usize) void {
        self.memory_choice = selected;
        if (self.wrapped) |old| markdown.release(a, old);
        self.wrapped = null;
        const doc = self.document orelse return;
        var lines = std.mem.splitScalar(u8, doc, '\n');
        var pos: usize = 0;
        var line: usize = 0;
        while (lines.next()) |value| : (line += 1) {
            const first = @import("memory_panel.zig").first_row;
            if (line >= first and value.len > 0) doc[pos] = if (line == selected + first) '>' else ' ';
            pos += value.len + 1;
        }
    }

    pub fn rows(self: *JobsPanel, a: std.mem.Allocator, cols: usize, limit: usize) ![]const []const u8 {
        if (limit == 0) return &.{};
        const document = self.document orelse return &.{"Loading..."};
        if (self.wrapped == null or cols != self.columns) {
            const wrapped = try markdown.render(a, document, .{ .columns = @max(1, cols), .max_lines = null, .markdown = false, .ansi = false });
            if (self.wrapped) |old| markdown.release(a, old);
            self.wrapped = wrapped;
            self.columns = cols;
        }
        const all = self.wrapped.?.lines;
        self.page = @min(limit, @min(10, all.len));
        self.top = @min(self.top, all.len - self.page);
        if (self.memory_choice != null) for (all, 0..) |line, i| {
            if (std.mem.startsWith(u8, line, ">")) {
                self.top = std.math.clamp(self.top, i + 1 -| self.page, i);
                break;
            }
        };
        return all[self.top..][0..self.page];
    }

    pub fn deinit(self: *JobsPanel, a: std.mem.Allocator) void {
        if (self.wrapped) |wrapped| markdown.release(a, wrapped);
        if (self.document) |doc| a.free(doc);
        if (self.launcher) |path| a.free(path);
    }
};

/// Keep the command and elapsed time legible; IDs belong in /jobs.
pub fn backgroundJobLine(clock_ms: u64, columns: usize, a: std.mem.Allocator, job: background_status.Job) !BackgroundLine {
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    const name = background_status.displayName(&job.id, &job.command);
    const indent = "  ";
    try out.writer.writeAll(indent);
    var buf: [32]u8 = undefined;
    const ms = clock_ms -| job.started_ms;
    const elapsed = elapsedSeconds(&buf, ms);
    const room = columns -| 1 -| indent.len;
    const suffix_cols = elapsed.len + 2;
    const show_elapsed = room >= suffix_cols + @min(12, text.width(name.slice()));
    const command = try presentation.singleLine(a, name.slice(), if (show_elapsed) room - suffix_cols else room);
    defer a.free(command);
    try out.writer.writeAll(command);
    if (show_elapsed) {
        try out.writer.splatByteAll(' ', room - text.width(command) - elapsed.len);
        try out.writer.writeAll(elapsed);
    }
    return .{ .text = try out.toOwnedSlice(), .next_change_ms = if (show_elapsed) @intCast(1000 - ms % 1000) else null };
}
