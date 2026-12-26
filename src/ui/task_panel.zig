//! Layout and bounded snapshots of child task rows. The caller owns frame acknowledgement.
const std = @import("std");
const text = @import("text.zig");
const subagent_status = @import("../core/subagent_status.zig");
const Io = std.Io;
const theme = @import("theme.zig");
const PanelMotion = @import("frame_renderer.zig").PanelMotion;
const statusGlyph = @import("presentation.zig").statusGlyph;
const elapsedSeconds = @import("elapsed.zig").elapsedSeconds;
const Row = subagent_status.Row;
pub const View = struct { rows: []const Row, available: bool };

// Space for a bounded title, status, unread count and clock padding.
pub const TaskLineBuffer = [@sizeOf(subagent_status.Text) + 128 + 512]u8;

fn active(row: *const Row) bool {
    return row.phase == .running or row.phase == .stopping;
}

pub fn taskHeight(row: *const Row) usize {
    return switch (row.phase) {
        .running, .stopping => 2,
        .failed, .blocked, .interrupted => if (row.detail.len != 0 or row.activity.live.len != 0) 2 else 1,
        else => 1,
    };
}

fn clipped(w: *Io.Writer, value: []const u8, cols: usize) !void {
    if (text.fitBytes(value, cols) == value.len) return w.writeAll(value);
    if (cols == 0) return;
    try w.writeAll(value[0..text.fitBytes(value, cols - 1)]);
    try w.writeAll("…");
}

// Keep ID, exceptional states and unread counts ahead of long names.
fn writeTask(w: *Io.Writer, lines: *TaskBand.Lines, columns: usize, now: u64) !void {
    const row = &lines.rows[lines.item];
    const connected = lines.available;
    const running = row.phase == .running and connected;
    const glyph: []const u8 = switch (row.phase) {
        .running => if (connected) "◦" else "·",
        .completed => statusGlyph(.success),
        .failed => statusGlyph(.failed),
        .canceled => statusGlyph(.canceled),
        .stopping, .blocked, .interrupted => "!",
    };
    const pulse = running and row.started_ms != null and columns >= 3;
    lines.tone = switch (row.phase) {
        .running => if (pulse and lines.animations) theme.neutralPulse(now, row.id) else theme.muted,
        .completed => if (columns >= 3) lines.checkTone(now) else theme.success,
        .failed => theme.failure,
        .canceled => theme.muted,
        .stopping, .blocked, .interrupted => theme.warning,
    };
    if (pulse) lines.wakeAfter(theme.panelWaitMs(now));
    try w.print("  {s} ", .{glyph});
    const begin = w.end;
    try w.print("#{d}", .{row.id});
    var suffix_buf: [64]u8 = undefined;
    var suffix = Io.Writer.fixed(&suffix_buf);
    if (row.phase == .running and !connected) {
        try suffix.writeAll(" · offline");
    } else if (row.phase != .running and row.phase != .completed) {
        try suffix.print(" · {s}", .{@tagName(row.phase)});
    }
    if (row.unread != 0) try suffix.print(" · {d} unread", .{row.unread});
    const ms = if (!active(row)) row.duration_ms else if (connected and row.started_ms != null) now -| row.started_ms.? else null;
    var elapsed_buf: [32]u8 = undefined;
    const elapsed = if (ms) |value| elapsedSeconds(&elapsed_buf, value) else "";
    const room = columns -| (text.width(w.buffered()) + text.width(suffix.buffered()));
    const show_time = elapsed.len != 0 and room >= elapsed.len + 2 + @min(5, text.width(row.name.slice()) + 1);
    const name_room = if (show_time) room - 2 - elapsed.len else room;
    if (name_room > 1 and row.name.len != 0) {
        try w.writeByte(' ');
        try clipped(w, row.name.slice(), name_room - 1);
    }
    try w.writeAll(suffix.buffered());
    const end = w.end;
    if (show_time) {
        try w.splatByteAll(' ', columns - text.width(w.buffered()) - elapsed.len);
        try w.writeAll(elapsed);
        if (active(row)) lines.wakeAfter(1000 - ms.? % 1000);
    }
    lines.title = .{ .begin = begin, .end = end };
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

// The stream is a bounded UTF-8 suffix. Prefer a complete sentence over
// following the last screen-width fragment as each character arrives.
fn sentence(value: []const u8) ?[]const u8 {
    var start: usize = 0;
    var last: ?[]const u8 = null;
    var pos: usize = 0;
    while (pos < value.len) {
        const end = text.nextCluster(value, pos, 0).end;
        const glyph = value[pos..end];
        pos = end;
        const latin = glyph.len == 1 and std.mem.indexOfScalar(u8, ".!?", glyph[0]) != null;
        if (latin) {
            if (end != value.len and value[end] != ' ') continue;
        } else if (!std.mem.eql(u8, glyph, "。") and !std.mem.eql(u8, glyph, "！") and !std.mem.eql(u8, glyph, "？")) continue;
        const part = std.mem.trim(u8, value[start..end], " ");
        start = end;
        if (std.mem.startsWith(u8, part, "…")) continue;
        if (text.width(part) >= 6 and (!latin or std.mem.indexOfScalar(u8, part, ' ') != null)) last = part;
    }
    return last;
}

// Only shorten the already screened display caption. /agents keeps the
// original path, exit status and precise execution time.
fn compactAction(w: *Io.Writer, caption: []const u8, success: bool) !void {
    var value = caption;
    var time: []const u8 = "";
    if (success) {
        const sep = " · ";
        if (std.mem.lastIndexOf(u8, value, sep)) |i| {
            const part = value[i + sep.len ..];
            if (part.len >= 2 and std.ascii.isDigit(part[0]) and part[part.len - 1] == 's' and
                std.mem.findNone(u8, part[0 .. part.len - 1], "0123456789.m") == null)
            {
                if (!std.mem.endsWith(u8, part, "ms")) time = value[i..];
                value = value[0..i];
            }
        }
        const ok = " · exit 0";
        if (std.mem.endsWith(u8, value, ok)) value = value[0 .. value.len - ok.len];
    }
    for ([_][]const u8{ "read image ", "read ", "write ", "edit " }) |prefix| {
        if (!std.mem.startsWith(u8, value, prefix)) continue;
        const path = value[prefix.len..];
        const stop = std.mem.indexOf(u8, path, " · ") orelse path.len;
        try w.writeAll(prefix);
        try w.writeAll(std.fs.path.basename(path[0..stop]));
        try w.writeAll(path[stop..]);
        return w.writeAll(time);
    }
    try w.writeAll(value);
    try w.writeAll(time);
}

fn lastAction(row: *const Row) ?*const subagent_status.Note {
    var i = row.activity.count;
    while (i != 0) {
        i -= 1;
        const note = &row.activity.recent[i];
        if (note.kind != .text and note.kind != .output) return note;
    }
    return null;
}

fn writeDetail(w: *Io.Writer, lines: *TaskBand.Lines, cols: usize, now: u64) !void {
    const row = &lines.rows[lines.item];
    const data = &row.activity;
    const animate = lines.available and row.phase == .running and row.started_ms != null;
    var detail = row.detail.slice();
    const indent = "    ↳ ";
    if (!active(row)) {
        lines.tone = if (row.phase == .failed) theme.failure else theme.warning;
        if (row.phase == .blocked and data.live.len != 0) detail = data.live.slice();
        try w.writeAll(indent);
        return clipped(w, detail, cols -| text.width(indent));
    }
    var action_buf: [512]u8 = undefined;
    var action = Io.Writer.fixed(&action_buf);
    if (!row.waiting_for_model and detail.len != 0) {
        const prefix = "Running: ";
        if (std.mem.startsWith(u8, detail, prefix)) detail = detail[prefix.len..];
        try compactAction(&action, detail, false);
        try w.writeAll(indent);
        var room = cols -| text.width(indent);
        var timer_buf: [32]u8 = undefined;
        var timer: []const u8 = "";
        if (lines.available and row.phase == .running) if (row.tool_started_ms) |start| {
            const ms = now -| start;
            const elapsed = elapsedSeconds(&timer_buf, ms);
            if (room >= elapsed.len + 6) {
                lines.wakeAfter(1000 - ms % 1000);
                if (ms >= 1000) {
                    timer = elapsed;
                    room -= 3 + elapsed.len;
                }
            }
        };
        try clipped(w, action.buffered(), room);
        if (animate and row.tool_started_ms != null and room >= 3 and w.end > indent.len)
            lines.motion = .{ .action = .{ .phase = theme.panelPhase(now, row.id), .end = w.end } };
        if (timer.len != 0) try w.print(" · {s}", .{timer});
        return;
    }
    if (row.phase == .stopping) return;
    if (lastAction(row)) |note| action_note: {
        try compactAction(&action, note.text.slice(), note.kind == .success);
        if (note.kind == .success and (std.mem.eql(u8, action.buffered(), "bash") or std.mem.eql(u8, action.buffered(), "tool"))) break :action_note;
        if (note.kind == .failed) lines.tone = theme.failure;
        try w.print("    {s} ", .{marker(note.kind)});
        if (note.kind == .success and cols >= 5) lines.motion = .{ .check = lines.checkTone(now) };
        return clipped(w, action.buffered(), cols -| text.width(w.buffered()));
    }
    try w.writeAll(indent);
    if (!data.thinking or lines.show_reasoning) {
        if (sentence(data.live.slice())) |s| {
            lines.tone = if (data.thinking) theme.thinking else theme.live_text;
            return clipped(w, s, cols -| text.width(indent));
        }
    }
    if (animate and cols >= text.width(indent) + "Thinking...".len) {
        lines.motion = .{ .thinking = @intCast((now / 300 + row.id % 3) % 3) };
        try w.writeAll("Thinking...");
    } else try w.writeAll("Thinking…");
}

pub const TaskBand = struct {
    top: usize = 0,
    shown: usize = 0,
    total: usize = 0,
    body: usize = 0,
    capacity: usize = 0,
    hint: bool = false,
    heading: bool = false,

    pub fn count(self: TaskBand) usize {
        return self.body + @as(usize, @intFromBool(self.hint)) + @as(usize, @intFromBool(self.heading));
    }

    pub fn lines(self: TaskBand, window: TaskWindow, show_reasoning: bool) Lines {
        return .{
            .band = self,
            .available = window.available,
            .rows = if (self.shown == 0) &.{} else window.rows[self.top - window.first ..][0..self.shown],
            .flashes = if (self.shown == 0 or window.flashes.len == 0) &.{} else window.flashes[self.top - window.first ..][0..self.shown],
            .show_reasoning = show_reasoning,
        };
    }

    const Lines = struct {
        band: TaskBand,
        available: bool,
        rows: []const Row,
        flashes: []const ?u64,
        item: usize = 0,
        emitted: usize = 0,
        part: usize = 0,
        tone: []const u8 = theme.muted,
        motion: ?PanelMotion = null,
        title: ?struct { begin: usize, end: usize } = null,
        show_reasoning: bool,
        animations: bool = true,
        next_change_ms: ?u16 = null,

        fn wakeAfter(self: *Lines, wait: u64) void {
            self.next_change_ms = @intCast(@min(self.next_change_ms orelse 1000, wait));
        }

        fn checkTone(self: *Lines, now: u64) []const u8 {
            if (!self.animations) return theme.success;
            if (self.flashes.len == 0) return theme.success;
            const start = self.flashes[self.item] orelse return theme.success;
            const age = now -| start;
            const step = age / theme.check_interval_ms;
            if (step >= theme.check_flash.len) return theme.success;
            self.wakeAfter(theme.check_interval_ms - age % theme.check_interval_ms);
            return theme.check_flash[step];
        }

        pub fn next(self: *Lines, buf: []u8, columns: usize, now: u64) []const u8 {
            var w = Io.Writer.fixed(buf);
            const cols = @min(columns, 512);
            self.tone = theme.muted;
            self.title = null;
            self.motion = null;
            if (self.band.heading and self.emitted == 0) {
                var running: usize = 0;
                for (self.rows) |*child| if (active(child)) {
                    running += 1;
                };
                w.print("Subagents · {d} active", .{running}) catch unreachable;
                if (running != self.rows.len) w.print(" · {d} finished", .{self.rows.len - running}) catch unreachable;
            } else if (self.band.hint and self.emitted + 1 == self.band.count()) {
                w.print("PgUp/PgDn · {d}–{d}/{d}", .{ self.band.top + 1, self.band.top + self.band.shown, self.band.total }) catch unreachable;
            } else {
                const row = &self.rows[self.item];
                if (self.part == 0) {
                    writeTask(&w, self, cols, now) catch unreachable;
                } else writeDetail(&w, self, cols, now) catch unreachable;
                self.part += 1;
                if (self.part == taskHeight(row)) {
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
    flashes: []?u64 = &.{},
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

    /// Compare the two launch-ordered windows by identity. Only a newly
    /// observed success gets a highlight, never a restored or reattached row.
    pub fn trackCompletions(self: *TaskWindow, a: std.mem.Allocator, previous: TaskWindow, now: u64) !void {
        if (!self.available or !previous.available) return;
        var j: usize = 0;
        for (self.rows, 0..) |*current, i| {
            while (j < previous.rows.len and previous.rows[j].id < current.id) j += 1;
            if (j == previous.rows.len) break;
            const old = &previous.rows[j];
            if (current.id != old.id or current.started_ms != old.started_ms) continue;
            const fresh = switch (current.phase) {
                .completed => active(old),
                .running => blk: {
                    const note = lastAction(current) orelse continue;
                    if (note.kind != .success) continue;
                    const prior = lastAction(old) orelse break :blk true;
                    break :blk old.activity.count != current.activity.count or !std.meta.eql(prior.*, note.*) or
                        (old.tool_started_ms != null and current.tool_started_ms == null);
                },
                else => continue,
            };
            const start = if (fresh) now else if (previous.flashes.len != 0) previous.flashes[j] orelse continue else continue;
            if (now -| start >= theme.check_flash.len * theme.check_interval_ms) continue;
            if (self.flashes.len == 0) {
                self.flashes = try a.alloc(?u64, self.rows.len);
                @memset(self.flashes, null);
            }
            self.flashes[i] = start;
        }
    }

    pub fn release(self: TaskWindow, a: std.mem.Allocator) void {
        a.free(self.rows);
        a.free(self.flashes);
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
        for (self.rows) |*child| used += taskHeight(child);
        return @min(budget, used + @as(usize, @intFromBool(self.total != 0)));
    }

    pub fn fit(self: TaskWindow, budget: usize, wanted: usize) TaskBand {
        if (budget == 0 or self.total == 0) return .{};
        // Only count the entire registry when it is at most a viewport long.
        var needed: usize = 0;
        if (self.total <= budget) for (self.rows) |*child| {
            needed += taskHeight(child);
        };
        const overflow = self.total > budget or needed > budget;
        const heading = !overflow and needed < budget;
        var top = if (overflow) @min(wanted, self.total - 1) else 0;
        // A pager hint may use spare space, never the current task's detail.
        // Paging itself follows the ACKed logical range, not this decoration.
        const hint = overflow and budget > taskHeight(self.row(top));
        const capacity = budget - @intFromBool(hint or heading);
        var end = top;
        var used: usize = 0;
        while (end < self.total and used < capacity) : (end += 1) {
            const height = taskHeight(self.row(end));
            if (height > capacity - used and end != top) break;
            used += @min(height, capacity - used);
        }
        // Anchor the last page to the end, including after shrink/resize.
        while (end == self.total and top != 0 and used < capacity) {
            const height = taskHeight(self.row(top - 1));
            if (height > capacity - used) break;
            used += height;
            top -= 1;
        }
        return .{ .top = top, .shown = end - top, .total = self.total, .body = used, .capacity = capacity, .hint = hint, .heading = heading };
    }

    pub fn visibleHash(self: TaskWindow, band: TaskBand, cols: usize, now: u64, show_reasoning: bool) u64 {
        var hash = std.hash.Wyhash.init(0);
        var buf: TaskLineBuffer = undefined;
        var lines = band.lines(self, show_reasoning);
        // Flash timing is local to the frontend. A borrowed worker view has no timestamps.
        lines.flashes = &.{};
        for (0..band.count()) |_| {
            hash.update(lines.next(&buf, cols, now));
            hash.update(lines.tone);
            hash.update("\n");
        }
        return hash.final();
    }

    pub fn unchanged(self: TaskWindow, current: TaskWindow, wanted: usize, budget: usize, cols: usize, now: u64, show_reasoning: bool) bool {
        if (@min(wanted, self.total -| budget) < self.first or @min(self.total, wanted +| budget) > self.first + self.rows.len) return false;
        const old = self.fit(budget, wanted);
        const next = current.fit(budget, wanted);
        if (old.count() != next.count() or old.shown != next.shown or old.hint != next.hint or old.heading != next.heading) return false;
        // Even without a hint the acknowledged range authorizes page keys.
        if (old.top != next.top or old.total != next.total) return false;
        for (0..old.shown) |i| {
            if (self.available != current.available or !std.meta.eql(self.row(old.top + i).*, current.row(next.top + i).*))
                return self.visibleHash(old, cols, now, show_reasoning) == current.visibleHash(next, cols, now, show_reasoning);
        }
        return true;
    }
};
