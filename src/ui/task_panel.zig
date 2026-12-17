//! Layout and bounded snapshots of child task rows. The caller owns frame acknowledgement.
const std = @import("std");
const text = @import("text.zig");
const subagent_status = @import("../core/subagent_status.zig");
const Io = std.Io;
const theme = @import("theme.zig");
const presentation = @import("presentation.zig");
const statusGlyph = presentation.statusGlyph;
const elapsedSeconds = @import("elapsed.zig").elapsedSeconds;
pub const View = struct { rows: []const subagent_status.Row, available: bool };

// One bounded title or detail, plus ID, phase, elapsed time and unread count.
pub const TaskLineBuffer = [@sizeOf(subagent_status.Text) + 128]u8;

pub fn taskHeight(row: *const subagent_status.Row) usize {
    return switch (row.phase) {
        .running, .stopping => 2,
        else => 1,
    };
}

/// Keep unread and phase ahead of a long title. Record the generated marker's
/// byte offset so a matching bullet in the task name keeps its own color.
fn writeTask(w: *Io.Writer, lines: *TaskBand.Lines, columns: usize, now: u64) !void {
    const row = &lines.rows[lines.item];
    var id_buf: [24]u8 = undefined;
    var unread_buf: [32]u8 = undefined;
    var elapsed_buf: [32]u8 = undefined;
    const id = std.fmt.bufPrint(&id_buf, "#{d}", .{row.id}) catch unreachable;
    const unread = if (row.unread == 0) "" else std.fmt.bufPrint(&unread_buf, " · {d} unread", .{row.unread}) catch unreachable;
    const phase = @tagName(row.phase);
    const active = taskHeight(row) == 2;
    const ms = if (!active) row.duration_ms else if (lines.available and row.started_ms != null) now -| row.started_ms.? else null;
    const elapsed = if (ms) |value| elapsedSeconds(&elapsed_buf, value) else "";
    const room = columns -| (id.len + 3 + phase.len + text.width(unread));
    const show_time = elapsed.len != 0 and room >= 3 + elapsed.len;
    const name_room = if (show_time) room - 3 - elapsed.len else room;
    const name = row.name.slice()[0..text.fitBytes(row.name.slice(), name_room -| 1)];
    try w.writeAll(id);
    if (name.len != 0) try w.print(" {s}", .{name});
    try w.writeByte(' ');
    if (lines.available and row.phase == .running) lines.marker_offset = w.end;
    try w.print("{s} {s}", .{ if (lines.marker_offset != null) presentation.running_glyph else "·", phase });
    if (show_time) try w.print(" · {s}", .{elapsed});
    try w.writeAll(unread);
    if (active and show_time) lines.live_clock = true;
}

fn writeTaskDetail(w: *Io.Writer, row: *const subagent_status.Row, cols: usize, now: ?u64) !bool {
    const detail = row.detail.slice();
    if (detail.len == 0) return false;
    const prefix = "  ↳ ";
    try w.writeAll(prefix);
    if (row.phase == .running and now != null) if (row.tool_started_ms) |start| {
        var buf: [32]u8 = undefined;
        const elapsed = elapsedSeconds(&buf, now.? -| start);
        const keep = text.fitBytes(detail, cols -| (text.width(prefix ++ " · ") + elapsed.len));
        if (keep != 0) {
            try w.print("{s} · {s}", .{ detail[0..keep], elapsed });
            return true;
        }
    };
    try w.writeAll(detail);
    return false;
}

pub fn marker(kind: subagent_status.Note.Kind) []const u8 {
    return switch (kind) {
        .success => statusGlyph(.success),
        .failed => statusGlyph(.failed),
        .canceled => statusGlyph(.canceled),
        .text => "›",
        .output => "  ↳",
    };
}

fn noteTone(kind: subagent_status.Note.Kind) []const u8 {
    return switch (kind) {
        .success => theme.success,
        .failed => theme.failure,
        .canceled => theme.muted,
        .text => theme.live_text,
        .output => theme.muted,
    };
}

/// Prefer a whole task over extra history. When the terminal is crowded
/// the same two-line entry continues to work with PgUp/PgDn.
fn limitFor(total: usize) usize {
    return if (total == 1) 6 else if (total == 2) 5 else if (total <= 4) 3 else 2;
}

const Parts = struct {
    start: usize,
    notes: usize,
    detail: bool,
    live: bool,
    fn height(p: Parts) usize {
        return 1 + p.notes + @as(usize, @intFromBool(p.live)) + @as(usize, @intFromBool(p.detail));
    }
};

fn parts(row: *const subagent_status.Row, limit: usize, total: usize) Parts {
    const active = taskHeight(row) == 2;
    const data = &row.activity;
    var room = limit - 1;
    const waiting = row.waiting_for_model;
    const detail = active and (!waiting or (data.live.len == 0 and data.count == 0));
    if (detail) room -= 1;
    const live = room > 0 and data.live.len != 0 and (active or total < 5);
    if (live) room -= 1;
    var start = data.count;
    if (active) {
        var commands: usize = 0;
        const max_commands: usize = if (total == 1) 3 else if (total == 2) 2 else 1;
        while (start != 0 and room != 0) {
            const last = data.recent[start - 1].kind;
            if (last == .output and room == 1) break;
            if (last != .output and last != .text) {
                if (commands == max_commands) break;
                commands += 1;
            }
            start -= 1;
            room -= 1;
        }
        // When only one slot is available, keep the action with its outcome.
        if (start == data.count and room != 0 and start >= 2 and data.recent[start - 1].kind == .output)
            return .{ .start = start - 2, .notes = 1, .detail = detail, .live = live };
    }
    return .{ .start = start, .notes = data.count - start, .detail = detail, .live = live };
}

pub const TaskBand = struct {
    top: usize = 0,
    shown: usize = 0, // logical tasks, independent of their rendered heights
    total: usize = 0,
    body: usize = 0, // physical rows, excluding the pager hint
    capacity: usize = 0,
    hint: bool = false,
    limit: usize = 2,
    heading: bool = false,

    pub fn count(self: TaskBand) usize {
        return self.body + @as(usize, @intFromBool(self.hint)) + @as(usize, @intFromBool(self.heading));
    }

    pub fn lines(self: TaskBand, window: TaskWindow) Lines {
        return .{ .band = self, .available = window.available, .rows = if (self.shown == 0) &.{} else window.rows[self.top - window.first ..][0..self.shown] };
    }

    const Lines = struct {
        band: TaskBand,
        available: bool,
        rows: []const subagent_status.Row,
        item: usize = 0,
        emitted: usize = 0,
        part: usize = 0,
        tone: []const u8 = theme.muted,
        marker_offset: ?usize = null,
        show_reasoning: bool = true,
        live_clock: bool = false,

        pub fn next(self: *Lines, buf: []u8, cols: usize, now: u64) []const u8 {
            var w = Io.Writer.fixed(buf);
            self.tone = theme.muted;
            self.marker_offset = null;
            if (self.band.heading and self.emitted == 0) {
                var active: usize = 0;
                for (self.rows) |*child| if (taskHeight(child) == 2) {
                    active += 1;
                };
                w.print("Subagents · {d} active · {d} finished", .{ active, self.rows.len - active }) catch unreachable;
            } else if (self.band.hint and self.emitted + 1 == self.band.count()) {
                w.print("PgUp/PgDn · {d}–{d}/{d}", .{ self.band.top + 1, self.band.top + self.band.shown, self.band.total }) catch unreachable;
            } else {
                const row = &self.rows[self.item];
                const layout = parts(row, self.band.limit, self.band.total);
                if (self.part == 0) {
                    self.tone = theme.tool_name;
                    writeTask(&w, self, cols, now) catch unreachable;
                } else if (self.part <= layout.notes) {
                    const note = &row.activity.recent[layout.start + self.part - 1];
                    self.tone = noteTone(note.kind);
                    w.print("  {s} {s}", .{ marker(note.kind), note.text.slice() }) catch unreachable;
                } else if (layout.detail and self.part == layout.notes + 1) {
                    const ticking = writeTaskDetail(&w, row, cols, if (self.available) now else null) catch unreachable;
                    self.tone = if (row.tool_started_ms != null) theme.tool_name else theme.muted;
                    self.live_clock = self.live_clock or ticking;
                } else if (row.activity.thinking and !self.show_reasoning) {
                    w.writeAll("  ↳ Waiting for model response") catch unreachable;
                } else {
                    self.tone = if (row.activity.thinking) theme.thinking else theme.live_text;
                    const value = row.activity.live.slice();
                    const prefix = "  ↳ ";
                    w.writeAll(prefix) catch unreachable;
                    const room = cols -| text.width(prefix);
                    if (taskHeight(row) == 2 and text.width(value) > room) {
                        // Follow the latest wrapped segment of an active stream.
                        var tail = value;
                        while (tail.len != 0) {
                            const n = text.fitBytes(tail, @max(2, room));
                            if (n == 0 or n == tail.len) break;
                            tail = tail[n..];
                        }
                        w.writeAll(tail) catch unreachable;
                    } else w.writeAll(value) catch unreachable;
                }
                self.part += 1;
                if (self.part == layout.height()) {
                    self.part = 0;
                    self.item += 1;
                }
            }
            self.emitted += 1;
            const bytes = w.buffered();
            return bytes[0..text.fitBytes(bytes, cols)];
        }
    };
};

// Read the borrowed view once. Later layout (and its callbacks) may refresh
// the backend. Keep only the rows reachable from this offset at this height,
// including the preceding suffix when the last page grows on resize.
pub const TaskWindow = struct {
    rows: []const subagent_status.Row = &.{},
    first: usize = 0,
    total: usize = 0,
    height: usize = 0,

    available: bool = false,

    pub fn capture(a: std.mem.Allocator, view: View, wanted: usize, height: usize) !TaskWindow {
        const rows = view.rows;
        const first = @min(wanted, rows.len -| height);
        const end = @min(rows.len, wanted +| height);
        return .{ .rows = try a.dupe(subagent_status.Row, rows[first..end]), .first = first, .total = rows.len, .height = height, .available = view.available };
    }

    pub fn borrow(view: View) TaskWindow {
        const rows = view.rows;
        return .{ .rows = rows, .total = rows.len, .height = rows.len, .available = view.available };
    }

    pub fn row(self: TaskWindow, index: usize) *const subagent_status.Row {
        return &self.rows[index - self.first];
    }

    pub fn footprint(self: TaskWindow, budget: usize) usize {
        if (self.total >= budget) return budget;
        var used: usize = 0;
        for (self.rows) |*child| used += parts(child, limitFor(self.total), self.total).height();
        return @min(budget, used + @as(usize, @intFromBool(self.hasHeading())));
    }

    fn hasHeading(self: TaskWindow) bool {
        return self.rows.len != 0 and self.rows[0].activity.model.len != 0;
    }

    pub fn fit(self: TaskWindow, budget: usize, wanted: usize) TaskBand {
        if (budget == 0 or self.total == 0) return .{};
        // Only count the entire registry when it is at most a viewport long.
        const limit = @max(2, @min(limitFor(self.total), budget / self.total));
        var needed: usize = 0;
        if (self.total <= budget) for (self.rows) |*child| {
            needed += parts(child, limit, self.total).height();
        };
        const overflow = self.total > budget or needed > budget;
        const heading = !overflow and needed < budget and self.hasHeading();
        var top = if (overflow) @min(wanted, self.total - 1) else 0;
        // A pager hint may use spare space, never the current task's detail.
        // Paging itself follows the ACKed logical range, not this decoration.
        const hint = overflow and budget > taskHeight(self.row(top));
        const capacity = budget - @intFromBool(hint or heading);
        var end = top;
        var used: usize = 0;
        while (end < self.total and used < capacity) : (end += 1) {
            const height = parts(self.row(end), limit, self.total).height();
            if (height > capacity - used and end != top) break;
            used += @min(height, capacity - used);
        }
        // Anchor the last page to the end, including after shrink/resize.
        while (end == self.total and top != 0 and used < capacity) {
            const height = parts(self.row(top - 1), limit, self.total).height();
            if (height > capacity - used) break;
            used += height;
            top -= 1;
        }
        return .{ .top = top, .shown = end - top, .total = self.total, .body = used, .capacity = capacity, .hint = hint, .limit = limit, .heading = heading };
    }

    pub fn visibleHash(self: TaskWindow, band: TaskBand, cols: usize, now: u64) u64 {
        var hash = std.hash.Wyhash.init(0);
        var buf: TaskLineBuffer = undefined;
        var lines = band.lines(self);
        for (0..band.count()) |_| {
            hash.update(lines.next(&buf, cols, now));
            hash.update(lines.tone);
            hash.update("\n");
        }
        return hash.final();
    }

    pub fn unchanged(self: TaskWindow, current: TaskWindow, wanted: usize, budget: usize, cols: usize, now: u64) bool {
        if (@min(wanted, self.total -| budget) < self.first or @min(self.total, wanted +| budget) > self.first + self.rows.len) return false;
        const old = self.fit(budget, wanted);
        const next = current.fit(budget, wanted);
        if (old.count() != next.count() or old.shown != next.shown or old.hint != next.hint or old.heading != next.heading or old.limit != next.limit) return false;
        // Even without a hint the acknowledged range authorizes page keys.
        if (old.top != next.top or old.total != next.total) return false;
        for (0..old.shown) |i| {
            if (self.available != current.available or !std.meta.eql(self.row(old.top + i).*, current.row(next.top + i).*))
                return self.visibleHash(old, cols, now) == current.visibleHash(next, cols, now);
        }
        return true;
    }
};
