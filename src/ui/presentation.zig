//! Bounded UI captions only: never execution parameters, routing or policy.
const std = @import("std");
const text = @import("text.zig");
const activity = @import("activity.zig");
const theme = @import("theme.zig");
const shared = @import("../presentation.zig");
const line_stats = @import("../util/line_stats.zig");

/// Public, validated ASCII only. This renderer never receives the private
/// callback buffer (not even its length) or the ordinary draft.
pub const CodexLink = struct {
    url: []const u8 = "",
    rows: usize = 0,
    ends_at_margin: bool = false,

    pub const callback_hint = "Open link. Paste the localhost URL here (hidden), even if it won't load. Enter.";

    const compact_hint = "Paste callback URL. Enter";

    pub fn callbackHint(cols: usize) []const u8 {
        return if (cols >= callback_hint.len) callback_hint else compact_hint;
    }

    pub fn returnHint(cols: usize) []const u8 {
        return if (cols >= "Esc to return".len) "Esc to return" else if (cols >= 3) "Esc" else "⎋";
    }

    /// Only use the physical margin for native selection when its exact
    /// position was verified for this draw; otherwise leave one cell free.
    pub fn fit(url: []const u8, cols: usize, exact: bool, budget: usize) CodexLink {
        if (url.len == 0 or cols < compact_hint.len) return .{};
        if (!exact and url.len > cols) return .{};
        const width = cols + 1;
        const rows = 1 + (url.len - 1) / width;
        if (rows > budget) return .{};
        return .{ .url = url, .rows = rows, .ends_at_margin = url.len % width == 0 };
    }

    /// Reserve physical rows but send one unbroken token. Hard breaks or
    /// padding would change text copied from a native terminal selection.
    pub fn write(self: CodexLink, writer: *std.Io.Writer, row: usize) !void {
        if (row > 1) try writer.writeAll("\r\n");
        try writer.print("{s}{s}{s}", .{ theme.link, self.url, theme.reset });
        // EL at the right margin may erase the last URL character.
        if (!self.ends_at_margin) try writer.writeAll("\x1b[K");
    }
};

/// One safe physical line, capped by cells/whole clusters. ASCII dots indicate
/// clipped suffixes; LF/TAB are spaces, never extra terminal rows.
pub fn singleLine(a: std.mem.Allocator, bytes: []const u8, columns: usize) ![]const u8 {
    return singleLineImpl(a, bytes, columns, false);
}

fn singleLineImpl(a: std.mem.Allocator, bytes: []const u8, columns: usize, source_clipped: bool) ![]const u8 {
    return boundedLine(a, bytes, columns, source_clipped, 512);
}

fn boundedLine(a: std.mem.Allocator, bytes: []const u8, columns: usize, source_clipped: bool, max_bytes: usize) ![]const u8 {
    const prefix = try @import("../util/display_text.zig").sanitizePrefix(a, bytes, max_bytes);
    defer a.free(prefix.text);
    const safe = prefix.text;
    for (safe) |*byte| if (byte.* == '\n' or byte.* == '\t') {
        byte.* = ' ';
    };
    // A byte-capped safe prefix may end inside the original cluster. Its last
    // cluster must not be advertised as complete; truncation is metadata, not
    // a marker searched/replaced in a potentially legitimate file name.
    var stop = safe.len;
    if (source_clipped or prefix.truncated) {
        stop = 0;
        var at: usize = 0;
        var col: usize = 0;
        while (at < safe.len) {
            const cluster = text.nextCluster(safe, at, col);
            if (cluster.end == safe.len) break;
            stop = cluster.end;
            col += cluster.width;
            at = cluster.end;
        }
    }
    // The same whole-cluster fit that bounds the row also decides whether the
    // ellipsis is needed; a byte cap or a cut source is still clipping metadata.
    const clipped = source_clipped or prefix.truncated or text.fitBytes(safe, columns) != safe.len;
    const room = columns -| @min(columns, @as(usize, if (clipped) 3 else 0));
    const byte_room = max_bytes -| @as(usize, if (clipped) 3 else 0);
    var end: usize = 0;
    var cells: usize = 0;
    while (end < stop) {
        const cluster = text.nextCluster(safe, end, cells);
        if (cluster.end > byte_room or cells + cluster.width > room) break;
        cells += cluster.width;
        end = cluster.end;
    }
    return if (clipped) std.fmt.allocPrint(a, "{s}{s}", .{ safe[0..end], "..."[0..@min(@min(columns, 3), max_bytes)] }) else a.dupe(u8, safe[0..end]);
}

/// Failure details are independent of the numbered header and its timer.
/// Drop decoration before sacrificing the last cell available for the reason.
pub fn failureReasonLine(a: std.mem.Allocator, reason: []const u8, columns: usize, label: ?[]const u8) ![]const u8 {
    const branch = "  ↳ ";
    const indent: []const u8 = if (columns > text.width(branch)) branch else if (columns > 2) "  " else "";
    const width = columns - text.width(indent);
    const detail = try singleLine(a, reason, width);
    defer a.free(detail);
    if (label) |title| {
        const separator = " · ";
        if (text.width(title) + text.width(separator) + text.width(reason) <= width)
            return std.mem.concat(a, u8, &.{ theme.failure, indent, title, separator, detail, theme.reset });
    }
    return std.mem.concat(a, u8, &.{ theme.failure, indent, detail, theme.reset });
}

pub const BatchTiming = struct {
    duration_ms: ?u64 = null,
    clock: ?ToolClock = null,
    waiting_ms: ?u64 = null,
};

pub fn batchTitle(a: std.mem.Allocator, batch: shared.tools.Batch, outcome: Outcome, columns: usize, timing: BatchTiming) ![]u8 {
    const duration = timing.duration_ms;
    const clock = timing.clock;
    var success = false;
    var failure = false;
    var finished: usize = 0;
    for (batch.rows) |row| {
        switch (row.phase orelse continue) {
            .succeeded => success = true,
            .failed, .timed_out, .cleanup_failed => failure = true,
            .running, .queued => continue,
            .canceled, .skipped => {},
        }
        finished += 1;
    }
    const mixed = (outcome == .failed or outcome == .success) and success and failure;
    const name = "batch_bash";
    const status: Outcome = if (failure and outcome == .success) .failed else outcome;
    const blocked_label = if (batch.rejection) |rejection| switch (rejection) {
        .legacy => null,
        .blocked => |item| try std.fmt.allocPrint(a, "  command {d} blocked for safety: {s}", .{ item.blocked_index, item.risk.description() }),
        .invalid => |cause| try std.fmt.allocPrint(a, "  {s} (not started)", .{@tagName(cause)}),
    } else null;
    defer if (blocked_label) |label| a.free(label);
    const label = if (batch.rejection != null and status == .failed) blocked_label orelse "  blocked for safety: high-risk batch" else if (mixed) "  partial failure" else switch (status) {
        .pending, .success => "",
        .failed => "  failed",
        .canceled => "  canceled",
        .denied => "  denied",
        inline .skipped, .not_started, .unknown => |state| "  " ++ comptime state.interruptionLabel().?,
    };
    var buf: [40]u8 = undefined;
    var timer = std.Io.Writer.fixed(&buf);
    if (duration) |ms| {
        try timer.writeAll("  ");
        try shared.activity.formatDuration(&timer, ms);
    }
    // A narrow header keeps its result first; never cut a time in half.
    // Only the executing group receives a clock. A ready preview stays queued.
    const dot = if (status == .pending and clock != null) clock.?.dot() else null;
    const glyph = if (mixed) "!" else if (dot) |d| d.glyph else statusGlyph(status);
    const slot = glyph[0..text.fitBytes(glyph, columns)];
    const space = if (columns > text.width(slot)) " " else "";
    const room = columns - text.width(slot) - space.len;
    // Report terminal outcomes, never treat queued commands as completed.
    // On narrow screens keep the measured duration ahead of the extra count.
    var status_buf: [80]u8 = undefined;
    const show_count = status == .pending or status == .success or status == .failed;
    const live = if (show_count and batch.rows.len != 0 and batch.rejection == null)
        try std.fmt.bufPrint(&status_buf, "  {d}/{d} finished{s}", .{ finished, batch.rows.len, timer.buffered() })
    else
        timer.buffered();
    const suffix = if (name.len + label.len + live.len <= room) live else if (name.len + label.len + timer.end <= room) timer.buffered() else "";
    const used = @min(name.len, room);
    const waiting = if (status == .pending and clock == null) timing.waiting_ms else null;
    const result_color = if (mixed) theme.warning else if (status == .success) theme.muted else prefixColor(status);
    const glyph_color = if (dot) |d| d.tone else if (waiting) |now| theme.neutralPulse(now, 0) else result_color;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try out.writer.print("{s}{s}{s}", .{ glyph_color, slot, space });
    if (status == .success and !mixed) {
        try out.writer.print("{s}{s}", .{ theme.muted, name[0..used] });
    } else if (mixed) {
        try out.writer.print("{s}{s}", .{ theme.warning, name[0..used] });
    } else try writePreviewName(&out.writer, name[0..used], waiting);
    try out.writer.print("{s}{s}", .{ result_color, label[0..@min(label.len, room - used)] });
    if (timer.end != 0 and suffix.len != 0)
        try out.writer.splatByteAll(' ', room - used - label.len - suffix.len);
    try out.writer.print("{s}{s}{s}", .{ theme.duration, suffix, theme.reset });
    return out.toOwnedSlice();
}

/// Child rows have no tool ordinal. The measured state and timer survive
/// command clipping; the command never contributes terminal control bytes.
pub fn batchChild(a: std.mem.Allocator, row: @import("../presentation/batch.zig").Row, index: usize, columns: usize, clock: ?ToolClock) ![]const u8 {
    var buf: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const live = if (row.phase == .running) clock else null;
    const dot = if (live) |tick| tick.dot() else theme.steady_dot;
    const glyph = if (row.phase) |phase| switch (phase) {
        .queued => statusGlyph(.pending),
        .running => dot.glyph,
        .succeeded => statusGlyph(.success),
        .failed, .cleanup_failed, .timed_out => statusGlyph(.failed),
        .canceled => statusGlyph(.canceled),
        .skipped => statusGlyph(.skipped),
    } else if (row.not_started) "-" else "?";
    const label = if (row.phase) |phase| switch (phase) {
        .queued => " queued",
        .timed_out => " timed out",
        .cleanup_failed => " cleanup failed",
        .skipped => " skipped",
        .canceled => " canceled",
        else => "",
    } else if (row.not_started) " not started" else " unreported";
    if (row.exit_code) |code| if (code != 0) try w.print(" exit {d}", .{code});
    const exit = w.buffered();
    var signal_buf: [40]u8 = undefined;
    if (row.signal) |signal| try w.print(" {s}", .{shared.tools.signalText(&signal_buf, signal)});
    const signal_text = w.buffered()[exit.len..];
    const timer_start = w.end;
    const duration = row.duration_ms orelse if (row.phase == .running and row.started_ms != null and clock != null) clock.?.now_ms -| row.started_ms.? else null;
    if (duration) |ms| {
        try w.writeByte(' ');
        try shared.activity.formatDuration(&w, ms);
    }
    var prefix_buf: [32]u8 = undefined;
    const branch = try std.fmt.bufPrint(&prefix_buf, "  ↳ {d}. ", .{index + 1});
    const full_prefix = text.width(branch) + text.width(glyph) + 1 <= columns;
    const slot = glyph[0..text.fitBytes(glyph, columns)];
    const room = columns - text.width(slot) - (if (full_prefix) text.width(branch) + 1 else 0);
    // Each ASCII fact is indivisible. Fit state/exit/signal first; show time
    // only if it also leaves space for the command, as on a wide row.
    var facts = [_][]const u8{ label, exit, signal_text };
    var remaining = room;
    var compact_signal: [32]u8 = undefined;
    for (&facts, 0..) |*fact, i| {
        if (i == 2 and fact.len > remaining and row.signal != null) {
            fact.* = try std.fmt.bufPrint(&compact_signal, " signal {d}", .{row.signal.?});
        }
        if (fact.len > remaining) fact.* = "";
        remaining -= fact.len;
    }
    const time = w.buffered()[timer_start..];
    const timer = if (time.len < remaining) time else "";
    const cmd = try singleLineImpl(a, row.command, remaining - timer.len, row.truncated);
    defer a.free(cmd);
    const outcome: Outcome = if (row.phase) |phase| switch (phase) {
        .queued, .running => .pending,
        .succeeded => .success,
        .failed, .cleanup_failed, .timed_out => .failed,
        .canceled => .canceled,
        .skipped => .skipped,
    } else .pending;
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const writer = &out.writer;
    if (full_prefix) writer.print("{s}{s}", .{ theme.muted, branch }) catch return error.OutOfMemory;
    const color = if (row.phase == .running) dot.tone else prefixColor(outcome);
    writer.print("{s}{s}{s}", .{ color, slot, if (full_prefix) " " else "" }) catch return error.OutOfMemory;
    if (live) |tick| {
        writeFlow(writer, cmd, 0, cmd.len, tick.flow()) catch return error.OutOfMemory;
    } else writer.print("{s}{s}", .{ outcomeColor(outcome), cmd }) catch return error.OutOfMemory;
    if (remaining != room) writer.print("{s}{s}{s}{s}", .{ outcomeColor(outcome), facts[0], facts[1], facts[2] }) catch return error.OutOfMemory;
    if (timer.len != 0) writer.print("{s}{s}", .{ theme.duration, timer }) catch return error.OutOfMemory;
    writer.writeAll(theme.reset) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

pub const Range = struct { start: usize, end: usize };
/// Renderer-owned byte ranges, not text patterns extracted from a file path.
pub const WriteMarks = struct {
    added: Range,
    removed: Range,

    pub fn shifted(self: WriteMarks, offset: usize) WriteMarks {
        return .{ .added = .{ .start = self.added.start + offset, .end = self.added.end + offset }, .removed = .{ .start = self.removed.start + offset, .end = self.removed.end + offset } };
    }
};

pub const Caption = struct {
    retry_key: ?u64 = null,
    kind: activity.Tool,
    label: []const u8,
    /// Unknown tool's own bounded name; null means `activity.toolName(kind)`.
    name: ?[]const u8 = null,
    write_marks: ?WriteMarks = null,
    batch: ?shared.tools.Batch = null,
    single_bash: bool = false,
    /// Bounded, sanitized reason from shared tools. Owned by whoever set it, not
    /// by this caption; the row clips it again to the terminal width.
    failure_reason: ?[]const u8 = null,
    display: ?@import("../core/background_status.zig").Caption = null,

    // Keep the original name for matching and diagnostics. Both the text and
    // its layout offsets must use the same visible label.
    fn displayName(self: Caption) []const u8 {
        const name = self.name orelse return activity.toolName(self.kind);
        return shared.tools.subtaskLabel(name) orelse name;
    }

    pub fn deinit(self: Caption, a: std.mem.Allocator) void {
        a.free(self.label);
        if (self.batch) |batch| batch.deinit(a);
        if (self.name) |name| a.free(name);
    }
};

/// The tool name owns its own slot. A header without a displayable field has
/// no label; never infer that a real path/command is missing from its spelling.
pub fn fromToolView(a: std.mem.Allocator, name: []const u8, fields: @import("../core/tool_preview.zig").Snapshot) !Caption {
    const call = try shared.tools.Call.fromFields(a, name, fields);
    defer call.deinit(a);
    if (call.detail == null and call.kind != .other) return .{ .kind = call.kind, .label = try a.dupe(u8, "") };
    return fromCall(a, call);
}

pub fn agentCaption(a: std.mem.Allocator, tool: []const u8, title: []const u8) !Caption {
    const name = try singleLine(a, tool, 512);
    errdefer a.free(name);
    return .{ .kind = .other, .name = name, .label = try singleLine(a, title, 512) };
}

/// Replace a preview with the prepared, value-owned background metadata.
pub fn withBackground(a: std.mem.Allocator, value: Caption, display: @import("../core/background_status.zig").Caption) !Caption {
    var metadata = display;
    const name = if (value.name) |display_name| try a.dupe(u8, display_name) else null;
    errdefer if (name) |display_name| a.free(display_name);
    const label = if (metadata.action == .start) blk: {
        const command = if (metadata.command) |*cmd| cmd.slice() else "(command unavailable)";
        break :blk try std.fmt.allocPrint(a, "▶ {s}", .{command});
    } else blk: {
        const target = if (metadata.command) |*cmd| cmd.slice() else if (metadata.id) |*id| id.slice() else "";
        break :blk if (target.len == 0) try a.dupe(u8, @tagName(metadata.action)) else try std.fmt.allocPrint(a, "{s} {s}", .{ @tagName(metadata.action), target });
    };
    return .{ .kind = value.kind, .name = name, .label = label, .failure_reason = value.failure_reason, .display = display };
}

/// Terminal widths and labels adapt shared structured data; no JSON parsing here.
pub fn fromCall(a: std.mem.Allocator, call: shared.tools.Call) !Caption {
    const kind = call.kind;
    if (call.display) |display| return withBackground(a, .{ .kind = kind, .label = "" }, display);
    if (call.batch) |batch| {
        const label = try a.dupe(u8, "");
        errdefer a.free(label);
        return .{ .kind = .bash, .label = label, .batch = try batch.clone(a) };
    }
    if (kind == .other) {
        const source = call.name orelse "";
        const name = try singleLine(a, if (source.len == 0) "tool" else source, 512);
        errdefer a.free(name);
        const label = if (call.detail) |detail| try singleLineImpl(a, detail, 512, call.truncated) else try a.dupe(u8, "");
        return .{ .kind = kind, .name = name, .label = label };
    }
    if (kind == .background) return .{ .kind = kind, .label = try a.dupe(u8, "") };
    const unavailable = switch (kind) {
        .bash => "(command unavailable)",
        .read, .write, .edit, .image => "(file unavailable)",
        .memory => "(operation unavailable)",
        .background, .other => unreachable,
    };
    const detail = call.detail orelse return .{ .kind = kind, .label = try a.dupe(u8, unavailable) };
    // Preserve bounded detail until frame-time width is known; no old 32/72
    // cell path/command cutoff before applying the actual full-width row limit.
    return .{ .kind = kind, .label = try singleLineImpl(a, detail, 512, call.truncated), .single_bash = kind == .bash };
}

/// Numeric observations survive Bridge text clipping. Missing is ?, not zero.
/// This helper is called for successful results only; failures retain the path
/// but must not claim any uncompleted read/write or requested-content line count.
pub fn provisionalWrite(a: std.mem.Allocator, value: Caption, progress: @import("../core/write_preview.zig").Progress) !Caption {
    std.debug.assert(value.kind == .write);
    var marks: ?WriteMarks = null;
    // commandText already inserts one space between a name and nonempty label.
    const gap: []const u8 = if (value.label.len == 0) " " else "  ";
    const label = if (progress.added != null and progress.deleted != null) blk: {
        const added = value.label.len + gap.len;
        const removed = added + 1 + decimalLength(progress.added.?) + 1;
        marks = .{ .added = .{ .start = added, .end = added + 1 + decimalLength(progress.added.?) }, .removed = .{ .start = removed, .end = removed + 1 + decimalLength(progress.deleted.?) } };
        break :blk try std.fmt.allocPrint(a, "{s}{s}+{d} -{d} preview", .{ value.label, gap, progress.added.?, progress.deleted.? });
    } else try std.fmt.allocPrint(a, "{s}{s}+? -? preview", .{ value.label, gap });
    return .{ .kind = .write, .label = label, .write_marks = marks };
}

pub fn completed(a: std.mem.Allocator, value: Caption, stats: ?line_stats.File) !Caption {
    var marks: ?WriteMarks = null;
    const name = if (value.name) |display_name| try a.dupe(u8, display_name) else null;
    errdefer if (name) |display_name| a.free(display_name);
    const label = switch (value.kind) {
        .read => if (stats != null and stats.?.read != null)
            try std.fmt.allocPrint(a, "{s}  {d} lines{s}", .{ value.label, stats.?.read.?, if (stats.?.partial) " [partial]" else "" })
        else
            try std.fmt.allocPrint(a, "{s}  lines ?", .{value.label}),
        .write, .edit => if (stats != null and stats.?.changes != null) blk: {
            const c = stats.?.changes.?;
            const added = value.label.len + "  ~".len + decimalLength(c.modified) + 1;
            const removed = added + 1 + decimalLength(c.added) + 1;
            marks = .{ .added = .{ .start = added, .end = added + 1 + decimalLength(c.added) }, .removed = .{ .start = removed, .end = removed + 1 + decimalLength(c.removed) } };
            break :blk try std.fmt.allocPrint(a, "{s}  ~{d} +{d} -{d} lines", .{ value.label, c.modified, c.added, c.removed });
        } else try std.fmt.allocPrint(a, "{s}  changes ?", .{value.label}),
        else => try a.dupe(u8, value.label),
    };
    return .{ .kind = value.kind, .name = name, .label = label, .write_marks = marks, .display = value.display };
}

fn decimalLength(value: u64) usize {
    var n = value;
    var length: usize = 1;
    while (n >= 10) : (n /= 10) length += 1;
    return length;
}

pub const Outcome = shared.tools.Outcome;

fn outcomeColor(outcome: Outcome) []const u8 {
    return switch (outcome) {
        .pending, .success, .canceled, .skipped, .not_started => theme.muted,
        .denied, .unknown => theme.warning,
        .failed => theme.failure,
    };
}

fn prefixColor(outcome: Outcome) []const u8 {
    return switch (outcome) {
        .pending, .canceled, .skipped, .not_started => theme.muted,
        .success => theme.success,
        .denied, .unknown => theme.warning,
        .failed => theme.failure,
    };
}

/// A live call has no final outcome yet. All markers occupy one cell.
pub const running_glyph = theme.steady_dot.glyph;

/// The dot and duration follow real time. The moving band advances at
/// most one column per delivered flow frame, even after a slow write.
pub const ToolClock = struct {
    now_ms: u64,
    started_ms: u64 = 0,
    mode: theme.Mode = .dark,
    flow_elapsed_ms: ?u64 = null,
    animations: bool = true,

    fn dot(self: ToolClock) theme.Dot {
        if (!self.animations) return theme.steady_dot;
        return theme.runningDot(self.mode, theme.dotElapsed(self.now_ms, self.started_ms));
    }

    fn flow(self: ToolClock) u64 {
        return self.flow_elapsed_ms orelse self.now_ms;
    }
};

pub fn statusGlyph(outcome: Outcome) []const u8 {
    return switch (outcome) {
        .pending => "·",
        .success => "✓",
        .failed => "✗",
        .canceled => "–",
        .skipped, .not_started => "-",
        .unknown => "?",
        .denied => "!",
    };
}

pub fn activeIndicatorColor(now_ms: u64) []const u8 {
    return theme.command_pulse[(now_ms / 80) % theme.command_pulse.len];
}

pub const CommandSpan = struct {
    start: usize,
    end: usize,
    outcome: Outcome,
    write_marks: ?WriteMarks = null,
    generating: bool = false,
    /// Only the foreground preview receives a waiting tint, never an execution timer.
    waiting_ms: ?u64 = null,
    /// Byte offset where the command text begins. The slot and tool name before
    /// it keep their own colours and do not join the running flow. Zero means
    /// this span has no structured name prefix.
    label_start: usize = 0,
    /// Optional alignment for detailed live rows. Keep the source caption
    /// compact so that narrowing the window recovers the command space.
    name_padding: usize = 0,
    metric_start: ?usize = null,

    fn running(self: CommandSpan, clock: ?ToolClock) bool {
        return clock != null and self.outcome == .pending and !self.generating;
    }
};

fn labelSeparator(label: []const u8) []const u8 {
    return if (label.len == 0) "" else " ";
}

/// The status slot stays one cell wide from preview through completion.
pub fn commandText(a: std.mem.Allocator, value: Caption, glyph: []const u8) ![]const u8 {
    const name = value.displayName();
    return std.fmt.allocPrint(a, "{s} {s}{s}{s}", .{
        glyph,
        name,
        labelSeparator(value.label),
        value.label,
    });
}

/// One muted task-summary row below a terminal outcome: files edited, tool
/// calls and wall-clock time. Stays a styled display line, never part of a
/// sanitized notice body.
pub fn taskSummaryLine(a: std.mem.Allocator, tool_calls: u32, files_edited: ?u32, duration_ms: u64, columns: usize) ![]const u8 {
    return turnSummary(a, tool_calls, files_edited, duration_ms, columns, .{}, .{}, false);
}

pub fn turnSummary(a: std.mem.Allocator, tools: u32, files: ?u32, ms: u64, columns: usize, metrics: line_stats.Turn, ops: line_stats.FileOps, zh: bool) ![]const u8 {
    return completionSummary(a, tools, files, ms, columns, .{ .metrics = metrics, .ops = ops, .chinese = zh });
}

pub fn completionSummary(a: std.mem.Allocator, tools: u32, files: ?u32, ms: u64, columns: usize, options: struct {
    metrics: line_stats.Turn,
    ops: line_stats.FileOps,
    chinese: bool,
    quota: ?[]const u8 = null,
    completed_at: ?@import("../platform/local_time.zig").Minute = null,
}) ![]const u8 {
    // Reserve the final field before fitting any optional statistics.
    var duration_buf: [32]u8 = undefined;
    var duration = std.Io.Writer.fixed(&duration_buf);
    try shared.activity.formatDuration(&duration, ms);
    const room = columns -| (text.width(" · ") + duration.end);
    const metrics = options.metrics;
    const ops = options.ops;
    const zh = options.chinese;
    var buffer: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buffer);
    const n = files orelse 0;
    const detailed = ops.reads != 0 or ops.edits != 0;
    const file_prefix = !detailed and n != 0 and metrics.changes == null;
    if (file_prefix) {
        if (zh) try w.print("文件工具改动 {d} 个文件 · ", .{n}) else try w.print("{d} {s} via file tools · ", .{ n, if (n == 1) "file" else "files" });
    }
    const label: []const u8 = if (zh) "次调用" else if (detailed)
        (if (tools == 1) "call" else "calls")
    else if (tools == 1) "tool call" else "tool calls";
    try w.print("{d} {s}", .{ tools, label });
    try appendOperations(&w, ops, metrics.commands, zh);
    const narrow = text.width(w.buffered()) > room;
    if (narrow) {
        w.end = 0;
        try appendMetric(&w, room, "{d} {s}", .{ tools, if (zh) "调用" else if (tools == 1) "tool" else "tools" });
    }
    if (w.end != 0) {
        if (narrow or !file_prefix) try appendFileChanges(&w, room, n, metrics.changes, zh);
        try appendMetrics(&w, room, metrics, zh);
        if (options.quota) |badge| try appendMetric(&w, room, " · {s}", .{badge});
        if (options.completed_at) |*stamp| {
            // Try YYYY-MM-DD HH:mm, MM-DD HH:mm, then HH:mm.
            const before = w.end;
            for ([_]usize{ 0, 5, 11 }) |start| {
                try appendMetric(&w, room, " · {s}", .{stamp[start..]});
                if (w.end != before) break;
            }
        }
        try w.writeAll(" · ");
    }
    try w.writeAll(duration.buffered());
    const line = w.buffered();
    return std.fmt.allocPrint(a, "{s}{s}{s}", .{ theme.muted, line[0..text.fitBytes(line, columns)], theme.reset });
}

fn appendFileChanges(w: *std.Io.Writer, columns: usize, files: u32, changes: ?line_stats.Changes, zh: bool) !void {
    if (files == 0) {
        // A turn may have measured edits even when the unique path count is unknown.
        if (changes) |delta| try appendMetric(w, columns, " · ~{d} +{d} -{d}", .{ delta.modified, delta.added, delta.removed });
        return;
    }
    const before = w.end;
    try appendMetric(w, columns, " · {d} {s}", .{ files, if (zh) "文件" else if (files == 1) "file" else "files" });
    if (w.end == before) return;
    if (changes) |delta| try appendMetric(w, columns, " (~{d} +{d} -{d})", .{ delta.modified, delta.added, delta.removed });
}

fn appendOperations(w: *std.Io.Writer, ops: line_stats.FileOps, commands: u64, zh: bool) !void {
    const labels = [_][]const u8{
        if (zh) "次读取" else if (ops.reads == 1) "read" else "reads",
        if (zh) "次写入" else if (ops.edits == 1) "edit" else "edits",
        if (zh) "条命令" else if (commands == 1) "cmd" else "cmds",
    };
    const start = w.end;
    for ([_]u64{ ops.reads, ops.edits, commands }, labels) |count, label| {
        if (count == 0) continue;
        const prefix: []const u8 = if (w.end == start) (if (zh) "（" else " (") else if (zh) "，" else ", ";
        try w.print("{s}{d} {s}", .{ prefix, count, label });
    }
    if (w.end != start) try w.writeAll(if (zh) "）" else ")");
}

fn appendMetrics(w: *std.Io.Writer, columns: usize, metrics: line_stats.Turn, zh: bool) !void {
    if (metrics.tests_passed != 0 or metrics.tests_failed != 0) {
        if (zh) try appendMetric(w, columns, " · 测试命令 {d} 成功 {d} 失败", .{ metrics.tests_passed, metrics.tests_failed }) else try appendMetric(w, columns, " · test runs {d} ok {d} failed", .{ metrics.tests_passed, metrics.tests_failed });
    }
    if (metrics.tokens) |tokens| {
        const unit: u64 = if (tokens >= 1_000_000) 1_000_000 else if (tokens >= 10_000) 1_000 else 1;
        const label = if (zh) "令牌" else "tokens";
        if (unit == 1) {
            try appendMetric(w, columns, " · {d} {s}", .{ tokens, label });
        } else {
            const tenth = tokens % unit / (unit / 10);
            const suffix = if (unit == 1000) "k" else "M";
            if (tenth == 0) try appendMetric(w, columns, " · {d}{s} {s}", .{ tokens / unit, suffix, label }) else try appendMetric(w, columns, " · {d}.{d}{s} {s}", .{ tokens / unit, tenth, suffix, label });
        }
    }
}

fn appendMetric(w: *std.Io.Writer, columns: usize, comptime format: []const u8, args: anytype) !void {
    const before = w.end;
    try w.print(format, args);
    if (text.width(w.buffered()) > columns) w.end = before;
}

/// The markers occupy one cell but differ in byte length. Shift label-relative
/// offsets by the exact prefix written by `commandText`.
pub fn commandPrefixLen(value: Caption, glyph: []const u8) usize {
    const name = value.displayName();
    return glyph.len + 1 + name.len + labelSeparator(value.label).len;
}

/// Caption bodies are already sanitized, and spans are renderer-owned offsets.
/// Clip BEFORE SGR so no partial escapes; mixed outcomes keep independent colors.
pub fn commandColumns(columns: usize) usize {
    // The row owns the full terminal width; only a zero-width frame has none.
    return columns;
}

/// Move a soft highlight across the visible cells, then rest before repeating.
/// Keep grapheme clusters intact, even when an action contains a wide filename.
pub fn writeSweep(w: *std.Io.Writer, value: []const u8, phase: usize, comptime kind: enum { panel, preview }) !void {
    const base = if (kind == .panel) theme.muted else theme.tool_name;
    const band = if (kind == .panel) theme.panel_band else theme.preview_band;
    const steps = theme.sweep_steps;
    if (phase >= steps) return w.writeAll(value);
    const width = text.width(value);
    const radius = @max(4, width / 6);
    const head = (width + 2 * radius) * phase / steps;
    var previous: []const u8 = base;
    var i: usize = 0;
    var col: usize = 0;
    while (i < value.len) {
        const cluster = text.nextCluster(value, i, col);
        const center = col + radius + cluster.width / 2;
        const distance = @max(center, head) - @min(center, head);
        const index = distance * band.len / radius;
        const tone = if (index < band.len) band[index] else base;
        if (!std.mem.eql(u8, tone, previous)) try w.writeAll(tone);
        previous = tone;
        try w.writeAll(value[i..cluster.end]);
        col += cluster.width;
        i = cluster.end;
    }
    if (!std.mem.eql(u8, previous, base)) try w.writeAll(base);
}

pub fn writePreviewName(w: *std.Io.Writer, name: []const u8, waiting_ms: ?u64) !void {
    try w.writeAll(theme.tool_name);
    if (waiting_ms) |now| {
        try writeSweep(w, name, theme.panelPhase(now, 0), .preview);
    } else try w.writeAll(name);
}

/// One bright band bounces across the command body: the head column is
/// brightest and the band fades behind the moving head. Only foreground color
/// changes between frames, so no cluster, column or cell width moves; at either
/// edge the head reverses instead of leaving the row dark. The caller starts
/// after the status slot and tool name, so neither joins the sweep.
fn writeFlow(writer: *std.Io.Writer, row: []const u8, begin: usize, end: usize, now_ms: u64) !void {
    // Bounce over the visible command, not the whole terminal: a short caption
    // keeps its band moving instead of spending most of the cycle in empty
    // columns.
    const head = shared.activity.flowHead(now_ms, @max(1, text.width(row[begin..end])));
    var column: usize = 0;
    var tone: []const u8 = "";
    var at = begin;
    while (at < end) {
        const cluster = text.nextCluster(row, at, column);
        const stop = @min(cluster.end, end);
        const next = flowTone(column, head);
        if (!std.mem.eql(u8, next, tone)) {
            try writer.writeAll(next);
            tone = next;
        }
        try writer.writeAll(row[at..stop]);
        column += cluster.width;
        at = stop;
    }
}

/// The band trails the head: to the left on a forward sweep, to the right when
/// the head travels back, so the brightest column always faces the motion.
fn flowTone(column: usize, head: shared.activity.FlowHead) []const u8 {
    const offset = if (head.backward) column -| head.column else head.column -| column;
    const within = if (head.backward) column >= head.column else head.column >= column;
    return if (within and offset < theme.flow_band.len) theme.flow_band[offset] else theme.muted;
}

fn writeCommandPart(writer: *std.Io.Writer, safe: []const u8, body: []const u8, start: usize, end: usize, span: CommandSpan) !void {
    const color = if (span.generating) theme.muted else outcomeColor(span.outcome);
    try writer.writeAll(color);
    var cursor = start;
    if (span.write_marks) |marks| {
        const ranges = [_]Range{ marks.added, marks.removed };
        const colors = [_][]const u8{ theme.diff_added, theme.diff_removed };
        for (ranges, colors) |range, tone| {
            // Color only whole measured counts, never part of a clipped path.
            if (range.start < cursor or range.end < range.start or range.end > end or range.end > body.len or !std.mem.eql(u8, safe[range.start..range.end], body[range.start..range.end])) continue;
            try writer.print("{s}{s}{s}{s}", .{ safe[cursor..range.start], tone, safe[range.start..range.end], color });
            cursor = range.end;
        }
    }
    try writer.print("{s}{s}", .{ safe[cursor..end], theme.reset });
}

/// `duration_ms` is the measured wall-clock execution time of this row. It is
/// rendered last, in muted color, so it survives label clipping and never
/// competes with the outcome color or diff marks. The clock drives the dot
/// and command band on running rows. Settled rows ignore it. Outcome
/// glyphs live only in the fixed status slot, so the whole body stays clip-able
/// and no trailing marker is reserved. Failure detail belongs on its own row.
pub fn commandLine(a: std.mem.Allocator, body: []const u8, spans: []const CommandSpan, columns: usize, duration_ms: ?u64, clock: ?ToolClock) ![]const u8 {
    // Detail stays <=512 bytes; allow its prefix and bounded observed counts
    // without sanitizing/truncating the same path a second time at512 bytes.
    // Reserve the suffix inside the existing full-width limit, not after clipping.
    // On tiny terminals omit optional time rather than wrapping the command.
    var duration_buf: [32]u8 = undefined;
    var duration_writer = std.Io.Writer.fixed(&duration_buf);
    if (duration_ms) |ms| {
        try duration_writer.writeAll("  ");
        try shared.activity.formatDuration(&duration_writer, ms);
    }
    const limit = commandColumns(columns);
    // The duration is optional; it never wraps the command onto another row.
    const time = duration_writer.buffered();
    const suffix: []const u8 = if (duration_ms != null and limit >= 4 + time.len) time else "";
    const aligned = spans.len == 1 and limit >= 40 and spans[0].label_start < body.len;
    const padding = if (aligned) spans[0].name_padding else 0;
    // Only a typed completion can supply this offset. The suffix consists
    // entirely of formatted counts, so a filename can never become a metric.
    const split = if (aligned) spans[0].metric_start orelse body.len else body.len;
    const metric = if (split <= body.len and body.len - split + padding + 24 <= limit) body[split..] else "";
    const safe = try boundedLine(a, body[0 .. body.len - metric.len], limit -| (suffix.len + padding + metric.len), false, 640);
    defer a.free(safe);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var at: usize = 0;
    for (spans) |span| {
        const begin = @min(@max(at, span.start), safe.len);
        const end = @min(@max(begin, span.end), safe.len);
        try out.writer.writeAll(safe[at..begin]);
        const prefix_end = if (begin < end) @min(text.nextCluster(safe, begin, 0).end, end) else begin;
        // Never turn clipped ellipsis bytes into a phantom running tool icon.
        const has_prefix = begin == span.start and begin < body.len and std.mem.eql(u8, safe[begin..prefix_end], body[begin..text.nextCluster(body, begin, 0).end]);
        const running = has_prefix and span.running(clock);
        const waiting = if (span.outcome == .pending and clock == null) span.waiting_ms else null;
        if (has_prefix) {
            const prefix = safe[begin..prefix_end];
            const dot = if (running) clock.?.dot() else null;
            const slot_color = if (dot) |d| d.tone else if (waiting) |now| theme.neutralPulse(now, 0) else if (span.outcome == .success) theme.muted else prefixColor(span.outcome);
            const glyph = if (dot != null and std.mem.eql(u8, prefix, running_glyph)) dot.?.glyph else prefix;
            try out.writer.print("{s}{s}{s}", .{ theme.reset, slot_color, glyph });
        }
        const name_begin = if (has_prefix) prefix_end else begin;
        // The tool name has its own colour and never joins the command flow.
        // A clipped row has no reliable name boundary, so it stays one color.
        const name_end = if (has_prefix and span.label_start != 0) @min(@max(span.label_start, name_begin), end) else name_begin;
        if (name_end > name_begin) {
            const name = safe[name_begin..name_end];
            if (span.outcome == .success) {
                try out.writer.print("{s}{s}", .{ theme.muted, name });
            } else if (span.outcome == .denied) {
                try out.writer.print("{s}{s}", .{ theme.warning, name });
            } else try writePreviewName(&out.writer, name, waiting);
            try out.writer.splatByteAll(' ', padding);
        }
        const command_begin = name_end;
        if (running) {
            const flow_ms = clock.?.flow();
            if (command_begin < end) try writeFlow(&out.writer, safe, command_begin, end, flow_ms);
            try out.writer.writeAll(theme.reset);
        } else try writeCommandPart(&out.writer, safe, body, command_begin, end, span);
        at = end;
        if (at == safe.len) break;
    }
    try out.writer.writeAll(safe[at..]);
    if (suffix.len != 0 or metric.len != 0) {
        try out.writer.splatByteAll(' ', limit -| (text.width(safe) + padding + metric.len + suffix.len));
        if (metric.len != 0) try writeCommandPart(&out.writer, body, body, split, body.len, spans[0]);
        if (suffix.len != 0) try out.writer.print("{s}{s}{s}", .{ theme.duration, suffix, theme.reset });
    }
    return a.dupe(u8, out.written());
}

pub const Prompt = struct {
    plain: []const u8,
    styled: []const u8,

    pub fn deinit(self: Prompt, a: std.mem.Allocator) void {
        a.free(self.plain);
        a.free(self.styled);
    }
};

pub const PromptActivity = struct {
    color_mode: theme.Mode = .dark,
    busy: bool = false,
    /// Tokens are arriving now. The flowing model label exists only for this
    /// state; a busy turn without output keeps the static styling.
    streaming: bool = false,
    now_ms: u64 = 0,
    phase: usize = 0,
    rate_band: shared.activity.RateBand = .unknown,
    reasoning_effort: shared.ReasoningEffort = .unspecified,
    project_dir: ?[]const u8 = null,
    /// Explicit local command. A busy spinner takes precedence over `!`.
    command: bool = false,
};

/// Bold prefix, normal trailing editor space. The model shows effort/TPS,
/// the directory stays neutral and only the percentage shows occupancy.
pub fn prompt(a: std.mem.Allocator, model: []const u8, snapshot: ?shared.ContextSnapshot, columns: usize, motion: PromptActivity) !Prompt {
    const base = try promptLayout(a, model, snapshot, columns, motion);
    defer a.free(base.styled);
    errdefer a.free(base.plain);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const bold = "\x1b[1m";
    try out.writer.writeAll(bold);
    // Keep all existing colors and restore weight after their full SGR resets.
    // The final separator/editor must start in the terminal's default style.
    var spans = std.mem.splitSequence(u8, base.styled[0 .. base.styled.len - 1], theme.reset);
    try out.writer.writeAll(spans.first());
    while (spans.next()) |span| {
        try out.writer.writeAll(theme.reset);
        if (span.len != 0) try out.writer.print("{s}{s}", .{ bold, span });
    }
    if (!std.mem.endsWith(u8, base.styled[0 .. base.styled.len - 1], theme.reset)) try out.writer.writeAll(theme.reset);
    try out.writer.writeAll(" ");
    return .{ .plain = base.plain, .styled = try a.dupe(u8, out.written()) };
}

fn markerPrompt(a: std.mem.Allocator, marker: []const u8, tone: []const u8) !Prompt {
    const plain = try std.fmt.allocPrint(a, "{s} ", .{marker});
    errdefer a.free(plain);
    return .{ .plain = plain, .styled = try std.fmt.allocPrint(a, "{s}{s}{s} ", .{ tone, marker, theme.reset }) };
}

fn promptLayout(a: std.mem.Allocator, model: []const u8, snapshot: ?shared.ContextSnapshot, columns: usize, motion: PromptActivity) !Prompt {
    const marker = if (motion.busy) activity.spinner(motion.now_ms) else if (motion.command) "!" else ">";
    const tone = if (motion.busy) activeIndicatorColor(motion.now_ms) else theme.prompt_marker;
    if (model.len == 0) return markerPrompt(a, marker, tone);
    const reserve = @min(@as(usize, 24), columns / 3);
    const budget = columns -| reserve;
    // Budget for the widest busy prompt so name clipping stays stable.
    const names = budget -| 3; // @, one-cell marker and editor space.
    const separator = ":";
    const percent_budget = text.width(separator) + "100% ".len;
    const show_percent = names >= 20 + percent_budget;
    const room = if (show_percent) names - percent_budget else names;
    const path = motion.project_dir orelse "";
    const base = if (path.len != 0) std.fs.path.basename(path) else "?";
    const project = try singleLine(a, if (base.len != 0) base else "/", room / 2);
    defer a.free(project);
    const label = try singleLine(a, model, room -| text.width(project));
    defer a.free(label);
    if (label.len == 0 or project.len == 0) return markerPrompt(a, marker, tone);
    const ratio = if (snapshot) |s| shared.state.occupancyPercent(s) else null;
    var percent_buf: [separator.len + "100%".len]u8 = undefined;
    const percent: []const u8 = if (!show_percent) "" else if (ratio) |v|
        std.fmt.bufPrint(&percent_buf, separator ++ "{d}%", .{v}) catch unreachable
    else
        separator ++ "--%";
    const gap: []const u8 = if (show_percent and (motion.busy or motion.command)) " " else "";
    const plain = try std.fmt.allocPrint(a, "{s}@{s}{s}{s}{s} ", .{ label, project, percent, gap, marker });
    errdefer a.free(plain);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    if (motion.streaming) {
        try flowText(&out.writer, label, theme.modelPalette(motion.rate_band), motion.phase);
    } else try out.writer.print("{s}{s}", .{ theme.effortColor(motion.reasoning_effort), label });
    try out.writer.writeAll(theme.reset ++ "@");
    try out.writer.writeAll(project);
    if (show_percent) {
        if (ratio) |v| {
            const rgb = theme.occupancy(motion.color_mode, @as(u128, v) * 10);
            try out.writer.print("\x1b[38;2;{d};{d};{d}m", .{ rgb[0], rgb[1], rgb[2] });
        } else try out.writer.writeAll(theme.progress_unknown);
        try out.writer.writeAll(percent);
        try out.writer.writeAll(gap);
    }
    try out.writer.print(theme.reset ++ "{s}{s}" ++ theme.reset ++ " ", .{ tone, marker });
    return .{ .plain = plain, .styled = try a.dupe(u8, out.written()) };
}

fn flowText(writer: *std.Io.Writer, bytes: []const u8, palette: []const []const u8, phase: usize) !void {
    var at: usize = 0;
    var ordinal: usize = 0;
    while (at < bytes.len) {
        const cluster = text.nextCluster(bytes, at, 0);
        try writer.print("{s}{s}", .{ palette[(phase % palette.len + ordinal) % palette.len], bytes[at..cluster.end] });
        at = cluster.end;
        ordinal += 1;
    }
}

// Test-only: the visible text of a rendered row, with renderer-owned SGR removed.
