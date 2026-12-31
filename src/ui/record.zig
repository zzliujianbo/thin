//! Transcript records own their display caches, streaming tails and command captions.
const std = @import("std");
const text = @import("text.zig");
const markdown = @import("markdown.zig");
const body_stream = @import("body_stream.zig");
const plain_tail = @import("plain_tail.zig");
const StreamPrefix = @import("stream_prefix.zig").Prefix;
const theme = @import("theme.zig");
const Reports = @import("tool_stage.zig").Reports;
const presentation = @import("presentation.zig");
const shared = @import("../presentation.zig");
const NoticeLevel = @import("notice.zig").NoticeLevel;

/// 单条显示记录的字节上限（128 KiB）。超出部分只影响显示，不影响模型历史。
pub const canonical_mirror_limit = 128 * 1024;

/// Thinking is a bounded rolling display window, not a transcript: one visible
/// row over a fixed conservative retained budget (the tail clamps terminals to
/// 512 columns). The canonical provider/reasoning history is a separate owner.
pub const reasoning_tail_rows = 1;
pub const reasoning_tail_bytes = 64 * 1024;

/// 显示记录的种类：用户输入、助手正文、推理内容、工具事件、系统提示。
pub const Kind = enum {
    user,
    command_input,
    assistant,
    phase_reports,
    reasoning,
    tool,
    notice,
    quick,

    pub fn userCard(kind: Kind) bool {
        return kind == .user or kind == .command_input;
    }

    // Local transcript entries survive a canonical replay reset; they do not
    // become model messages or seeds for editor history.
    pub fn localTranscript(kind: Kind) bool {
        return kind == .notice or kind == .command_input or kind == .quick;
    }
};

// Reserve the entire ordinal before clipping the label or positioning the
// timer. Keep at least eight cells for the status and tool on narrow screens.
fn numberPrefix(buf: *[22]u8, number: u64, columns: usize) []const u8 {
    if (number == 0) return "";
    const prefix = std.fmt.bufPrint(buf, "#{d} ", .{number}) catch unreachable;
    return if (columns >= prefix.len + 8) prefix else "";
}

pub fn numberWidth(number: u64, columns: usize) usize {
    var buf: [22]u8 = undefined;
    return numberPrefix(&buf, number, columns).len;
}

pub fn numberedCommandLine(a: std.mem.Allocator, number: u64, body: []const u8, spans: []const presentation.CommandSpan, columns: usize, duration: ?u64, clock: ?presentation.ToolClock) ![]const u8 {
    var buf: [22]u8 = undefined;
    const prefix = numberPrefix(&buf, number, columns);
    const line = try presentation.commandLine(a, body, spans, columns - prefix.len, duration, clock);
    if (prefix.len == 0) return line;
    defer a.free(line);
    return std.mem.concat(a, u8, &.{ prefix, line });
}

/// A batch has one display identity across all of its progress updates.
pub fn appendBatchLines(a: std.mem.Allocator, lines: *std.ArrayList([]const u8), number: u64, batch: shared.tools.Batch, columns: usize, outcome: presentation.Outcome, timing: presentation.BatchTiming) !void {
    var buf: [22]u8 = undefined;
    const prefix = numberPrefix(&buf, number, columns);
    const title = try presentation.batchTitle(a, batch, outcome, columns - prefix.len, timing);
    defer a.free(title);
    try lines.append(a, try std.mem.concat(a, u8, &.{ prefix, title }));
}

pub const WelcomeFollowup = enum { none, ordinary, login_command, resume_blocked, login_refresh };

pub const Record = struct {
    id: u64 = 0,
    stream_generation: u64 = 0,
    /// 记录种类，决定标题与 Markdown 渲染方式。
    kind: Kind,
    /// Notice-only tone; all other kinds render exactly as before.
    notice_level: NoticeLevel = .plain,
    /// The transcript supplies the leading gap and the notice owns the
    /// trailing gap before its optional task summary.
    notice_blank_around: bool = false,
    /// Prose that introduces a tool call.
    stage_report: bool = false,
    stage_preview_ms: ?u64 = null,
    saved_reports: Reports.Rows = .empty,
    /// A committed reply can still be followed by steering or another round.
    pending_answer: bool = false,
    /// The final display row may be released before the next repaint.
    ends_with_gap: bool = false,

    /// Keep command echoes and notices below the welcome while it is editable.
    welcome_followup: WelcomeFollowup = .none,
    /// One physical display row: the body is clipped to the real screen width
    /// with an ellipsis instead of wrapping. Only compact confirmations opt in;
    /// every other notice keeps paragraph rendering so no real failure text is
    /// ever cut away.
    single_row: bool = false,
    /// Measured task aggregate rendered as one separate muted notice row. Kept
    /// out of `body` so the plain-text sanitizer never sees display SGR bytes.
    notice_duration_ms: ?u64 = null,
    /// Task aggregate rendered with the muted time row; display-only.
    notice_tool_calls: u32 = 0,
    notice_files_edited: ?u32 = null,
    notice_file_ops: @import("../util/line_stats.zig").FileOps = .{},
    notice_metrics: @import("../util/line_stats.zig").Turn = .{},
    notice_chinese: bool = false,
    /// Badge as observed at terminal publication, not a live account meter.
    notice_quota: ?[]u8 = null,
    /// Compact completion caption; explicit local output uses a separate plain record.
    command_row: bool = false,
    tool_kind: shared.tools.Kind = .other,
    tool_number: u64 = 0,
    batch: ?shared.tools.Batch = null,
    batch_not_started: bool = false,
    /// Measured wall-clock execution time of this row; null when unobserved.
    duration_ms: ?u64 = null,
    /// Safe failure detail; rendered on a second physical row of the same call.
    failure_reason: ?[]u8 = null,
    /// Static label, omitted when it would crowd out the actual exit status.
    test_failure_label: ?[]const u8 = null,
    agent_details: [2]?[]u8 = @splat(null),
    command_spans: std.ArrayList(presentation.CommandSpan) = .empty,
    // Local switch receipt only; printed is not a canonical/delivery ACK.
    resume_divider: enum { none, pending, printed } = .none,
    /// Only a fully written frame commits transcript delivery. Pending survives index shifts.
    output: bool = false,
    pending_output: bool = false,
    /// Display-only streamed rows released above the mutable tail. Never model
    /// history or canonical output. Copies survive layout invalidation.
    flow_prefix: ?StreamPrefix = null,
    pending_flow_prefix: ?StreamPrefix = null,
    pending_flow_change: bool = false,
    /// Exact full-prefix comparison for the current layout cache; null means
    /// unknown. Reset by invalidate() and by every committed-prefix change, so a
    /// repaint of an unchanged cache never rescans all released rows.
    flow_match: ?bool = null,
    /// pending_flow_prefix rows were taken from the still-current lines cache.
    pending_flow_layout_valid: bool = false,
    /// Static text is complete; active assistant bodies use a bounded comparison mirror.
    body: std.ArrayList(u8) = .empty,
    /// 文本超过上限被截断；渲染时会附加提示。
    clipped: bool = false,
    /// A full comparison mirror does not mean streamed output was clipped.
    mirror_full: bool = false,
    /// 流式草稿因取消或失败而被中断。
    interrupted: bool = false,
    /// 渲染后的行被截断（行数超过上限），标题会标注 display excerpt。
    excerpt: bool = false,
    /// 渲染缓存所在的 arena；为 null 表示需要重新渲染。
    cache: ?std.heap.ArenaAllocator = null,
    /// 缓存对应的列宽，列宽变化时需要重新布局。
    columns: usize = 0,
    /// 已渲染的显示行，引用 cache arena 中的内存。
    lines: []const []const u8 = &.{},
    /// Incremental active-answer body: sanitizer, bounded parser window, rows
    /// with parser-source provenance. Null for static/batch records.
    stream: ?*body_stream.Body = null,
    /// ACKed parser rows in the current pass. Preview rows are reversible.
    stream_written: usize = 0,
    /// Rows written by the in-flight frame; committed only on a full fresh ACK.
    pending_stream_rows: usize = 0,
    /// Defer the truncation notice until the reply becomes permanent.
    truncated_preview: bool = false,
    /// Heap-owned bounded incremental thinking tail. It survives invalidate()
    /// and Record moves unchanged (the Writer sink points at the heap Tail, not
    /// at this record) and is destroyed exactly once, in deinit().
    tail: ?*plain_tail.Tail = null,
    /// Absolute source end this record's rows have actually proven visible for
    /// the CURRENT stream generation. Persists across frames: displayed content
    /// stays displayed, and a later fence for the same generation may use it.
    delivery_visible: usize = 0,
    /// At least one complete fresh frame displayed every row this record had at
    /// the time (no cropped tail, no modal replacement).
    delivery_complete: bool = false,

    /// 释放渲染缓存，下次 layout 时重新渲染。
    pub fn invalidate(self: *Record) void {
        if (self.cache) |*cache| cache.deinit();
        self.cache = null;
        self.lines = &.{};
        // A staged checkpoint belongs to the cache it was copied from.
        self.flow_match = null;
        self.pending_flow_layout_valid = false;
    }

    /// 释放记录占用的全部内存（渲染缓存与原始文本）。
    pub fn deinit(self: *Record, a: std.mem.Allocator) void {
        self.invalidate();
        if (self.stream) |stream| stream.destroy();
        self.stream = null;
        if (self.tail) |tail| tail.destroy();
        self.tail = null;
        if (self.flow_prefix) |*prefix| prefix.deinit();
        self.discardPendingFlow();
        self.body.deinit(a);
        if (self.kind == .phase_reports) Reports.freeRows(self.saved_reports, a);
        if (self.notice_quota) |badge| a.free(badge);
        self.command_spans.deinit(a);
        if (self.batch) |batch| batch.deinit(a);
        for (self.agent_details) |line| if (line) |v| a.free(v);
        self.agent_details = @splat(null);
        if (self.failure_reason) |reason| a.free(reason);
        self.failure_reason = null;
        self.test_failure_label = null;
    }

    pub fn discardPendingFlow(self: *Record) void {
        if (self.pending_flow_prefix) |*prefix| prefix.deinit();
        self.pending_flow_prefix = null;
        self.pending_flow_change = false;
        self.pending_flow_layout_valid = false;
    }

    /// Cached exact prefix comparison. Only a layout invalidation (or a new
    /// committed prefix) clears it, so ordinary repaints reuse the verdict.
    pub fn flowMatches(self: *Record, columns: usize) bool {
        const shown = if (self.flow_prefix) |*prefix| prefix else return false;
        // A width that is not this cache's layout cannot reuse or overwrite its
        // verdict. Callers re-layout before asking for a real comparison.
        if (columns != self.columns or self.cache == null) return false;
        if (self.flow_match) |cached| return cached;
        const matched = shown.matches(self.lines, columns);
        self.flow_match = matched;
        return matched;
    }

    pub fn stageFlow(self: *Record, a: std.mem.Allocator, count: usize) !bool {
        if (count > self.lines.len) return false;
        var next: ?StreamPrefix = null;
        if (count != 0) {
            // Grow from an already-released checkpoint instead of recopying the
            // whole prefix. A pending checkpoint from this same cache needs no
            // scan; a committed one needs the exact comparison after new text or
            // a new width. Bounds/OOM leave the current checkpoint untouched.
            const base: ?*StreamPrefix = blk: {
                if (self.pending_flow_prefix != null and self.pending_flow_layout_valid) {
                    if (self.pending_flow_prefix) |*prefix| break :blk prefix;
                } else if (self.flow_prefix) |*prefix| {
                    if (self.flowMatches(self.columns)) break :blk prefix;
                }
                break :blk null;
            };
            if (base) |prior| {
                if (count < prior.rowCount())
                    next = try StreamPrefix.capture(a, self.lines[0..count], self.columns) orelse return false
                else
                    next = try prior.extend(a, self.lines[prior.rowCount()..count], self.columns) orelse return false;
            } else {
                next = try StreamPrefix.capture(a, self.lines[0..count], self.columns) orelse return false;
            }
        }
        self.discardPendingFlow();
        self.pending_flow_prefix = next;
        self.pending_flow_change = true;
        self.pending_flow_layout_valid = next != null;
        return true;
    }

    pub fn setCommand(self: *Record, a: std.mem.Allocator, caption: presentation.Caption, outcome: presentation.Outcome, duration_ms: ?u64) !void {
        std.debug.assert(self.body.items.len == 0 and self.command_spans.items.len == 0);
        const glyph = presentation.statusGlyph(outcome);
        const label = try presentation.commandText(a, caption, glyph);
        defer a.free(label);
        try self.command_spans.ensureUnusedCapacity(a, 1);
        const start = self.body.items.len;
        const label_start = start + presentation.commandPrefixLen(caption, glyph);
        try self.append(a, label);
        self.command_row = true;
        self.tool_kind = caption.kind;
        self.duration_ms = duration_ms;
        if (outcome == .failed) {
            if (caption.failure_reason) |reason| if (reason.len != 0) {
                self.failure_reason = try a.dupe(u8, reason);
            };
        }
        self.command_spans.appendAssumeCapacity(.{ .start = start, .end = self.body.items.len, .outcome = outcome, .write_marks = if (caption.write_marks) |marks| marks.shifted(label_start) else null, .label_start = label_start });
    }

    /// Create the bounded thinking tail once, at the current terminal width.
    /// A standalone record (columns == 0) uses the documented 80-column default.
    pub fn attachTail(self: *Record, a: std.mem.Allocator, columns: usize) !void {
        if (self.tail != null) return;
        self.tail = try plain_tail.Tail.create(a, if (columns == 0) 80 else columns, reasoning_tail_rows, reasoning_tail_bytes);
    }

    /// Retire the current source generation and its pending coverage.
    pub fn resetStream(self: *Record) !void {
        self.stream_generation +%= 1;
        self.pending_output = false;
        if (self.stream) |stream| stream.destroy();
        self.stream = null;
        self.stream_written = 0;
        self.pending_stream_rows = 0;
        // A new generation owns new source; an old frame's coverage cannot be
        // reused as proof for it.
        self.delivery_visible = 0;
        self.delivery_complete = false;
    }

    pub fn append(self: *Record, a: std.mem.Allocator, bytes: []const u8) !void {
        if (self.kind == .assistant) {
            // Active body display is never gated by the 128 KiB mirror. Input
            // ownership belongs to the incremental Body; `body` is a bounded
            // preview used only for the one exact canonical comparison.
            if (self.stream == null) {
                const columns = if (self.columns != 0) self.columns else 80;
                self.stream = try body_stream.Body.create(a, columns);
            }
            self.stream.?.append(bytes) catch |err| {
                // A failed parse/limit must not lose the bytes already accepted;
                // Body retains them and reports a sticky display limit.
                self.invalidate();
                return err;
            };
            if (!self.mirror_full) {
                var end = @min(canonical_mirror_limit - self.body.items.len, bytes.len);
                while (end > 0 and end < bytes.len and bytes[end] & 0xc0 == 0x80) end -= 1;
                try self.body.appendSlice(a, bytes[0..end]);
                self.mirror_full = end < bytes.len;
            }
            self.invalidate();
            return;
        }
        if (self.kind == .reasoning) {
            self.pending_output = false;
            self.delivery_visible = 0;
            self.delivery_complete = false;
            // Incremental only: feed the new chunk into the bounded tail. No
            // 128 KiB body is retained or rescanned, and the tail owns its own
            // sanitizer state, rows and retained source window.
            try self.attachTail(a, self.columns);
            self.tail.?.append(bytes) catch |err| {
                // Even a partial append/limit change must not leave a stale frame.
                self.invalidate();
                return err;
            };
            self.invalidate();
            return;
        }
        try self.body.appendSlice(a, bytes);
        // Publish the new generation only after the full allocation succeeds.
        self.stream_generation +%= 1;
        self.pending_output = false;
        self.delivery_visible = 0;
        self.delivery_complete = false;
        self.invalidate();
    }

    pub fn commandRowCount(self: *const Record) usize {
        std.debug.assert(self.batch == null);
        var height: usize = 1 + @as(usize, @intFromBool(self.failure_reason != null));
        for (self.agent_details) |line| if (line != null) {
            height += 1;
        };
        return height;
    }

    pub fn renderCommandRows(self: *const Record, arena: std.mem.Allocator, columns: usize, rows: [][]const u8) !void {
        std.debug.assert(rows.len == self.commandRowCount());
        rows[0] = try numberedCommandLine(arena, self.tool_number, self.body.items, self.command_spans.items, columns, self.duration_ms, null);
        var next: usize = 1;
        if (self.failure_reason) |reason| {
            rows[next] = try presentation.failureReasonLine(arena, reason, columns, self.test_failure_label);
            next += 1;
        }
        for (self.agent_details) |maybe| if (maybe) |line| {
            const prefix = if (columns > 8) "      ↳ " else "";
            const detail = try presentation.singleLine(arena, line, columns -| text.width(prefix));
            rows[next] = try std.mem.concat(arena, u8, &.{ theme.muted, prefix, detail, theme.reset });
            next += 1;
        };
    }

    /// Tint the first uncommitted plain line in the frame arena only.
    /// Keep the pinned Markdown rows unchanged for delivery and scrollback.
    pub fn liveText(self: *const Record, a: std.mem.Allocator) !?[]const u8 {
        const stream = self.stream orelse return null;
        if (self.stream_written != 0 or self.lines.len != 1 or stream.finished) return null;
        const rows = stream.visibleRows();
        if (rows.len != 1 or rows[0].complete) return null;

        // The writer brackets plain rows with resets. Preserve explicit
        // Markdown styles such as headings, inline code and links.
        const line = rows[0].text;
        if (line.len <= 2 * theme.reset.len or !std.mem.startsWith(u8, line, theme.reset) or !std.mem.endsWith(u8, line, theme.reset)) return null;
        const plain = line[theme.reset.len .. line.len - theme.reset.len];
        if (std.mem.indexOfScalar(u8, plain, 27) != null) return null;
        return try std.mem.concat(a, u8, &.{ theme.reset ++ theme.live_text, plain, theme.reset });
    }

    /// 按列宽渲染为显示行并缓存；缓存有效（列宽未变）时直接返回。
    pub fn layout(self: *Record, a: std.mem.Allocator, columns: usize) !void {
        if (self.cache != null and self.columns == columns) {
            // The cached slices borrow Body's render. A completed zero-row
            // frame can release its pin while leaving this cache intact; repin
            // through build before using the slices or their coverage as proof.
            const stream = self.stream orelse return;
            if (stream.pinned) return;
            if (stream.valid and stream.columnCount() == columns) {
                // An unchanged, released render still owns the same rows.
                // Re-pin the render without rebuilding the slice array.
                try stream.build();
                return;
            }
        }
        self.invalidate();

        // 渲染用的临时内存放在独立 arena 中，成功后整体交给 self.cache 持有。
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const temp = arena.allocator();

        if (self.kind == .phase_reports) {
            self.lines = try Reports.history(self.saved_reports.items, temp, columns);
            self.columns = columns;
            self.cache = arena;
            return;
        }

        if (self.stream) |stream| {
            if (stream.columnCount() != columns) stream.resize(columns);
            stream.build() catch |err| {
                if (err == error.OutOfMemory) return err;
            };
            const rows = stream.visibleRows();
            const limited = stream.limit != .none;
            const lines = try temp.alloc([]const u8, rows.len + @intFromBool(limited));
            for (rows, 0..) |row, i| lines[i] = row.text;
            if (limited) lines[rows.len] = try temp.dupe(u8, "[Display render limit; model history unchanged]");
            self.lines = lines;
            self.excerpt = limited;
            self.columns = columns;
            self.cache = arena;
            return;
        }

        if (self.kind == .reasoning) {
            const tail = self.tail orelse {
                // A failed create must still leave a readable (empty) record.
                self.lines = &.{};
                self.excerpt = false;
                self.columns = columns;
                self.cache = arena;
                return;
            };
            // Reflow ONLY on a real width change, and only the retained source.
            // snapshot() is a clone: a repeated redraw never re-consumes bytes.
            if (tail.columns() != columns) try tail.resize(columns);
            const snap = try tail.snapshot(temp);
            if (snap.limit == .none) {
                self.lines = snap.rows;
            } else {
                // Show a sticky display limit in the reasoning row;
                // never silently fall back to the unbounded old source.
                const marker = try std.fmt.allocPrint(temp, "thinking display limited: {s}; model history unchanged", .{@tagName(snap.limit)});
                const line = try presentation.singleLine(temp, marker, columns);
                const styled = try std.fmt.allocPrint(temp, "{s}{s}{s}", .{ theme.reset, theme.caution, line });
                const rows = try temp.alloc([]const u8, snap.rows.len + 1);
                @memcpy(rows[0..snap.rows.len], snap.rows);
                rows[snap.rows.len] = styled;
                self.lines = rows;
            }
            self.excerpt = false;
            self.columns = columns;
            self.cache = arena;
            return;
        }

        if (self.kind == .quick) {
            // Reserve the prefix on every wrapped row, including wide glyphs.
            const data = self.body.items;
            const split = std.mem.indexOfScalar(u8, data, '\n') orelse data.len;
            const answer = std.mem.trim(u8, data[@min(data.len, split + 1)..], " \t\r\n");
            var lines: std.ArrayList([]const u8) = .empty;
            for ([_][]const u8{ data[0..split], if (answer.len == 0) "…" else answer }) |part| {
                const rendered = try markdown.render(temp, part, .{ .columns = @max(1, columns -| 3), .max_lines = null, .markdown = false, .ansi = false });
                for (rendered.lines) |line| {
                    const prefix = if (lines.items.len == 0) "/q " else "   ";
                    try lines.append(temp, try std.mem.concat(temp, u8, &.{ theme.quick, prefix, line, theme.reset }));
                }
            }
            try lines.append(temp, ""); // One shared separator after a quick exchange.
            self.lines = lines.items;
            self.columns = columns;
            self.cache = arena;
            return;
        }

        if (self.command_row) {
            if (self.batch) |batch| {
                var lines: std.ArrayList([]const u8) = .empty;
                if (self.batch_not_started) {
                    try lines.append(temp, try numberedCommandLine(temp, self.tool_number, self.body.items, self.command_spans.items, columns, null, null));
                } else try appendBatchLines(temp, &lines, self.tool_number, batch, columns, self.command_spans.items[0].outcome, .{ .duration_ms = self.duration_ms });
                self.lines = lines.items;
            } else {
                const rows = try temp.alloc([]const u8, self.commandRowCount());
                try self.renderCommandRows(temp, columns, rows);
                self.lines = rows;
            }
            self.excerpt = false; // Commands indicate clipping with ... only.
            self.columns = columns;
            self.cache = arena;
            return;
        }
        if (self.single_row) {
            // Storage keeps the whole text; only this row is clipped. A width
            // change re-derives the line from the retained body, so a still
            // drawable record obeys the new geometry. Rows already retired into
            // native scrollback stay exactly as written.
            const line = try presentation.singleLine(temp, self.body.items, @max(1, columns));
            const styled = try std.fmt.allocPrint(temp, "{s}{s}{s}", .{ theme.reset, self.noticeTone(), line });
            const rows = try temp.dupe([]const u8, &.{styled});
            self.lines = try self.appendTaskSummary(temp, rows, columns);
            self.excerpt = false;
            self.columns = columns;
            self.cache = arena;
            return;
        }
        // 截断时追加提示，但提示只用于显示，模型历史保持不变。
        const data = if (self.clipped and self.kind != .reasoning) try std.fmt.allocPrint(temp, "{s}\n[display clipped; model history is unchanged]", .{self.body.items}) else self.body.items;
        const rendered = try markdown.render(temp, data, .{ .columns = columns, .max_lines = null, .markdown = self.kind == .assistant, .tone = if (self.kind.userCard()) .user else if (self.kind == .reasoning) .thinking else if (self.kind == .notice) switch (self.notice_level) {
            .plain => .muted,
            .success => .success,
            .warning => .warning,
            .failure => .failure,
        } else .normal });
        self.lines = try self.appendTaskSummary(temp, rendered.lines, columns);
        self.excerpt = self.clipped or rendered.truncated or rendered.total_lines > rendered.lines.len;
        self.columns = columns;

        // arena 所有权转移给 Record；之后由 invalidate 统一释放。
        self.cache = arena;
    }

    fn appendTaskSummary(self: *const Record, temp: std.mem.Allocator, lines: []const []const u8, columns: usize) ![]const []const u8 {
        if (self.notice_duration_ms == null and !self.notice_blank_around) return lines;
        // Separate the outcome from its summary. The transcript handles
        // the gap for a standalone summary, which has no outcome text.
        const gap = lines.len != 0 and text.styledGlyphEnd(lines[lines.len - 1]) != 0;
        const after = lines.len + @intFromBool(gap);
        const rows = try temp.alloc([]const u8, after + @intFromBool(self.notice_duration_ms != null));
        @memcpy(rows[0..lines.len], lines);
        if (gap) rows[lines.len] = "";
        if (self.notice_duration_ms) |ms| {
            const summary = try presentation.turnSummary(temp, self.notice_tool_calls, self.notice_files_edited, ms, columns, self.notice_metrics, self.notice_file_ops, self.notice_chinese);
            rows[after] = summary;
            if (self.notice_quota) |badge| {
                // Prefer the whole aggregate on a narrow terminal. Never clip
                // an amount or let the optional badge wrap onto another row.
                if (text.styledWidth(summary) + text.width(" · ") + text.width(badge) <= columns) {
                    rows[after] = try std.mem.concat(temp, u8, &.{ summary[0 .. summary.len - theme.reset.len], " · ", badge, theme.reset });
                }
            }
        }
        return rows;
    }

    pub fn noticeTone(self: *const Record) []const u8 {
        return switch (self.notice_level) {
            .plain => theme.muted,
            .success => theme.success,
            .warning => theme.caution,
            .failure => theme.failure,
        };
    }
};
