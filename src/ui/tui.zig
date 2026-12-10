//! ThinAgent 终端界面（TUI）模块。
//! 职责：维护对话显示记录、把 Markdown 渲染为终端行、处理键盘输入与工具审批，
//! 并通过 bridge 与运行时后台任务（Job）通信。绘制采用“整帧生成 + 分段写出”。
const std = @import("std");
const r = @import("../core/runtime.zig");
const inbox_module = @import("../core/inbox.zig");
const p = @import("../core/protocol.zig");
const core_config = @import("../core/config.zig");
const task = @import("../core/task.zig");
const interrupt = @import("../platform/interrupt.zig");
const terminal_module = @import("terminal.zig");
const input = @import("input.zig");
const composer_layout = @import("composer_layout.zig");
const picker_module = @import("model_picker.zig");
const provider_picker_module = @import("provider_picker.zig");
const corecodex = @import("../core/codex_login.zig");
const command_menu_module = @import("command_menu.zig");
const directories = @import("directory_candidates.zig");
const resume_picker_module = @import("resume_picker.zig");
const slash_history = @import("../app/slash_history.zig");
const ProjectRoot = @import("../platform/filesystem.zig").Root;
const settings_menu_module = @import("settings_menu.zig");
const settings_model_module = @import("settings_model_picker.zig");
const proxy_picker_module = @import("proxy_picker.zig");
const preference = @import("../core/settings.zig");
const settings_value_module = @import("settings_value_picker.zig");
const local_command_output = @import("local_command_output.zig");
const tool_views_module = @import("tool_views.zig");
const text = @import("text.zig");
const markdown = @import("markdown.zig");
const body_stream = @import("body_stream.zig");
const plain_tail = @import("plain_tail.zig");
const tail_frame = @import("tail_frame.zig");
const StreamPrefix = @import("stream_prefix.zig").Prefix;
const theme = @import("theme.zig");
const activity = @import("activity.zig");
const presentation = @import("presentation.zig");
const shared = @import("../presentation.zig");
const bridge_module = @import("bridge.zig");
const session_client = @import("session_client.zig");
const background_status = @import("../core/background_status.zig");
const subagent_status = @import("../core/subagent_status.zig");
const remote_action = @import("remote_action.zig");
const Io = std.Io;

pub const ModelProvider = picker_module.Provider;

/// Ordinary body-repaint cadence. Pending work is coalesced onto this interval,
/// measured from the previous draw's start; input and geometry never wait for it.
const draw_interval_ms: u16 = 8;

/// Idle poll window: input and worker wakeups are fd-driven, so a quiet UI can
/// sleep longer than the animation/draw cadence. Real timer deadlines still cap
/// this wait in `baseWaitMs`.
const idle_poll_ms: u16 = 100;
const escape_expiry_ms: u64 = 150;
const disconnect_hint = "Press Ctrl+D again to disconnect. Task will keep running.";
const disconnect_short = "Ctrl+D: detach";

/// The running tool band advances one column per delivered animation step.
const flow_interval_ms: u64 = 40;
/// The existing busy tint is independent of the braille glyph's motion.
const pulse_interval_ms: u16 = 80;

const SubmitOwner = struct { runtime: ?*r.Runtime, session: ?[32]u8, epoch: u64 };

const StopIdentity = struct {
    runtime: ?*r.Runtime,
    session: ?[32]u8,
    task_epoch: u64,
    revision: u64,
    busy: bool,
    /// Remote control epoch: takeover makes an open confirmation stale.
    remote_epoch: u64 = 0,
};

/// 单条显示记录的字节上限（128 KiB）。超出部分只影响显示，不影响模型历史。
const canonical_mirror_limit = 128 * 1024;

/// Thinking is a bounded rolling display window, not a transcript: one visible
/// row over a fixed conservative retained budget (the tail clamps terminals to
/// 512 columns). The canonical provider/reasoning history is a separate owner.
const reasoning_tail_rows = 1;
const reasoning_tail_bytes = 64 * 1024;
const tool_window: usize = 3;

/// 显示记录的种类：用户输入、助手正文、推理内容、工具事件、系统提示。
const Kind = enum {
    user,
    command_input,
    assistant,
    reasoning,
    tool,
    notice,

    fn userCard(kind: Kind) bool {
        return kind == .user or kind == .command_input;
    }

    // Local transcript entries survive a canonical replay reset; they do not
    // become model messages or seeds for editor history.
    fn localTranscript(kind: Kind) bool {
        return kind == .notice or kind == .command_input;
    }
};

/// Conversation-only notice severity. Red/yellow never reach the footer.
const NoticeLevel = enum { plain, success, warning, failure };
const SettingsNotice = @import("../presentation/settings_notice.zig");
const NoticeSurface = enum { hidden, hint, transcript };
// Most captions need only an ordinary severity or surface. Name a cause only
// when a consumer really distinguishes its lifetime or interaction owner.
const NoticeKind = enum {
    quiet,
    hint,
    plain,
    warning,
    failure,
    restored,
    resume_blocked,
    waiting,
    operation_pending,
    syncing,
    confirm_stop,
    pasted_draft,
    capability_pending,
    queue_conflict,
    login_usage,
    approval_hint,
    settings_title,
    settings_hint,
    secret_hint,
    secret_empty,
    callback_hint,
    codex_failure,

    fn surface(kind: NoticeKind) NoticeSurface {
        return switch (kind) {
            .quiet => .hidden,
            .plain, .warning, .failure, .restored, .resume_blocked, .codex_failure => .transcript,
            else => .hint,
        };
    }

    fn level(kind: NoticeKind) NoticeLevel {
        return switch (kind) {
            .plain, .restored => .plain,
            .failure, .codex_failure => .failure,
            .warning, .resume_blocked => .warning,
            else => unreachable, // Hints and hidden activity have no transcript tone.
        };
    }
};
const ForegroundNotice = struct {
    kind: NoticeKind = .quiet,
    text: []const u8 = "Ready",
    event: u64 = 0,
    delivery: enum { fresh, retry, published } = .fresh,
    rejected_setup: ?SetupHint = null,
    rejected_owner: ?SettingsNotice.Event = null,
};

/// Keep the status slot, tool name, diff marks and timer in the existing
/// renderer. Reserve the (ASCII) number prefix before it clips the command.
fn numberedCommandLine(a: std.mem.Allocator, number: u64, body: []const u8, spans: []const presentation.CommandSpan, columns: usize, duration: ?u64, clock: ?u64) ![]const u8 {
    const command = try presentation.commandLine(a, body, spans, numberedBodyColumns(columns), duration, clock);
    return prependToolNumber(a, number, columns, command);
}

fn numberedBodyColumns(columns: usize) usize {
    return if (columns <= "#01 ".len) columns else columns - "#01 ".len;
}

fn prependToolNumber(a: std.mem.Allocator, number: u64, columns: usize, command: []const u8) ![]const u8 {
    if (columns <= "#01 ".len) return command;
    defer a.free(command);
    const hundred = number / 100;
    const badge = [3]u8{ if (hundred == 0) '#' else '+', '0' + @as(u8, @intCast(number / 10 % 10)), '0' + @as(u8, @intCast(number % 10)) };
    if (hundred == 0) return std.mem.concat(a, u8, &.{ &badge, " ", command });
    const tone = theme.tool_hundreds[(hundred - 1) % theme.tool_hundreds.len];
    return std.mem.concat(a, u8, &.{ tone, &badge, theme.reset, " ", command });
}

fn appendBatchLines(a: std.mem.Allocator, lines: *std.ArrayList([]const u8), number: u64, batch: shared.tools.Batch, columns: usize, clock: ?u64, flow_elapsed_ms: u64, outcome: presentation.Outcome, duration: ?u64) !void {
    const title = try presentation.batchTitle(a, batch, outcome, numberedBodyColumns(columns), duration, clock);
    try lines.append(a, try prependToolNumber(a, number, columns, title));
    for (batch.rows, 0..) |row, i| try lines.append(a, try presentation.batchChild(a, row, i, columns, clock, flow_elapsed_ms));
}

const Record = struct {
    id: u64 = 0,
    stream_generation: u64 = 0,
    /// 记录种类，决定标题与 Markdown 渲染方式。
    kind: Kind,
    /// Notice-only tone; all other kinds render exactly as before.
    notice_level: NoticeLevel = .plain,
    notice_blank_after: bool = false,
    /// A local notice may borrow the separator while a body owns the transcript.
    preview: enum { none, background_completion, resume_blocked } = .none,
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
    /// Badge as observed at terminal publication, not a live account meter.
    notice_quota: ?[]u8 = null,
    /// Compact completion caption; explicit local output uses a separate plain record.
    command_row: bool = false,
    tool_number: u64 = 0,
    batch: ?shared.tools.Batch = null,
    batch_not_started: bool = false,
    /// Measured wall-clock execution time of this row; null when unobserved.
    duration_ms: ?u64 = null,
    /// Safe failure detail; rendered on a second physical row of the same call.
    failure_reason: ?[]u8 = null,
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
    /// Rows already written AND fully ACKed into native scrollback.
    stream_written: usize = 0,
    /// Rows written by the in-flight frame; committed only on a full fresh ACK.
    pending_stream_rows: usize = 0,
    /// A real canonical revision replaced already-released stream rows.
    stream_revised: bool = false,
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
    fn invalidate(self: *Record) void {
        if (self.cache) |*cache| cache.deinit();
        self.cache = null;
        self.lines = &.{};
        // A staged checkpoint belongs to the cache it was copied from.
        self.flow_match = null;
        self.pending_flow_layout_valid = false;
    }

    /// 释放记录占用的全部内存（渲染缓存与原始文本）。
    fn deinit(self: *Record, a: std.mem.Allocator) void {
        self.invalidate();
        if (self.stream) |stream| stream.destroy();
        self.stream = null;
        if (self.tail) |tail| tail.destroy();
        self.tail = null;
        if (self.flow_prefix) |*prefix| prefix.deinit();
        self.discardPendingFlow();
        self.body.deinit(a);
        if (self.notice_quota) |badge| a.free(badge);
        self.command_spans.deinit(a);
        if (self.batch) |batch| batch.deinit(a);
        if (self.failure_reason) |reason| a.free(reason);
        self.failure_reason = null;
    }

    fn discardPendingFlow(self: *Record) void {
        if (self.pending_flow_prefix) |*prefix| prefix.deinit();
        self.pending_flow_prefix = null;
        self.pending_flow_change = false;
        self.pending_flow_layout_valid = false;
    }

    /// Cached exact prefix comparison. Only a layout invalidation (or a new
    /// committed prefix) clears it, so ordinary repaints reuse the verdict.
    fn flowMatches(self: *Record, columns: usize) bool {
        const shown = if (self.flow_prefix) |*prefix| prefix else return false;
        // A width that is not this cache's layout cannot reuse or overwrite its
        // verdict. Callers re-layout before asking for a real comparison.
        if (columns != self.columns or self.cache == null) return false;
        if (self.flow_match) |cached| return cached;
        const matched = shown.matches(self.lines, columns);
        self.flow_match = matched;
        return matched;
    }

    fn stageFlow(self: *Record, a: std.mem.Allocator, count: usize) !bool {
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

    fn setCommand(self: *Record, a: std.mem.Allocator, caption: presentation.Caption, outcome: presentation.Outcome, duration_ms: ?u64) !void {
        std.debug.assert(self.body.items.len == 0 and self.command_spans.items.len == 0);
        const label = try presentation.commandText(a, caption, outcome, " ");
        defer a.free(label);
        try self.command_spans.ensureUnusedCapacity(a, 1);
        const start = self.body.items.len;
        const label_start = start + presentation.commandPrefixLen(caption, outcome, " ");
        try self.append(a, label);
        self.command_row = true;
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
    fn attachTail(self: *Record, a: std.mem.Allocator, columns: usize) !void {
        if (self.tail != null) return;
        self.tail = try plain_tail.Tail.create(a, if (columns == 0) 80 else columns, reasoning_tail_rows, reasoning_tail_bytes);
    }

    /// Retire the current source generation and its pending coverage.
    fn resetStream(self: *Record) !void {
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

    fn append(self: *Record, a: std.mem.Allocator, bytes: []const u8) !void {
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

    fn commandRowCount(self: *const Record) usize {
        std.debug.assert(self.batch == null);
        return 1 + @as(usize, @intFromBool(self.failure_reason != null));
    }

    fn renderCommandRows(self: *const Record, arena: std.mem.Allocator, columns: usize, rows: [][]const u8) !void {
        std.debug.assert(rows.len == self.commandRowCount());
        rows[0] = try numberedCommandLine(arena, self.tool_number, self.body.items, self.command_spans.items, columns, self.duration_ms, null);
        if (self.failure_reason) |reason| rows[1] = try presentation.failureReasonLine(arena, reason, columns);
    }

    /// 按列宽渲染为显示行并缓存；缓存有效（列宽未变）时直接返回。
    fn layout(self: *Record, a: std.mem.Allocator, columns: usize) !void {
        if (self.cache != null and self.columns == columns) {
            // The cached slices borrow Body's render. A completed zero-row
            // frame can release its pin while leaving this cache intact; repin
            // through build before using the slices or their coverage as proof.
            if (self.stream == null or self.stream.?.pinned) return;
        }
        self.invalidate();

        // 渲染用的临时内存放在独立 arena 中，成功后整体交给 self.cache 持有。
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const temp = arena.allocator();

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
                // Sticky display limit is explicit inside the three-row window;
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

        if (self.command_row) {
            if (self.batch) |batch| {
                var lines: std.ArrayList([]const u8) = .empty;
                try appendBatchLines(temp, &lines, self.tool_number, batch, columns, null, 0, self.command_spans.items[0].outcome, self.duration_ms);
                if (self.batch_not_started) lines.items[0] = try numberedCommandLine(temp, self.tool_number, self.body.items, self.command_spans.items, columns, null, null);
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
        if (self.notice_duration_ms == null and !self.notice_blank_after) return lines;
        const after = lines.len + @intFromBool(self.notice_blank_after);
        const rows = try temp.alloc([]const u8, after + @intFromBool(self.notice_duration_ms != null));
        @memcpy(rows[0..lines.len], lines);
        if (self.notice_blank_after) rows[lines.len] = "";
        if (self.notice_duration_ms) |ms| {
            const summary = try presentation.taskSummaryLine(temp, self.notice_tool_calls, self.notice_files_edited, ms, columns);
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

    fn noticeTone(self: *const Record) []const u8 {
        return switch (self.notice_level) {
            .plain => theme.muted,
            .success => theme.success,
            .warning => theme.caution,
            .failure => theme.failure,
        };
    }
};

const ApprovalChoice = enum { allow_once, deny };
/// Fixed-width approval choices. The surrounding spaces belong to the inverse
/// block, so switching the selection never shifts either label.
const approval_allow_label = " Allow once ";
const approval_deny_label = " Deny ";
const key_rejected_hint = "Key rejected. Press Ctrl-U to clear it, then try again.";
const key_empty_hint = "Enter the API key, then press Enter.";
const selected_login_hint = "Use /login to sign in to the selected provider.";

const Permission = struct {
    id: u64,
    description: []const u8,
    clipped: bool,
    choice: ApprovalChoice = .allow_once,
    /// Remote control epoch the approval was displayed in; 0 for local.
    epoch: u64 = 0,
};

/// UI-owned callbacks; the application owns the runtime and configuration lifetime.
pub const Connection = struct {
    pub const ModelChoice = settings_model_module.Choice;
    /// The frontend's startup HOME, never its current project or process cwd.
    home_dir: ?[]const u8 = null,
    image_fn: ?*const fn (*anyopaque, ModelChoice) anyerror!void = null,
    suggestion_model_fn: ?*const fn (*anyopaque, ModelChoice) anyerror!void = null,
    preference_fn: ?*const fn (*anyopaque, preference.Key, ?u32) anyerror!void = null,
    /// Exact proxy-model routing toggle: the owner saves the list and
    /// republishes its snapshot. Settings only; no network request here.
    proxy_fn: ?*const fn (*anyopaque, []const u8, bool) anyerror!void = null,
    /// Owner saves (host:port or [IPv6]:port) or clears (empty) the endpoint.
    /// Settings only; the main route changes with the next session.
    proxy_address_fn: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    context: *anyopaque,
    current_fn: *const fn (*anyopaque) State,
    configure_fn: *const fn (*anyopaque, []const u8) anyerror!void,
    /// Owner callbacks; no network calls. Model selection stays local and
    /// idle-only; effort/cycle-effort are the only two operations also issued
    /// while the main task runs, and the owner queues that value for the next
    /// request boundary instead of mutating a live request's configuration.
    select_model_fn: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    configure_provider_fn: ?*const fn (*anyopaque, core_config.providers.Id, []const u8) anyerror!void = null,
    codex_login_fn: ?*const fn (*anyopaque, corecodex.Action, u64) anyerror!void = null,
    set_effort_fn: ?*const fn (*anyopaque, shared.ReasoningEffort) anyerror!void = null,
    /// Explicit owner-side action may adopt newly discovered missing capability
    /// metadata. Redraw snapshots and existing accepted maps remain frozen.
    cycle_effort_fn: ?*const fn (*anyopaque) anyerror!shared.ReasoningEffort = null,
    /// Startup-only borrowed context, consumed before any worker exists.
    initial_history_fn: ?*const fn (*anyopaque) []const p.Message = null,
    /// Explicit metadata refresh and bounded owner polling, separate from LLM jobs.
    refresh_models_fn: ?*const fn (*anyopaque) anyerror!void = null,
    poll_models_fn: ?*const fn (*anyopaque, bool) bool = null,
    background_jobs_fn: ?*const fn (*anyopaque, std.mem.Allocator) anyerror![]background_status.Job = null,
    peek_background_fn: ?*const fn (*anyopaque) ?background_status.Terminal = null,
    take_background_fn: ?*const fn (*anyopaque, background_status.Id) void = null,
    /// Local foreground task lifecycle. The owner marks its own shared
    /// configuration as owned between begin and the matching joined, so a
    /// request boundary never reads a selection that is still being published.
    /// A remote backend already owns its task; that path never calls these.
    task_begin_fn: ?*const fn (*anyopaque) anyerror!void = null,
    task_joined_fn: ?*const fn (*anyopaque) void = null,
    /// Owner-only, once after joining a successful local prompt (not shutdown).
    prompt_succeeded_fn: ?*const fn (*anyopaque, []const u8) void = null,
    /// Optional remote session adapter (daemon --connect / --attach). When set,
    /// the TUI never dereferences a Runtime: tasks, Inbox, approvals and
    /// checkpoints stay owned by the backend and the UI only submits, ACKs and
    /// renders. Absent keeps the original local foreground ownership path.
    session_client: ?session_client.Client = null,
    /// Optional nonblocking command/completion channel. Queue admission never
    /// authorizes optimistic UI success or bypasses the existing frame ACK.
    async_actions: ?remote_action.Channel = null,

    pub const State = struct {
        runtime: ?*r.Runtime,
        /// Remote session is attachable: submitting plus model/settings UI are
        /// allowed even though `runtime` is null. Two session owners never
        /// coexist for one connection.
        available: bool = false,
        /// Owner-reported task activity of the attached remote session.
        busy: bool = false,
        /// Controller epoch; a change invalidates old approvals and queue sends.
        control_epoch: u64 = 0,
        project_dir: ?[]const u8 = null,
        /// Only an attached view with a verified project and session can use its display ledger.
        command_history: enum { none, read_only, writable } = .none,
        usage_totals: @import("../core/session_usage.zig").Totals = .{},
        quota: @import("../core/quota.zig").View = .{},
        /// Immutable app-prepared startup snapshot; no runtime dereference in draw.
        initial_context: ?r.ContextSnapshot = null,
        model: []const u8,
        /// Immutable owner snapshot, valid even without a journal submission.
        session_id: ?[32]u8 = null,
        /// Metadata-only catalog for this endpoint; never a credential catalog.
        models: []const core_config.Model = &.{},
        /// Nonsecret logged-in aliases filter the flat model list. Empty means
        /// no logged-in provider, never "all providers".
        model_providers: []const ModelProvider = &.{},
        model_context_official: []const bool = &.{},
        model_disabled: []const bool = &.{},
        context_official: bool = false,
        metadata_refresh: @import("../core/metadata_refresh.zig").Event = .{},
        selection_name: ?[]const u8 = null,
        provider: ?core_config.providers.Id = null,
        /// Nonsecret configured-status bits; never credential bytes.
        configured_providers: u8 = 0,
        codex_login: corecodex.View = .{},
        allow_custom_models: bool = true,
        context_limit: u32 = 0,
        image_enabled: bool = false,
        image_models: []const core_config.Model = &.{},
        image_model: ?[]const u8 = null,
        suggestion_models: []const core_config.Model = &.{},
        suggestion_model: ?[]const u8 = null,
        background: background_status.View = .{},
        tasks: subagent_status.View = .{},
        suggestion: @import("../core/suggestion.zig").View = .{},
        /// Owner-published proxy host/port availability; never inferred or guessed.
        proxy_configured: bool = false,
        /// Owner-published bare host (IPv6 without brackets); null means none.
        proxy_address: ?[]const u8 = null,
        proxy_port: u16 = 0,
        /// Exact provider/raw-ID strings routed through that proxy, in order.
        proxy_models: []const []const u8 = &.{},
        global_settings_available: bool = true,
        limits: core_config.Limits = .{},
        /// Immutable configured request option, not inferred from stream time.
        reasoning_effort: shared.ReasoningEffort = .unspecified,
        /// Default preference awaiting an exact capability map; not a wire option.
        pending_default_effort: ?shared.ReasoningEffort = null,
        /// Capability metadata prepared by the owner; zero means unknown.
        effort_levels: shared.activity.EffortSet = .{},
        settings_error: ?anyerror = null,
        settings_notice: ?SettingsNotice = null,
        base_url: []const u8,
        /// 由应用层以原子状态发布；UI 不读日志文件、不持有其写入器。
        log_error: ?anyerror = null,
        checkpoint_error: ?anyerror = null,
        title_error: ?anyerror = null,
    };

    pub fn current(self: Connection) State {
        return self.current_fn(self.context);
    }

    pub fn peekBackground(self: Connection) ?background_status.Terminal {
        const callback = self.peek_background_fn orelse return null;
        return callback(self.context);
    }

    pub fn takeBackground(self: Connection, id: background_status.Id) void {
        const callback = self.take_background_fn orelse return;
        callback(self.context, id);
    }

    pub fn configure(self: Connection, key: []const u8) !void {
        try self.configure_fn(self.context, key);
    }
    pub fn configureProvider(self: Connection, provider: core_config.providers.Id, key: []const u8) !void {
        const callback = self.configure_provider_fn orelse return error.SelectionUnavailable;
        try callback(self.context, provider, key);
    }
    pub fn codexLogin(self: Connection, action: corecodex.Action, generation: u64) !void {
        const callback = self.codex_login_fn orelse return error.SelectionUnavailable;
        try callback(self.context, action, generation);
    }
    pub fn selectModel(self: Connection, name: []const u8) !void {
        const callback = self.select_model_fn orelse return error.SelectionUnavailable;
        try callback(self.context, name);
    }
    pub fn setEffort(self: Connection, effort: shared.ReasoningEffort) !void {
        const callback = self.set_effort_fn orelse return error.SelectionUnavailable;
        try callback(self.context, effort);
    }
};

fn codexAuthorizationUrl(view: *const corecodex.View) []const u8 {
    if (view.url_len > view.url.len) return "";
    const url = view.authorizationUrl();
    return if (corecodex.validAuthorizationUrl(url)) url else "";
}

/// Configured means a local Runtime exists or a remote session is available;
/// never infer it from model text or from the absence of a Runtime alone.
fn configured(state: Connection.State) bool {
    return state.runtime != null or state.available;
}

const SetupHint = enum {
    login,
    model,
    unconfigured,

    fn text(setup: SetupHint) []const u8 {
        return switch (setup) {
            .login => selected_login_hint,
            .model => "Model unavailable: select /model",
            .unconfigured => "Not configured: /login, then /model",
        };
    }
};

fn missingSetupHint(state: Connection.State) SetupHint {
    if (state.model.len != 0) return .login;
    return if (state.model_providers.len == 0) .unconfigured else .model;
}

/// These exact owner-published setup conditions are ongoing states, not
/// completed operations. Other settings notices remain transcript advisories.
fn setupHint(state: Connection.State) ?SetupHint {
    if (configured(state)) return null;
    const notice = state.settings_notice orelse return null;
    return switch (notice.kind) {
        .login_required => .login,
        .model_unavailable => .model,
        else => null,
    };
}

/// Frontend-only launch data, never a session state or transcript record.
pub const SshWelcome = struct { peer: ?[]const u8, project: []const u8 };

/// TUI 入口：打开终端，运行事件循环直到退出，并恢复终端属性。返回进程退出码。
pub fn run(a: std.mem.Allocator, io: Io, connection: Connection, bridge: *bridge_module.Bridge, cancel: *p.Cancellation, owner: @import("../app/cli.zig").WorkerOwner, welcome: ?SshWelcome) !u8 {
    // Snapshot immutable identity BEFORE the loop; never inspect writer Store.
    const session_id = connection.current().session_id;
    if (session_id) |id| for (id) |byte| {
        if (!((byte >= '0' and byte <= '9') or (byte >= 'a' and byte <= 'f'))) return error.InvalidSessionID;
    };
    // Caller initialized the C.UTF-8 width locale before starting application I/O.
    // 打开终端并进入 TUI 模式；终端属性由 terminal 模块保存，退出时恢复。
    var terminal = try terminal_module.Terminal.open();
    // defer 逆序执行：先 ui.deinit（等待 worker 结束），再 terminal.deinit（恢复终端）。
    defer terminal.deinit();
    const entry = terminal.entryPosition(io, .{ .stopped_fn = entryInterrupted });
    const initial_size = terminal.size();
    const origin = if (entry) |value| if (value.row < initial_size.rows and
        value.size.rows == initial_size.rows and value.size.columns == initial_size.columns) value else null else null;
    if (connection.async_actions) |actions| try terminal.setNotification(actions.wake_fd);
    var ui = Ui{ .allocator = a, .io = io, .connection = connection, .bridge = bridge, .cancel = cancel, .terminal = &terminal, .size = initial_size, .entry_origin = origin, .natural_flow = true, .editor = .{ .allocator = a }, .job = .{ .runtime = undefined, .cancel = cancel, .prompt = "" } };
    defer ui.deinit();
    ui.startup = if (welcome) |ssh| try .initSsh(a, owner, initial_size.columns, ssh) else .init(owner, initial_size.columns);
    ui.observed_refresh = connection.current().metadata_refresh; // Baseline is state, not a new completion.

    // Enter in normal flow without replaying pre-existing terminal history;
    // the composer moves down with output until it reaches the bottom.
    // Remote attach may already own a running task; adopt its epoch before the
    // first frame so a stale approval or queue send cannot cross sessions.
    if (connection.session_client) |client| ui.adoptRemoteSession(client) else {
        ui.baselineSuggestionNotice();
        ui.seedLocalInputHistory();
    }
    ui.showSavedCommands();

    // 事件循环出错时直接返回，资源释放交给上面的 defer。
    const result = ui.loop() catch |err| {
        // ui.deinit joins its worker before terminal.deinit restores attributes.
        return err;
    };

    // Leave the last displayed prompt in native history. Terminal.restore
    // releases the terminal modes and moves the next writer to a fresh line.
    return finishExit(&terminal, result, ui.exitQuota(), interrupt.signal);
}

fn entryInterrupted(_: ?*const anyopaque) bool {
    return interrupt.signal() != 0;
}

fn finishExit(terminal: *terminal_module.Terminal, result: u8, quota: ?@import("../core/quota.zig").View, read_signal: *const fn () u8) !u8 {
    if (!terminal.restore()) return error.TerminalRestoreFailed;
    const signal = read_signal();
    if (signal != 0) return 128 + signal;
    if (result == 0) if (quota) |view| {
        const Signal = struct {
            read: *const fn () u8,

            fn stopped(ctx: ?*const anyopaque) bool {
                const self: *const @This() = @ptrCast(@alignCast(ctx.?));
                return self.read() != 0;
            }
        };
        const guard: Signal = .{ .read = read_signal };
        var buf: [128]u8 = undefined;
        terminal.writeAfterRestoreStopped(@import("usage.zig").exitLine(&buf, view), .{ .context = &guard, .stopped_fn = Signal.stopped }) catch |err| switch (err) {
            error.Canceled => return 128 + read_signal(),
            else => return err,
        };
    };
    const final_signal = read_signal();
    return if (final_signal != 0) 128 + final_signal else result;
}

/// Footer placeholder owned by an admitted-but-unaccepted control request.
/// Only this exact text may be replaced by a later failure/obsolete receipt.
const pending_session_notice = "Waiting for session...";
const directory_idle_hint = "Changing projects requires an idle session";
const canceling_notice = "Canceling...";
const canceled_notice = "Task canceled";

/// TUI 的全部状态。只在 UI 线程（run/loop）中访问；后台 Job 只通过 bridge 与之通信。
const AsyncPurpose = enum { submit, enqueue, withdraw, manage, switch_session, change_directory, approve, cancel, cancel_clear, open_stop, release_stop, configure, codex_login, model, effort, preference, image, suggestion_model, proxy, proxy_address, refresh };
// Only an accepted submission can bind a launcher review to its first session.
const AcceptedReview = enum {
    review,
    persist_review_git,

    fn deliver(self: AcceptedReview, ui: *Ui) void {
        switch (self) {
            .review => ui.recordSlash(.review),
            .persist_review_git => ui.persistSlash(.review_git), // Already echoed on picker open.
        }
    }
};
const AsyncPending = struct {
    ticket: u64,
    purpose: AsyncPurpose,
    waiting_event: ?u64 = null,
    original_editor: []u8,
    editor_revision: u64,
    epoch: u64,
    permission_id: ?u64,
    inherited: bool = false,
    // A generated review owns its picker selection, not the current composer.
    git_review_generation: ?u64 = null,
    accepted_review: ?AcceptedReview = null,
    previous_effort: shared.ReasoningEffort,
    settings_generation: u64,
    stop_instance: u64,
    // Only when an owner terminal beats this control receipt. Never delays
    // settling the task; an obsolete/failed ticket simply frees the caption.
    canceled_preview: ?tool_views_module.Entry = null,
    record: ?Record = null,
    history_entry: ?[]u8 = null,

    fn ownsWaiting(self: *const AsyncPending, notice: ForegroundNotice) bool {
        return notice.kind == .waiting and self.waiting_event == notice.event;
    }

    fn deinit(self: *AsyncPending, a: std.mem.Allocator) void {
        if (self.canceled_preview) |entry| entry.caption.deinit(a);
        if (self.record) |*record| record.deinit(a);
        if (self.history_entry) |entry| @import("input_history.zig").History.discard(a, entry);
        std.crypto.secureZero(u8, self.original_editor);
        a.free(self.original_editor);
    }
};

const FrameRecord = struct {
    record_id: u64,
    generation: u64,
    stream_rows: usize = 0,
    /// A zero-row metadata render staged in an unobscured frame.
    metadata_staged: bool = false,
    output_candidate: bool = false,
    flow_change: bool = false,
    flow_prefix: ?StreamPrefix = null,
    flow_layout_valid: bool = false,
    /// Absolute accepted source end this frame actually displayed for the
    /// record, captured from the pinned render BEFORE `Body.commit`. Zero means
    /// no source was proven visible by this frame.
    visible_source_end: usize = 0,
    /// Candidates captured before commit: coverage of the whole pinned render,
    /// and coverage of the frozen prefix rows that went to native scrollback.
    stream_full_end: usize = 0,
    stream_prefix_end: usize = 0,
    /// This record has no undisplayed row left over after this frame's layout:
    /// every row either went to native scrollback or sits inside the visible
    /// mutable tail. A cropped/overlaid tail is never "complete".
    visible_complete: bool = false,
    /// Index into the frame's mutable tail where this record's tail rows begin,
    /// and how many rows it contributed. Used only to decide `visible_complete`
    /// after the final tail crop is known.
    tail_line_start: usize = 0,
    tail_rows: usize = 0,
    /// Thinking is a rolling window: its proof is "the newest rows are on
    /// screen", not "every retained row exists".
    reasoning: bool = false,
};

/// One admitted live event's display obligation. Created only AFTER the event
/// was successfully applied, so its target is state the UI really owns; nothing
/// here is a prediction. Fences keep the admitted order and are never merged
/// while their proof is outstanding, so an unmet hole can never swallow a later
/// independently shown event.
///
/// `record_id == 0` means the event has no display record of its own (owner
/// state, usage, captions): a complete fresh frame staged after application
/// proves it. A record fence needs that record's rows actually displayed, so a
/// retained mutable window can still be acknowledged without waiting for EOF.
const DeliveryFence = struct {
    epoch: u64,
    /// Highest sequence this entry covers (its own sequence, or the last of an
    /// already-enqueued proven run).
    sequence: u64,
    /// Lowest sequence of that run; equals `sequence` for a single event.
    first: u64 = 0,
    record_id: u64 = 0,
    generation: u64 = 0,
    /// Absolute accepted source end that must be visible for this record.
    /// Zero for records without an incremental body (a whole-row obligation).
    target: usize = 0,
    reasoning: bool = false,
    permission_id: ?u64 = null,
    permission_epoch: u64 = 0,
    proven: bool = false,
    /// Its exact interval was already handed to the delivery ACK channel. The
    /// proof is retained (compactly) only to advance the contiguous watermark.
    enqueued: bool = false,
};

/// Bounded per-event fences, one per admitted live sequence and never merged:
/// an unmovable later target must not swallow earlier already-shown proof. The
/// bound is real backpressure, not a discard policy (`displayBackpressured`).
const delivery_fence_capacity = 256;

/// What an applied live payload actually advanced. `source` distinguishes a
/// payload that appended new source bytes from one that carried none (an
/// exactly empty text/reasoning delta): an empty increment owns no source
/// obligation, so it must never inherit the current body's accepted end.
const DeliveryReceipt = struct { id: u64, generation: u64, reasoning: bool = false, source: bool = true, permission_id: ?u64 = null, permission_epoch: u64 = 0 };

const queue_retry_initial_ms: u64 = 250;
const queue_retry_max_ms: u64 = 5_000;

const DetailKind = enum { jobs, usage };
const TerminalNotice = struct { result: r.Terminal, quota: [96]u8 = undefined, quota_len: usize = 0 };

// One bounded title or detail, plus ID, phase, elapsed time and unread count.
const TaskLineBuffer = [@sizeOf(subagent_status.Text) + 128]u8;

fn taskHeight(row: *const subagent_status.Row) usize {
    return switch (row.phase) {
        .running, .stopping => 2,
        else => 1,
    };
}

fn elapsedSeconds(buf: []u8, ms: u64) []const u8 {
    const seconds = ms / 1000;
    return if (seconds < 60) std.fmt.bufPrint(buf, "{d}s", .{seconds}) catch unreachable else std.fmt.bufPrint(buf, "{d}m{d:0>2}s", .{ seconds / 60, seconds % 60 }) catch unreachable;
}

/// Return whether this painted header contains a live clock. Keep unread and
/// phase ahead of a long title; never start a replacement clock on reattach.
fn writeTask(w: *Io.Writer, row: *const subagent_status.Row, columns: usize, now: u64) !bool {
    var id_buf: [24]u8 = undefined;
    var unread_buf: [32]u8 = undefined;
    var elapsed_buf: [32]u8 = undefined;
    const id = std.fmt.bufPrint(&id_buf, "#{d}", .{row.id}) catch unreachable;
    const unread = if (row.unread == 0) "" else std.fmt.bufPrint(&unread_buf, " · {d} unread", .{row.unread}) catch unreachable;
    const phase = @tagName(row.phase);
    const active = taskHeight(row) == 2;
    const ms: ?u64 = if (active) (if (row.started_ms) |start| now -| start else null) else row.duration_ms;
    const elapsed = if (ms) |value| elapsedSeconds(&elapsed_buf, value) else "";
    const room = columns -| (id.len + 3 + phase.len + text.width(unread));
    const show_time = elapsed.len != 0 and room >= 3 + elapsed.len;
    const name_room = if (show_time) room - 3 - elapsed.len else room;
    const name = row.name.slice()[0..text.fitBytes(row.name.slice(), name_room -| 1)];
    try w.writeAll(id);
    if (name.len != 0) try w.print(" {s}", .{name});
    try w.print(" · {s}", .{phase});
    if (show_time) try w.print(" · {s}", .{elapsed});
    try w.writeAll(unread);
    return active and show_time;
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

/// Frame-owned prefix in launch order. `total` includes jobs outside the
/// captured viewport; /jobs is the explicit full list, not a polling source.
const BackgroundWindow = struct {
    jobs: []const background_status.Job,
    total: usize,

    fn desired(self: BackgroundWindow) usize {
        if (self.total <= 1 or self.jobs.len == 0) return @intFromBool(self.total != 0);
        return 1 + self.jobs.len + @intFromBool(self.jobs.len < self.total);
    }

    fn line(self: BackgroundWindow, ui: *Ui, a: std.mem.Allocator, index: usize, count: usize) ![]const u8 {
        if (self.total == 1 and self.jobs.len != 0) return ui.backgroundJobLine(a, self.jobs[0], true);
        if (count == 1) return std.fmt.allocPrint(a, "background: +{d} more · /jobs", .{self.total});
        if (index == 0) return "background:";
        if (index == count - 1 and count - 1 < self.total)
            return std.fmt.allocPrint(a, "  +{d} more · /jobs", .{self.total - (count - 2)});
        return ui.backgroundJobLine(a, self.jobs[index - 1], false);
    }
};

const TaskBand = struct {
    top: usize = 0,
    shown: usize = 0, // logical tasks, independent of their rendered heights
    total: usize = 0,
    body: usize = 0, // physical rows, excluding the pager hint
    capacity: usize = 0,
    hint: bool = false,

    fn count(self: TaskBand) usize {
        return self.body + @intFromBool(self.hint);
    }

    fn lines(self: TaskBand, window: TaskWindow) Lines {
        return .{ .band = self, .available = window.available, .rows = if (self.shown == 0) &.{} else window.rows[self.top - window.first ..][0..self.shown] };
    }

    const Lines = struct {
        band: TaskBand,
        available: bool,
        rows: []const subagent_status.Row,
        item: usize = 0,
        emitted: usize = 0,
        detail: bool = false,
        live_clock: bool = false,

        fn next(self: *Lines, buf: []u8, cols: usize, now: u64) []const u8 {
            var w = Io.Writer.fixed(buf);
            if (self.emitted == self.band.body) {
                w.print("PgUp/PgDn · {d}–{d}/{d}", .{ self.band.top + 1, self.band.top + self.band.shown, self.band.total }) catch unreachable;
            } else {
                const row = &self.rows[self.item];
                if (self.detail) {
                    const ticking = writeTaskDetail(&w, row, cols, if (self.available) now else null) catch unreachable;
                    self.live_clock = self.live_clock or ticking;
                    self.detail = false;
                } else {
                    const ticking = writeTask(&w, row, cols, now) catch unreachable;
                    self.live_clock = self.live_clock or ticking;
                    self.detail = taskHeight(row) == 2;
                }
                if (!self.detail) self.item += 1;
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
const TaskWindow = struct {
    rows: []const subagent_status.Row = &.{},
    first: usize = 0,
    total: usize = 0,
    height: usize = 0,

    available: bool = false,

    fn capture(a: std.mem.Allocator, state: Connection.State, wanted: usize, height: usize) !TaskWindow {
        const rows = state.tasks.rows;
        const first = @min(wanted, rows.len -| height);
        const end = @min(rows.len, wanted +| height);
        return .{ .rows = try a.dupe(subagent_status.Row, rows[first..end]), .first = first, .total = rows.len, .height = height, .available = configured(state) };
    }

    fn borrow(state: Connection.State) TaskWindow {
        const rows = state.tasks.rows;
        return .{ .rows = rows, .total = rows.len, .height = rows.len, .available = configured(state) };
    }

    fn row(self: TaskWindow, index: usize) *const subagent_status.Row {
        return &self.rows[index - self.first];
    }

    fn footprint(self: TaskWindow, budget: usize) usize {
        if (self.total >= budget) return budget;
        var used: usize = 0;
        for (self.rows) |*child| used += taskHeight(child);
        return @min(budget, used);
    }

    fn fit(self: TaskWindow, budget: usize, wanted: usize) TaskBand {
        if (budget == 0 or self.total == 0) return .{};
        // Only count the entire registry when it is at most a viewport long.
        const overflow = self.total > budget or self.footprint(budget + 1) > budget;
        var top = if (overflow) @min(wanted, self.total - 1) else 0;
        // A pager hint may use spare space, never the current task's detail.
        // Paging itself follows the ACKed logical range, not this decoration.
        const hint = overflow and budget > taskHeight(self.row(top));
        const capacity = budget - @intFromBool(hint);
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
        return .{ .top = top, .shown = end - top, .total = self.total, .body = used, .capacity = capacity, .hint = hint };
    }

    fn visibleHash(self: TaskWindow, band: TaskBand, cols: usize, now: u64) u64 {
        var hash = std.hash.Wyhash.init(0);
        var buf: TaskLineBuffer = undefined;
        var lines = band.lines(self);
        for (0..band.count()) |_| {
            hash.update(lines.next(&buf, cols, now));
            hash.update("\n");
        }
        return hash.final();
    }

    fn unchanged(self: TaskWindow, current: TaskWindow, wanted: usize, budget: usize, cols: usize, now: u64) bool {
        if (@min(wanted, self.total -| budget) < self.first or @min(self.total, wanted +| budget) > self.first + self.rows.len) return false;
        const old = self.fit(budget, wanted);
        const next = current.fit(budget, wanted);
        if (old.count() != next.count() or old.shown != next.shown or old.hint != next.hint) return false;
        // Even without a hint the acknowledged range authorizes page keys.
        if (old.top != next.top or old.total != next.total) return false;
        for (0..old.shown) |i| {
            if (self.available != current.available or !std.meta.eql(self.row(old.top + i).*, current.row(next.top + i).*))
                return self.visibleHash(old, cols, now) == current.visibleHash(next, cols, now);
        }
        return true;
    }
};

/// One explicit, read-only owner snapshot. Wrap protected display captions once
/// per terminal width; scrolling and animation never query the owner again.
const JobsPanel = struct {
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

    fn load(self: *JobsPanel, a: std.mem.Allocator, jobs: []const background_status.Job, now: u64) !void {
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

    fn rows(self: *JobsPanel, a: std.mem.Allocator, cols: usize, limit: usize) ![]const []const u8 {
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
        return all[self.top..][0..self.page];
    }

    fn deinit(self: *JobsPanel, a: std.mem.Allocator) void {
        if (self.wrapped) |wrapped| markdown.release(a, wrapped);
        if (self.document) |doc| a.free(doc);
        if (self.launcher) |path| a.free(path);
    }
};

const DirectoryMenu = struct {
    project: []const u8,
    partial: []const u8,
    items: [][]const u8,
    moved: bool = false,

    /// The popup paints the leaf; editing and switching retain the complete
    /// spelling, including the user's relative or ~/ prefix.
    fn rows(self: DirectoryMenu, a: std.mem.Allocator, index: usize, cols: usize, limit: usize) !command_menu_module.Rows {
        const count = @min(10, limit, self.items.len);
        const start = @min(index -| count / 2, self.items.len - count);
        const lines = try a.alloc([]const u8, count); // frame arena
        var can_confirm = false;
        for (self.items[start..][0..count], lines, start..) |item, *line, i| {
            const leaf = std.fs.path.basename(item);
            // Delimit edge spaces. Also quote a literal already delimited by
            // quotes so two different names cannot acquire the same label.
            const label = if (leaf[0] == ' ' or leaf[leaf.len - 1] == ' ' or (leaf[0] == '"' and leaf[leaf.len - 1] == '"'))
                try std.json.Stringify.valueAlloc(a, leaf, .{})
            else
                leaf;
            const n = text.fitBytes(label, cols -| 2);
            line.* = try std.mem.concat(a, u8, &.{ if (i == index) "> " else "  ", label[0..n] });
            if (i == index) can_confirm = cols >= 2 and n == label.len;
        }
        return .{ .lines = lines, .selected_line = if (count != 0) index - start else null, .can_confirm = can_confirm };
    }
};

const Ui = struct {
    const DividerCut = struct { id: u64, end: usize };

    // Text stays with its owner. Only a painted row grants Tab authority.
    const SuggestionFrame = struct {
        status: @import("../core/suggestion.zig").Status,
        generation: u64,
        text_hash: u64,
        epoch: u64,
        session: ?[32]u8,
        revision: u64,
        task_epoch: u64,
    };

    /// 分配显示记录、草稿与帧缓冲的内存分配器。
    allocator: std.mem.Allocator,
    io: Io,
    connection: Connection,
    async_pending: [8]?AsyncPending = @splat(null),
    async_stop_intent: u64 = 0,
    stop_instance: u64 = 0,
    withdrawn_draft: ?[]u8 = null,
    /// 事件队列与审批应答通道，运行时与 UI 的唯一桥梁。
    bridge: *bridge_module.Bridge,
    /// 取消信号，与后台任务共享。
    cancel: *p.Cancellation,
    terminal: *terminal_module.Terminal,
    title_buf: [255]u8 = undefined,
    title_len: usize = 0,
    secret: input.SecretInput = .{},
    secret_mode: bool = false,
    /// After a secret paste, trailing bytes remain quarantined until explicit clear.
    secret_quarantine: bool = false,
    /// 输入框编辑器（UTF-8 字节缓冲）。
    editor: input.Editor,
    editor_revision: u64 = 0,
    observed_suggestion: ?SuggestionFrame = null,
    /// Null while a remote baseline ahead of its ordered cutoff is still withheld.
    suggestion_notice_floor: ?u64 = 0,
    observed_tasks: TaskWindow = .{},
    task_top: usize = 0,
    task_reserved: usize = 1,
    staged_band: TaskBand = .{},
    staged_editor_revision: u64 = 0,
    task_page_acked: bool = false,
    task_clock_visible: bool = false,
    resized_task_hash: ?u64 = null,
    frame_suggestion: ?SuggestionFrame = null,
    displayed_suggestion: ?SuggestionFrame = null,
    input_history: @import("input_history.zig").History = .{},
    /// True when this session was seeded from the owner's checkpoint snapshot,
    /// not from display replay. Reset on a session view replacement.
    input_history_seeded: bool = false,
    history_draft: ?input.Editor = null,
    history_draft_pasted: bool = false,
    history_draft_command_mode: bool = false,
    vertical_column: ?usize = null,
    /// 终端输入解析器，处理转义序列与粘贴边界。
    parser: input.Parser = .{},
    editor_pasted: bool = false,
    /// The leading `!` is represented by the composer marker, not editor text.
    command_mode: bool = false,
    model_picker: ?picker_module.Picker = null,
    provider_picker: provider_picker_module.Picker = .{},
    provider_open: bool = false,
    codex_open: bool = false,
    /// Start/cancel was admitted to the async channel but the owner has not
    /// accepted it yet. No panel is displayed until the receipt arrives.
    codex_opening: bool = false,
    codex_from_launcher: bool = false,
    codex_baseline: u64 = 0,
    codex_generation: ?u64 = null,
    codex_cancel_waiting: bool = false,
    codex_submitted: bool = false,
    codex_quarantine: bool = false,
    codex_paste_allowed: bool = false,
    codex_return_visible: bool = false,
    frame_codex_return: bool = false,
    displayed_codex_generation: ?u64 = null,
    codex_callback: input.BoundedSecretInput(corecodex.max_callback_bytes) = .{},
    codex_view_hash: u64 = 0,
    settings_open: bool = false,
    settings_model_picker: SettingsModelPicker = .none,
    /// Searchable multi-select proxy child. Enter saves one exact model.
    proxy_open: bool = false,
    /// Proxy second level: Address and Models rows.
    proxy_sub_open: bool = false,
    /// Proxy address editor; the submenu stays visible above it.
    proxy_address_open: bool = false,
    settings_value_picker: ?settings_value_module.Picker = null,
    settings_return_selected: usize = 0,
    settings_menu: settings_menu_module.Menu = .{},
    displayed_settings_generation: ?u64 = null,
    frame_settings_generation: ?u64 = null,
    displayed_picker_fingerprint: ?settings_model_module.Fingerprint = null,
    frame_picker_fingerprint: ?settings_model_module.Fingerprint = null,
    displayed_proxy_fingerprint: ?proxy_picker_module.Fingerprint = null,
    frame_proxy_fingerprint: ?proxy_picker_module.Fingerprint = null,
    /// The active Settings child borrows the editor; the parent draft is not a query.
    settings_draft: ?input.Editor = null,
    provider_choices: provider_picker_module.Choices = .{},
    displayed_provider_generation: ?u64 = null,
    frame_provider_generation: ?u64 = null,
    pending_codex_generation: ?u64 = null,
    secret_provider: ?core_config.providers.Id = null,
    /// Non-modal slash-command suggestions shown above the composer while the
    /// editor holds a bare command token. Local only; never executes by itself.
    jobs: ?JobsPanel = null,
    jobs_displaced: bool = false,
    frame_replaces_jobs: bool = false,
    jobs_tool_visible: bool = false,
    resume_picker: ?resume_picker_module.Picker = null,
    resume_pending: ?struct { epoch: u64, session_id: ?[32]u8, launcher: ?[]u8 } = null,
    resume_serial: u64 = 0,
    displayed_resume_generation: ?u64 = null,
    frame_resume_generation: ?u64 = null,
    frame_resume_spinning: bool = false,
    deferred_resume: ?struct { generation: u64, index: usize, id: [32]u8 } = null,
    command_menu: command_menu_module.Menu = .{},
    command_matches: command_menu_module.Matches = .{},
    directory_menu: ?DirectoryMenu = null,
    directory_browse_revision: ?u64 = null,
    directory_oom_revision: ?u64 = null,

    displayed_command_generation: ?u64 = null,
    frame_command_generation: ?u64 = null,
    model_epoch: u64 = 0,
    displayed_model_epoch: ?u64 = null,
    displayed_model_generation: ?u64 = null,
    observed_refresh: @import("../core/metadata_refresh.zig").Event = .{},
    frame_model_epoch: ?u64 = null,
    frame_model_generation: ?u64 = null,
    last_input_ms: u64 = 0,
    /// Owned display records; viewport limits do not retire source records.
    records: std.ArrayList(Record) = .empty,
    record_index: std.AutoHashMapUnmanaged(u64, usize) = .empty,
    next_record_id: u64 = 1,
    draw_record_visits: if (@import("builtin").is_test) usize else void = if (@import("builtin").is_test) 0 else {},
    /// First record that can still need drawing. Everything before it is
    /// released output or reasoning-only and only contributes the spacing kind.
    live_start: usize = 0,
    live_previous_kind: ?Kind = null,
    /// 正在流式接收的助手正文记录索引；null 表示没有草稿。
    draft: ?usize = null,
    /// 正在流式接收的推理记录索引。
    reasoning: ?usize = null,
    /// 默认在三行临时窗口显示可见推理；正文开始后丢弃，不进入滚屏/历史。
    /// 不推断或解密供应商未公开的隐藏推理。
    show_reasoning: bool = true,
    /// 当前待审批的请求；null 表示没有审批。
    permission: ?Permission = null,
    /// 最近一次真正写出到屏幕上的审批 id。只有它与 permission 一致时按键才生效，
    /// 避免用户按的键落到未显示的请求上。
    displayed_permission: ?u64 = null,
    /// The choice proven visible by the same complete frame ACK.
    displayed_permission_choice: ?ApprovalChoice = null,
    frame_permission_choice: ?ApprovalChoice = null,
    /// 审批面板的滚动偏移行数。
    permission_scroll: usize = 0,
    /// 后台任务是否正在运行。
    busy: bool = false,
    // The UI owns the only inbox. Never reach through State.runtime to draw it:
    // display fixtures intentionally contain undefined Runtime pointers.
    inbox: r.Inbox = .{},
    attached_runtime: ?*r.Runtime = null,
    queue_owner: ?struct { runtime: *r.Runtime, session: ?[32]u8 } = null,
    task_epoch: u64 = 0,
    queue_revision: u64 = 0,
    /// Bounded retry after a queued task fails to start; not queue state.
    queue_retry_at_ms: u64 = 0,
    queue_retry_delay_ms: u64 = queue_retry_initial_ms,
    stop_open: bool = false,
    stop_danger: bool = false,
    stop_generation: u64 = 0,
    stop_identity: ?StopIdentity = null,
    displayed_stop: ?u64 = null,
    frame_stop: ?u64 = null,
    /// Remote control epoch currently displayed; a change retires old ACK
    /// authority and any queue ownership for the replaced session.
    remote_epoch: u64 = 0,
    // Live delivery is admitted only after application, and proven only by a
    // complete fresh frame. A failed nonblocking enqueue retains the proof.
    delivery_epoch: u64 = 0,
    delivery_admitted: u64 = 0,
    delivery_proven: u64 = 0,
    delivery_acked: u64 = 0,
    delivery_fault: bool = false,
    /// The attached adapter has no ACK channel. Display stays truthful and the
    /// watermark stays pending; this is reported once instead of silently
    /// retiring live content the backend would resend.
    delivery_ack_unsupported: bool = false,
    /// The adapter has no exact-range ACK channel. Selective proof is retained
    /// but can never be handed over; this is reported instead of closing a hole
    /// with a cumulative claim.
    delivery_range_unsupported: bool = false,
    delivery_fences: std.ArrayListUnmanaged(DeliveryFence) = .empty,
    /// Post-application identity of the record the last event advanced.
    delivery_receipt: ?DeliveryReceipt = null,
    frame_delivery_epoch: u64 = 0,
    frame_delivery_sequence: u64 = 0,
    /// This frame wrote the applied session state (body tail, thinking window
    /// or the approval modal). A narrow/hidden frame proves nothing.
    frame_delivery_shown: bool = false,
    frame_delivery_reasoning: bool = false,
    frame_deferred_thinking: bool = false,
    terminal_delivery: ?struct { epoch: u64, sequence: u64 } = null,
    // Provenance of the finished event currently in the bridge (including unsequenced baseline items).
    replayed_terminal: bool = false,
    replay_refused: bool = false,
    remote_observed_busy: bool = false,
    remote_observed_sync: bool = false,
    remote_kind: session_client.TaskKind = .prompt,
    /// Consecutive idle observations used to settle a lost remote terminal.
    remote_idle_ticks: u8 = 0,
    /// A remote terminal was already handled while the owner still reported that
    /// same task busy. The result and its notice stay visible, but the view keeps
    /// the busy composer until ordered owner idle or a new task state event
    /// arrives; a repeated busy snapshot proves neither.
    remote_terminal_wait: bool = false,
    /// Epoch injected with the next display event; copied into the approval so
    /// the decision is bound to the session that displayed it.
    inject_epoch: u64 = 0,
    /// Owned backend notice text; never a dangling borrowed reply buffer.
    notice_owned: ?[]u8 = null,
    // Only displaced, unpublished transcript occurrences enter this view-owned FIFO.
    // Captions cannot borrow notice_owned, a reply, or the next foreground slot.
    deferred_notices: std.ArrayList(struct { kind: NoticeKind, text: []u8 }) = .empty,
    notice_gap: bool = false,

    /// An explicit quit owns exit authority; local tasks are joined first.
    ctrl_d_exit: bool = false,
    disconnect: ?struct { until_ms: u64, task_epoch: u64, staged: bool = false, shown: bool = false } = null,
    // Unlike tail_size (also needed for reflow), this proof expires on every resize.
    exit_composer_shown: bool = false,
    /// 清理未确认（CleanupFailed 等），禁止再次提交，只允许退出并检查。
    poisoned: bool = false,
    /// 是否需要重绘，由事件与按键置位。
    dirty: bool = true,
    /// Ordinary body repaints coalesce on this cadence, measured from the start
    /// of the previous draw. It is a scheduling parameter, not a latency budget.
    last_draw_ms: u64 = 0,
    status_spinner_visible: bool = false,
    /// Keyboard input pending an actual fresh draw. Cleared only when that draw
    /// is staged, so input preempts the ordinary cadence without ever cutting an
    /// already-started frame or a pending geometry/resize turn.
    urgent_draw: bool = false,
    /// Genuine input/content, unlike an animation pulse.
    display_changed: bool = true,
    /// Geometry is unproven: inhibit animation and staging until real input or
    /// content calls requestDraw. There is no timer and no automatic repair.
    resize_waiting: bool = false,
    /// UI接收状态：用于计时/忙碌标记，不显示常驻mode文字。
    mode: ?r.State = null,
    /// A compaction notice is currently waiting for its result.
    compaction_active: bool = false,
    compaction_status_id: ?u64 = null,
    /// 仅必要的错误、设置和隔离提示使用临时hint。
    notice: ForegroundNotice = .{},
    /// 切换思考档位后的短暂确认：在输入框百分比位置显示新档位，5 秒后自动恢复。
    effort_flash: ?struct { level: shared.ReasoningEffort, until_ms: u64 } = null,
    /// Actual-state advisory publication receipts, never draw receipts. Null
    /// means the fault is clear, so a cleared fault that recurs is reported
    /// again. Settings advisories instead carry producer occurrence IDs.
    settings_error_seen: ?anyerror = null,
    log_error_seen: ?anyerror = null,
    checkpoint_error_seen: ?anyerror = null,
    title_error_seen: ?anyerror = null,
    // Client advisories and owner settings have independent sequence spaces.
    settings_notice_seen: [2]?u64 = .{ null, null },
    /// A local foreground task was announced to the owner and its joined
    /// release is still owed. Exactly one release follows one begin.
    task_owned: bool = false,
    /// Foreground terminal detail that could not be published yet. Retried at
    /// the same idle safe point; only a proven append clears it.
    terminal_notice_pending: ?TerminalNotice = null,
    /// UI receipt clock and bounded statistics; never read worker-owned timing.
    clock_ms: u64 = 0,
    /// Frame-counted phase for the one fast animation slot: the running tool
    /// band (40ms) or the streaming model label (TPS-driven interval). A late
    /// frame advances once, never by the elapsed number of steps.
    fast_step: u64 = 0,
    fast_next_ms: u64 = 0,
    display: shared.State = .{},
    active_tool: ?struct { id: u64, tool_number: u64, caption: presentation.Caption, started_ms: u64, display_key: ?p.ToolDisplayKey = null } = null,
    applying_history: bool = false,
    /// This view published the restored-conversation transcript banner. Its
    /// paired restore outcome / owner advisory stays suppressed even if
    /// the banner is evicted; ownership resets with the rest of the view.
    history_notice_shown: bool = false,
    /// Mutable display-only tool rows; never released as immutable transcript.
    tool_views: tool_views_module.Views = .{},
    // These owned records have no immutable output yet. The small ID window
    // survives array moves and resizes; sealing hands it to the normal ACK path.
    stage_ids: [tool_window]u64 = undefined,
    stage_ordinary: usize = 0,
    // First evicted batch: hidden as a group until the stage seals, then
    // emitted once in canonical order with its actual final child states.
    stage_batch_history: ?u64 = null,
    // PgUp/PgDn scroll the oversized live tool area without splitting a record.
    batch_offset: usize = 0, // rows back from the newest end
    batch_page: ?struct { max: usize, step: usize } = null,
    stage_failures: std.ArrayList(u64) = .empty,
    stage_failure_head: usize = 0,
    frame_spilled_stage: bool = false,
    /// Shared canonical FIFO remains the fallback for restored/legacy events.
    tool_calls: shared.tools.Queue = .{},
    /// 上一次终态用于失败详情和cleanup安全检查，不显示统计栏。
    last_terminal: ?r.Terminal = null,
    /// 后台任务描述与结果；只在 submit 中赋值。
    job: task.Job,
    /// 后台 worker 的 future；非 null 表示任务已启动，complete 时 await。
    future: ?Io.Future(void) = null,
    /// 当前任务的提示词副本，由 Ui 持有到任务结束。
    prompt: ?[]const u8 = null,
    startup: ?StartupLine = null,
    /// 待写出帧所在的 arena，帧全部写完后释放。
    frame_arena: ?std.heap.ArenaAllocator = null,
    frame_records: []FrameRecord = &.{},
    /// Independent bounded copies, never borrowed Record.lines. Only complete
    /// writes publish the candidate as a reusable acknowledged tail snapshot.
    frame_tail_snapshot: ?tail_frame.Snapshot = null,
    tail_snapshot: ?tail_frame.Snapshot = null,
    frame_native_tail: bool = false,
    tail_native: bool = false,
    menu_history: ?tail_frame.MenuHistory = null,
    frame_menu_history: ?tail_frame.MenuHistory = null,
    frame_sparse: bool = false,
    /// Display requests, not messages. Only a complete frame consumes them.
    idle_breaks: u16 = 0,
    frame_idle_breaks: u16 = 0,
    frame_idle_prefix_end: usize = 0,
    /// A notice published after an idle Enter must not be hidden by that
    /// Enter's later (possibly already staged) compact-composer ACK.
    idle_notice_barrier: bool = false,
    compact_composer: bool = false,
    compact_hint_hash: u64 = 0,
    /// Last fully ACKed footer hint. Idle release may compact only while the
    /// currently visible hint is still that ACKed one.
    tail_hint_hash: u64 = 0,
    frame_hint_hash: u64 = 0,
    // Before idle Enter releases native rows, ACK a frame without transient
    // confirmation; the flash must never become prompt history.
    tail_effort_hint: bool = false,
    frame_effort_hint: bool = false,
    /// A normal Enter behind display-only breaks waits for their ACK, never
    /// until the next task completes. Move the editor (no allocation) so typing
    /// in the following read batch belongs to the next draft, not this submit.
    deferred_submit: ?struct { editor: input.Editor, pasted: bool, command_mode: bool, owner: SubmitOwner } = null,
    /// 待输出的完整帧；可能分多次 write，由 frame_offset 记录进度。
    frame: []const u8 = "",
    frame_offset: usize = 0,
    /// 该帧绘制时展示的审批 id；写完后才成为 displayed_permission。
    frame_permission: ?u64 = null,
    frame_height: usize = 0,
    frame_cursor_rows_up: usize = 0,
    frame_composer_rows: usize = 1,
    frame_task_rows: usize = 0,
    frame_activity_extra: usize = 0,
    frame_size: terminal_module.Size = .{ .columns = 0, .rows = 0 },
    /// Rows borrowed from ACKed transcript rows for an overlay in this frame.
    frame_borrow_rows: usize = 0,
    /// Temporary menu/editor footprint above the ordinary one-row projection.
    /// Staged and published only with the matching coordinate proof.
    frame_menu_extra: usize = 0,
    tail_menu_extra: usize = 0,
    frame_expand_editor: bool = false,
    frame_fresh: bool = false,
    /// Requeue a real update interrupted before ACK; never requeue a pure pulse.
    frame_changed: bool = false,
    frame_clear_end: usize = 0,
    frame_divider: ?DividerCut = null,
    /// A resize may interrupt even an escape sequence in the reclaim prefix.
    resize_rescue: []const u8 = "",
    tail_height: usize = 0,
    /// True only while the ACKed tail is proven to end at the physical bottom.
    /// Promoted by a fresh complete frame whose footprint fills the screen and
    /// dropped by any resize or abandoned tail. Delete-line/erase optimizations
    /// below the owned footprint require it; a floating tail uses row rewrites.
    tail_bottom: bool = false,
    /// Natural layout owns an ACKed footprint relative to the cursor, even
    /// before its end has reached the physical bottom.
    natural_flow: bool = false,
    tail_relative: bool = false,
    frame_relative: bool = false,
    tail_end_floor: usize = 0,
    frame_end_floor: usize = 0,
    /// Staged proof for `tail_bottom`; promoted only by finishFrame's ACK.
    frame_bottom: bool = false,
    /// Published only by a complete ACK, relative to the tail's bottom row.
    tail_cursor_rows_up: usize = 0,
    tail_composer_rows: usize = 1,
    /// Published with the rest of the tail geometry only after a fresh ACK.
    tail_task_rows: usize = 0,
    tail_activity_extra: usize = 0,
    tail_size: terminal_module.Size = .{ .columns = 0, .rows = 0 },
    abandon_tail: bool = false,
    /// 最近一次读取的终端尺寸。
    size: terminal_module.Size = .{ .columns = 0, .rows = 0 },
    /// Valid only until the first output byte or any geometry change.
    entry_origin: ?terminal_module.Entry = null,

    // Native startup rows above the first frame: never records, popup loans
    // or delivery ACKs. After the first byte, finish the same sequence even
    // if resize discards the following frame.
    const StartupLine = struct {
        const begin = "\r\n" ++ theme.reset ++ "\x1b[K" ++ theme.muted;
        const longest = "Mode: foreground";
        owner: @import("../app/cli.zig").WorkerOwner,
        ssh: ?struct { plain: []u8, buffer: []u8 } = null,
        bytes: [longest.len * (begin.len + 1) + theme.reset.len]u8 = undefined,
        len: usize = 0,
        sent: usize = 0,
        rows: usize = 0,
        // Byte progress survives reflow; evidence that this line borders the
        // live tail does not. A later anchor must never recreate that evidence.
        adjacent: bool = true,
        frame_leaves_line: bool = false,

        fn init(owner: @import("../app/cli.zig").WorkerOwner, columns: usize) StartupLine {
            var line: StartupLine = .{ .owner = owner };
            line.fit(columns);
            return line;
        }

        fn mode(line: *const StartupLine) []const u8 {
            return if (line.owner == .daemon) "Mode: daemon" else longest;
        }

        fn initSsh(a: std.mem.Allocator, owner: @import("../app/cli.zig").WorkerOwner, columns: usize, welcome: SshWelcome) !StartupLine {
            var line: StartupLine = .{ .owner = owner };
            var source: Io.Writer.Allocating = .init(a);
            defer source.deinit();
            try source.writer.print("Connected to Thin via SSH\nClient IP: {s}\nProject: ", .{welcome.peer orelse "unknown"});
            if (directories.textSafe(welcome.project) and std.mem.findScalar(u8, welcome.project, '\\') == null) {
                try source.writer.writeAll(welcome.project);
            } else for (welcome.project) |b| {
                if (b >= 0x20 and b < 0x7f and b != '\\') try source.writer.writeByte(b) else try source.writer.print("\\x{x:0>2}", .{b});
            }
            try source.writer.print("\n{s}", .{line.mode()});
            const plain = try source.toOwnedSlice();
            errdefer a.free(plain);
            // Worst case: one row per ASCII cell; a non-ASCII byte in a glyph
            // too wide for a row can take four escaped cells. Refit cannot fail.
            var worst = plain.len;
            for (plain) |b| if (b >= 0x80) {
                worst += 3;
            };
            line.ssh = .{ .plain = plain, .buffer = try a.alloc(u8, worst * (begin.len + 1) + theme.reset.len) };
            line.fit(columns);
            return line;
        }

        fn releaseWelcome(line: *StartupLine, a: std.mem.Allocator) void {
            if (line.ssh) |ssh| {
                a.free(ssh.buffer);
                a.free(ssh.plain);
                line.ssh = null;
            }
        }

        fn buffer(line: *StartupLine) []u8 {
            return if (line.ssh) |ssh| ssh.buffer else &line.bytes;
        }

        fn fit(line: *StartupLine, columns: usize) void {
            std.debug.assert(line.sent == 0);
            var out = Io.Writer.fixed(line.buffer());
            const width = @max(1, columns -| 1);
            var rows = std.mem.splitScalar(u8, if (line.ssh) |ssh| ssh.plain else line.mode(), '\n');
            line.rows = 0;
            while (rows.next()) |row| {
                line.beginRow(&out);
                var used: usize = 0;
                var i: usize = 0;
                while (i < row.len) {
                    const glyph = text.nextCluster(row, i, used);
                    if (glyph.width <= width) {
                        line.appendCells(&out, &used, width, row[i..glyph.end], glyph.width);
                    } else {
                        // Preserve even a glyph that cannot fit on a whole row.
                        const hex = "0123456789abcdef";
                        for (row[i..glyph.end]) |b| {
                            if (b < 0x80) line.appendCells(&out, &used, width, &.{b}, 1) else for ([4]u8{ '\\', 'x', hex[b >> 4], hex[b & 15] }) |digit|
                                line.appendCells(&out, &used, width, &.{digit}, 1);
                        }
                    }
                    i = glyph.end;
                }
            }
            out.writeAll(theme.reset) catch unreachable;
            line.len = out.end;
        }

        fn beginRow(line: *StartupLine, out: *Io.Writer) void {
            out.writeAll(begin) catch unreachable;
            line.rows += 1;
        }

        fn appendCells(line: *StartupLine, out: *Io.Writer, used: *usize, width: usize, bytes: []const u8, cells: usize) void {
            if (used.* + cells > width) {
                line.beginRow(out);
                used.* = 0;
            }
            out.writeAll(bytes) catch unreachable;
            used.* += cells;
        }

        fn flush(line: *StartupLine, sink: anytype) !bool {
            if (line.sent < line.len) line.sent += try sink.write(line.buffer()[line.sent..line.len]);
            return line.sent == line.len;
        }

        // Ctrl-D before any frame: only finish a native sequence already on
        // the wire. Its suffix is immutable across resize; it owns no frame ACK.
        fn drainStarted(line: *StartupLine, io: Io, sink: anytype) !void {
            if (line.sent == 0 or line.sent == line.len) return;
            const start = Io.Clock.awake.now(io);
            for (0..128) |_| {
                if (interrupt.signal() != 0 or start.untilNow(io, .awake).toMilliseconds() >= 200) return;
                if (try line.flush(sink)) return;
                try sink.wait(true, 2);
            }
        }
    };

    /// 释放 Ui 持有的全部资源。顺序很重要：先关 bridge 并取消任务，再等待 worker 结束，否则 worker 可能仍在访问 Ui 字段。
    fn deinit(self: *Ui) void {
        // Remote sessions: release this view/control only. Never send a task
        // cancel from teardown; the backend keeps running and saves state.
        if (self.connection.session_client) |client| client.detach();
        // 关闭 bridge 并发出取消，让后台任务尽快退出。
        self.bridge.close();
        self.cancel.cancel();
        // 必须等待 worker 结束，否则它可能仍在访问 Ui 的字段。
        if (self.future) |*future| future.await(self.io);
        self.endTaskOwnership();
        self.detachInbox();
        self.inbox.deinit();
        if (self.prompt) |prompt| self.allocator.free(prompt);
        self.clearPermission();
        self.clearActiveTool();
        self.clearToolCaptions();
        self.tool_calls.deinit(self.allocator);
        self.tool_views.deinit(self.allocator);
        if (self.startup) |*line| line.releaseWelcome(self.allocator);
        self.allocator.free(self.observed_tasks.rows);
        self.discardFrameRecords(self.frame_records);
        self.frame_records = &.{};
        if (self.frame_arena) |*arena| arena.deinit();
        if (self.frame_tail_snapshot) |*snapshot| snapshot.deinit();
        if (self.tail_snapshot) |*snapshot| snapshot.deinit();
        if (self.menu_history) |*history| history.deinit();
        if (self.frame_menu_history) |*history| history.deinit();
        for (self.records.items) |*record| record.deinit(self.allocator);
        self.records.deinit(self.allocator);
        self.stage_failures.deinit(self.allocator);
        self.record_index.deinit(self.allocator);
        self.delivery_fences.deinit(self.allocator);
        self.codex_callback.deinit();
        self.secret.deinit();
        self.closeModelPicker();
        self.closeJobs();
        self.closeResumePicker();
        self.clearResumePending();
        self.parser.secretMode(false);
        self.wipeEditor();
        self.editor.deinit();
        self.discardDeferredSubmit();
        self.input_history.deinit(self.allocator);
        self.dropSettingsDraft();
        if (self.notice_owned) |owned| self.allocator.free(owned);
        self.clearDeferredNotices();
        for (&self.async_pending) |*pending| if (pending.*) |*value| value.deinit(self.allocator);
        self.discardWithdrawn();
    }

    fn discardWithdrawn(self: *Ui) void {
        if (self.withdrawn_draft) |bytes| {
            std.crypto.secureZero(u8, bytes);
            self.allocator.free(bytes);
            self.withdrawn_draft = null;
        }
    }

    // ---- Remote session adapter -------------------------------------------------
    // Local foreground ownership stays exactly as before. When Connection carries
    // a session_client, tasks/Inbox/approvals belong to the backend: the UI
    // submits, acknowledges and renders, and never dereferences a Runtime.

    fn remote(self: *const Ui) ?session_client.Client {
        return self.connection.session_client;
    }

    /// Directory path lookup has its own context; other failures keep the
    /// decoded backend cause (including worker startup and transport failures).
    fn directoryError(err: anyerror) []const u8 {
        return switch (err) {
            error.FileNotFound => "Directory not found",
            error.NotDir => "Path is not a directory",
            error.AccessDenied, error.PermissionDenied => "Permission denied for project directory",
            error.InvalidPath => "Invalid directory path",
            error.Busy => directory_idle_hint,
            error.StaleControl => "Session changed; check /cd before switching",
            else => session_client.describe(err),
        };
    }

    fn manageFailure(self: *Ui, request: session_client.Manage, err: anyerror) void {
        if (request == .@"resume") {
            const reason: ?[]const u8 = switch (err) {
                error.CurrentSessionRunning => "Cannot switch sessions while the current task is running. Wait for it to finish, then retry /resume.",
                error.ControllerAttached => "The selected session is open in another terminal. Return to that terminal, or close it and retry /resume.",
                error.SessionInUse => "Another writer has the selected session locked. Retry /resume after it releases the session.",
                error.Busy => "Cannot switch sessions right now. Try /resume again later.",
                else => null,
            };
            if (reason) |message| {
                self.setNotice(.resume_blocked, message);
                self.publishCurrentNotice();
                return;
            }
        }
        switch (request) {
            .saved_sessions => self.operationFailure(.warning, "List saved sessions", err),
            .@"resume" => |target| switch (err) {
                error.ConfigurationUnavailable, error.ProjectNotWritable => self.setNotice(.warning, self.describeError(err)),
                error.UnsafeResumeFile, error.CheckpointUnreadable => self.resumeTargetFailure(target.id, "Open storage for selected session", err),
                error.ResumeNotFound, error.InvalidCheckpoint, error.InvalidResumeLength, error.InvalidResumeMagic, error.InvalidResumeVersion, error.InvalidResumeSelection => {
                    // Only the validated archive ID is a filename. Picker titles and
                    // project strings are not error text and may be private.
                    if (!@import("../app/session_id.zig").valid(target.id)) return self.operationFailure(.warning, "Load selected session archive", err);
                    const message = std.fmt.allocPrint(self.allocator, "Load .thin/sessions/{s}.session: {s}", .{ &target.id, @errorName(err) }) catch return self.setNotice(.warning, "Cannot load selected session archive");
                    self.adoptNotice(.warning, message);
                },
                else => self.resumeTargetFailure(target.id, "Resume selected session", err),
            },
            .change_directory => self.setNotice(.warning, directoryError(err)),
            else => self.setNotice(.warning, self.describeError(err)),
        }
    }

    fn resumeTargetFailure(self: *Ui, id: [32]u8, comptime operation: []const u8, err: anyerror) void {
        if (!@import("../app/session_id.zig").valid(id)) return self.operationFailure(.warning, operation, err);
        const message = std.fmt.allocPrint(self.allocator, operation ++ " {s}: {s}", .{ &id, @errorName(err) }) catch return self.setNotice(.warning, operation ++ " failed");
        self.adoptNotice(.warning, message);
    }

    fn operationFailure(self: *Ui, kind: NoticeKind, comptime operation: []const u8, err: anyerror) void {
        const cause = switch (err) {
            error.AuthStoreBusy, error.AuthVersionConflict, error.PermissionDenied, error.AccessDenied => self.describeError(err),
            else => @errorName(err),
        };
        const message = std.fmt.allocPrint(self.allocator, operation ++ ": {s}", .{cause}) catch return self.setNotice(kind, operation ++ " failed");
        self.adoptNotice(kind, message);
    }

    fn settingsSaveFailure(self: *Ui, err: anyerror) void {
        if (err == error.ConfigurationUnavailable) return self.setNotice(.warning, self.describeError(err));
        self.operationFailure(.warning, "Save settings (~/.thin/config.json)", err);
    }

    fn credentialFailure(self: *Ui, err: anyerror) void {
        const kind = self.asyncFailureKind(.configure);
        if (err == error.ConfigurationUnavailable) return self.setNotice(kind, self.describeError(err));
        self.operationFailure(kind, "Save credential (~/.thin/config.json)", err);
    }

    fn actionFailure(self: *Ui, action: remote_action.Action, purpose: AsyncPurpose, err: anyerror) void {
        switch (action) {
            .manage => |request| self.manageFailure(request, err),
            .configure => self.credentialFailure(err),
            .preference, .image, .suggestion_model, .proxy, .proxy_address => self.settingsSaveFailure(err),
            else => self.setNotice(self.asyncFailureKind(purpose), if (purpose == .codex_login) @errorName(err) else self.describeError(err)),
        }
    }

    fn describeError(_: *Ui, err: anyerror) []const u8 {
        return session_client.describe(err);
    }

    fn hasAsync(self: *const Ui, purpose: AsyncPurpose) bool {
        for (self.async_pending) |pending| if (pending) |value| {
            if (value.purpose == purpose) return true;
        };
        return false;
    }

    fn presentationWaiting(self: *const Ui) bool {
        // A request is not an accepted Runtime task, but it is not a settled
        // idle composer either. Keep task/history state receipt-gated.
        for (self.async_pending) |pending| if (pending != null) return true;
        return false;
    }

    fn urgentAsync(purpose: AsyncPurpose) bool {
        return switch (purpose) {
            .approve, .cancel, .cancel_clear, .open_stop, .release_stop => true,
            else => false,
        };
    }

    fn normalAsyncPending(self: *const Ui) bool {
        for (self.async_pending) |pending| if (pending) |value| {
            if (!urgentAsync(value.purpose)) return true;
        };
        return false;
    }

    fn blocksSubmit(self: *const Ui) bool {
        // Thinking/metadata probes do not switch the primary model or session.
        // Preserve a fast Enter behind them instead of dropping submit intent.
        for (self.async_pending) |pending| if (pending) |value| {
            if (!urgentAsync(value.purpose) and value.purpose != .effort and value.purpose != .refresh) return true;
        };
        return false;
    }

    fn asyncFailureKind(self: *const Ui, purpose: AsyncPurpose) NoticeKind {
        return switch (purpose) {
            .submit, .release_stop => .failure,
            .codex_login => if (self.codex_open or self.codex_opening) .callback_hint else .hint,
            .configure => if (configured(self.connection.current())) .warning else .failure,
            else => .warning,
        };
    }

    fn beginAsync(self: *Ui, action: remote_action.Action, purpose: AsyncPurpose) ?*AsyncPending {
        const channel = self.connection.async_actions orelse return null;
        if ((!urgentAsync(purpose) and (if (purpose == .submit) self.blocksSubmit() else self.normalAsyncPending())) or
            (purpose != .open_stop and purpose != .release_stop and self.hasAsync(purpose)))
        {
            self.setNotice(.operation_pending, "Operation pending; input kept");
            return null;
        }
        var target: ?*?AsyncPending = null;
        for (&self.async_pending) |*slot| if (slot.* == null) {
            target = slot;
            break;
        };
        const slot = target orelse {
            self.setNotice(.warning, "Control queue full; input kept");
            return null;
        };
        const original = self.allocator.dupe(u8, self.editor.bytes.items) catch {
            self.setNotice(self.asyncFailureKind(purpose), "Out of memory; action not sent");
            self.publishCurrentNotice();
            return null;
        };
        const epoch = if (purpose == .approve) (if (self.permission) |permission| permission.epoch else self.remote_epoch) else self.remote_epoch;
        const ticket = channel.start(epoch, action) catch |err| {
            self.allocator.free(original);
            self.actionFailure(action, purpose, err);
            self.publishCurrentNotice();
            return null;
        };
        slot.* = .{ .ticket = ticket, .purpose = purpose, .original_editor = original, .editor_revision = self.editor_revision, .epoch = epoch, .permission_id = if (self.permission) |permission| permission.id else null, .previous_effort = self.connection.current().reasoning_effort, .settings_generation = self.settings_menu.generation, .stop_instance = self.stop_instance };
        if (purpose == .cancel or purpose == .cancel_clear) self.captureCancel(ticket);
        if (purpose == .open_stop or purpose == .release_stop) self.async_stop_intent = ticket;
        // Effort changes do not transfer input ownership; retain the rest of
        // this feed without clearing a barrier set by an earlier action.
        if (purpose != .effort) self.parser.stop_feed = true;
        if (purpose != .approve and purpose != .effort and purpose != .refresh and !(action == .manage and action.manage == .background_jobs)) {
            self.setNotice(.waiting, pending_session_notice);
            slot.*.?.waiting_event = self.notice.event;
        }
        self.requestDraw();
        return &slot.*.?;
    }

    fn clearSubmittedEditor(self: *Ui, pending: *const AsyncPending) void {
        if (self.editor_revision == pending.editor_revision and std.mem.eql(u8, self.editor.bytes.items, pending.original_editor)) self.wipeEditor();
    }

    fn adoptEditorOwned(self: *Ui, bytes: []u8) void {
        if (!self.parser.secret) self.parser.abandonPaste();
        self.editor.deinit();
        self.editor = .{ .allocator = self.allocator, .bytes = .{ .items = bytes, .capacity = bytes.len, .pointer_stability = .{} }, .cursor = bytes.len };
        self.editor_pasted = false;
        self.command_mode = false;
        self.history_draft_command_mode = false;
        self.input_history.index = null;
        self.vertical_column = null;
    }

    fn adoptWithdrawn(self: *Ui, bytes: []u8) void {
        self.adoptEditorOwned(bytes);
        self.publishNotice("Pending message withdrawn as plain draft");
    }

    fn activateStop(self: *Ui) void {
        self.revokeResumeChoice();
        self.stop_instance +%= 1;
        self.stop_open = true;
        self.stop_danger = false;
        self.stop_identity = self.stopIdentity();
        self.invalidateStop();
        self.parser.stop_feed = true;
    }

    fn pumpAsync(self: *Ui) void {
        const channel = self.connection.async_actions orelse return;
        for (0..self.async_pending.len) |_| {
            var completion = channel.poll() orelse break;
            defer completion.deinit();
            var found: ?AsyncPending = null;
            for (&self.async_pending) |*slot| if (slot.*) |pending| {
                if (pending.ticket == completion.request.ticket) {
                    found = pending;
                    slot.* = null;
                    break;
                }
            };
            var pending = found orelse continue;
            defer pending.deinit(self.allocator);
            if (pending.purpose == .cancel or pending.purpose == .cancel_clear) {
                const current = if (self.remote()) |client| pending.epoch == self.remote_epoch and pending.epoch == client.snapshot().control_epoch else false;
                if (!current or completion.obsolete or completion.failure != null) self.tool_views.rejectCancel(self.allocator, pending.ticket);
                if (!current) continue;
            }
            if (pending.purpose == .manage and completion.request.action.manage == .background_jobs) {
                const panel = if (self.jobs) |*panel| panel else continue;
                if (panel.ticket != pending.ticket) continue; // Esc or a different owner.
                if (completion.obsolete or !self.jobsContextCurrent()) {
                    self.closeJobs();
                } else if (completion.failure) |err| {
                    self.jobsFailed(err);
                } else if (completion.value == .managed) {
                    self.acceptJobs(&completion.value.managed);
                } else self.jobsFailed(error.ListUnavailable);
                self.requestDraw();
                continue; // A list reply never switches sessions or applies other manage fields.
            }
            // Cancellation revokes both list data and errors from this request.
            if (pending.purpose == .manage and completion.request.action.manage == .saved_sessions and self.resume_pending == null) continue;
            // A disconnected/replaced panel cannot be resurrected by a late receipt.
            if (pending.purpose == .codex_login and (pending.epoch != self.remote_epoch or
                (!self.codex_open and !self.codex_opening))) continue;
            if (pending.git_review_generation) |generation| {
                const picker = self.resume_picker orelse continue;
                if (picker.git == null or picker.generation != generation) continue;
                // A first submission can create a worker in this launcher's project.
                const created = completion.failure == null and picker.epoch == 0 and picker.session_id == null;
                if (completion.obsolete or (completion.failure != null and completion.failure.? == error.StaleControl) or !self.gitContextCurrent(&picker, created)) {
                    self.closeResumePicker();
                    self.setNotice(.warning, "Session context changed; reopen /review git");
                    self.requestDraw();
                    continue;
                }
                // Publication can fail after the backend already accepted the task.
                // Do not offer a retry of that submission as if it had been refused.
                if (completion.failure == null or completion.failure.? == error.PublicationUnavailable) self.closeResumePicker();
            }
            if (completion.obsolete) {
                if (pending.purpose == .manage and completion.request.action.manage == .saved_sessions) self.clearResumePending();
                if (pending.purpose == .change_directory) {
                    self.setNotice(.warning, directoryError(error.StaleControl));
                    self.requestDraw();
                }
                // A superseded login attempt must never strand an opening panel
                // nor keep a deferred cancellation armed for a dead generation.
                if (pending.purpose == .codex_login) {
                    const start = completion.request.action.codex_login.action == .start;
                    self.closeCodexLogin();
                    if (start and pending.ownsWaiting(self.notice)) self.setNotice(.quiet, "Ready");
                    self.requestDraw();
                }
                continue;
            }
            if (pending.purpose == .approve) {
                const permission = self.permission orelse continue;
                if (permission.epoch != pending.epoch or permission.id != pending.permission_id) continue;
            }
            if (completion.failure) |err| {
                if (pending.purpose == .manage and completion.request.action.manage == .saved_sessions) self.clearResumePending();
                if (pending.purpose == .codex_login) {
                    const start = completion.request.action.codex_login.action == .start;
                    self.codex_opening = false;
                    if (completion.request.action.codex_login.action != .submit) self.codex_cancel_waiting = false;
                    self.codex_view_hash = 0;
                    if (start) {
                        // A rejected start never opened a panel; no generation
                        // was bound to this request either.
                        self.closeCodexLogin();
                        self.setNotice(.callback_hint, @errorName(err));
                    } else if (completion.request.action.codex_login.action == .submit) {
                        self.codex_submitted = false;
                        self.revokeCodexInput();
                        self.setNotice(.callback_hint, "Callback not accepted; paste again");
                    } else self.setNotice(.callback_hint, @errorName(err));
                    self.requestDraw();
                    continue;
                }
                self.actionFailure(completion.request.action, pending.purpose, err);
                self.publishCurrentNotice();
                if (pending.purpose == .configure and self.secret_mode) self.endSecret();
                self.requestDraw();
                continue;
            }
            self.completeAsync(&pending, &completion);
            self.requestDraw();
        }
    }

    /// Publish a one-shot UI outcome independently of canonical conversation.
    /// On capacity/allocation failure retain an actionable hint instead of losing it.
    fn publishNotice(self: *Ui, message: []const u8) void {
        if (self.notice.delivery == .fresh and self.appendSafePoint()) self.publishCurrentNotice();
        self.appendNotice(.plain, message) catch {
            if (self.notice.delivery != .retry) self.setNotice(.warning, "Display notice unavailable; inspect operation state");
            self.requestDraw();
            return;
        };
        if (self.notice.delivery != .retry) self.setNotice(.quiet, "Ready");
    }

    fn enqueueSucceeded(self: *Ui) void {
        if (self.notice.delivery != .retry) self.setNotice(.quiet, "Ready");
    }

    fn completeAsync(self: *Ui, pending: *AsyncPending, completion: *remote_action.Completion) void {
        const action = completion.request.action;
        switch (pending.purpose) {
            .submit => {
                const record = if (pending.record) |*value| value else return;
                if (self.remote()) |client| self.remote_epoch = client.snapshot().control_epoch;
                self.acceptRemote(action.submit.kind, record, &pending.history_entry);
                if (pending.accepted_review) |review| review.deliver(self);
                if (pending.git_review_generation == null) self.clearSubmittedEditor(pending);
            },
            .enqueue => {
                self.clearSubmittedEditor(pending);
                self.enqueueSucceeded();
            },
            .withdraw => {
                if (completion.value != .withdrawn) return;
                const bytes = completion.value.withdrawn orelse {
                    self.setNotice(.warning, "Message already consumed; nothing withdrawn");
                    return;
                };
                completion.value = .none;
                if (self.editor.bytes.items.len == 0) self.adoptWithdrawn(bytes) else {
                    self.withdrawn_draft = bytes;
                    self.setNotice(.hint, "Message withdrawn; clear draft and press Esc to restore it");
                }
            },
            .change_directory => {
                if (completion.value == .managed) self.acceptDirectory(&completion.value.managed, pending);
            },
            .manage, .switch_session => {
                if (completion.value == .managed) self.acceptManage(&completion.value.managed, true);
                if (action.manage == .saved_sessions) self.clearResumePending();
            },
            .approve => {
                self.settlePermissionDelivery(action.approve.id, pending.epoch);
                if (self.permission) |permission| if (permission.epoch == pending.epoch and permission.id == action.approve.id) self.clearPermission();
            },
            .cancel, .cancel_clear => {
                if (self.tool_views.cancel_ticket == pending.ticket) {
                    self.tool_views.cancel_ticket = null;
                    if (pending.canceled_preview) |entry| self.interruptedPendingRow(entry);
                }
                if (self.permission) |permission| if (permission.epoch == pending.epoch and pending.permission_id == permission.id) self.clearPermission();
                if (pending.purpose == .cancel_clear and self.stop_open and self.stop_instance == pending.stop_instance) {
                    self.stop_open = false;
                    self.stop_identity = null;
                    self.stop_instance +%= 1;
                    self.invalidateStop();
                }
                if (self.last_terminal) |result| {
                    if (pending.ownsWaiting(self.notice)) self.setNotice(.quiet, terminalNotice(result));
                } else if (pending.purpose == .cancel_clear) {
                    self.publishNotice("Stop requested; queue cleared; draft kept");
                } else if (pending.ownsWaiting(self.notice)) self.setNotice(.hint, canceling_notice);
            },
            .open_stop => if (self.async_stop_intent == pending.ticket) {
                self.activateStop();
                self.setNotice(.confirm_stop, "Confirm stop");
            },
            .release_stop => if (self.async_stop_intent == pending.ticket and self.last_terminal == null) {
                self.setNotice(.quiet, "Stop dismissed");
            },
            .configure => {
                if (self.secret_mode) self.endSecret();
                self.secret_quarantine = false;
                self.display.context = self.connection.current().initial_context;
                self.publishNotice(if (action.configure.provider != null) "Key saved locally; use /model to select or activate it" else "Saved locally; send a message to connect");
            },
            .codex_login => {
                const request = action.codex_login;
                self.codex_opening = false;
                if (request.action == .start) {
                    // Only the owner's accepted RPC opens the panel. A start
                    // from an unattached launcher may have created its worker.
                    if (self.codex_from_launcher) {
                        if (self.remote()) |client| self.remote_epoch = client.snapshot().control_epoch;
                        self.codex_baseline = 0;
                        self.codex_from_launcher = false;
                    }
                    self.codex_open = true;
                    self.codex_generation = null;
                    self.codex_view_hash = 0;
                    self.setNotice(.quiet, "Ready");
                    self.parser.stop_feed = true;
                    self.observeCodexLogin();
                } else if (self.codex_generation == request.generation) {
                    if (request.action == .cancel) self.closeCodexLogin();
                    // Submit acceptance is not OAuth success. Wait for the owner.
                    self.setNotice(.quiet, "Ready");
                }
            },
            .model => {
                self.finishModelSelection(pending.inherited);
                self.clearSubmittedEditor(pending);
            },
            .effort => {
                const next = if (completion.value == .effort) completion.value.effort else self.connection.current().reasoning_effort;
                if (next == pending.previous_effort) {
                    self.setNotice(.warning, "This model has no other supported thinking level");
                    return;
                }
                self.display.setEffort(next);
                self.effort_flash = .{ .level = next, .until_ms = self.clock_ms +| 5000 };
                if (!self.normalAsyncPending() and self.notice.kind == .operation_pending) self.setNotice(.quiet, "Ready");
            },
            .preference, .image, .suggestion_model, .proxy, .proxy_address => {
                self.display.context = self.connection.current().initial_context;
                self.frame_settings_generation = null;
                const same_menu = self.settings_open and self.settings_menu.generation == pending.settings_generation;
                if (same_menu) switch (pending.purpose) {
                    .preference => if (self.settings_value_picker != null) self.backFromSettingsValue(),
                    .image => if (self.settings_model_picker == .image) self.backToSettings(),
                    .suggestion_model => if (self.settings_model_picker == .suggestion) self.backToSettings(),
                    .proxy_address => if (self.proxy_address_open) self.backToProxySubmenu(0),
                    else => {},
                };
                self.publishNotice(switch (pending.purpose) {
                    .proxy => "Saved proxy models; main route applies in a new session",
                    .proxy_address => proxyAddressNotice(action.proxy_address.len == 0),
                    else => "Settings saved",
                });
            },
            .refresh => {}, // A receipt is not progress: the owner event drives the hint.
        }
    }

    /// Cosmetic staging only; task snapshots never classify committed events.
    fn commandKind(self: *const Ui) bool {
        if (self.applying_history) return false;
        if (self.remote() != null) return self.remote_kind == .command;
        return self.job.kind == .command;
    }

    fn taskKind(self: *const Ui) session_client.TaskKind {
        return if (self.remote() != null) self.remote_kind else switch (self.job.kind) {
            inline else => |kind| @field(session_client.TaskKind, @tagName(kind)),
        };
    }

    /// Queue state for rendering and the open/enter stop confirmation. Remote
    /// counts come from the owner snapshot; local counts from the UI-owned Inbox.
    fn queueSnapshot(self: *Ui) inbox_module.Snapshot {
        const client = self.remote() orelse return self.inbox.snapshot();
        const snapshot = client.snapshot();
        var mirror = inbox_module.Snapshot{
            .revision = snapshot.queue_revision,
            .steering = snapshot.steering,
            .follow_up = snapshot.follow_up,
            .newest_id = snapshot.newest_id,
            .newest_bytes = snapshot.newest_bytes,
            .confirming = self.stop_open,
            .active = snapshot.busy,
            .epoch = snapshot.control_epoch,
        };
        const shown = @min(snapshot.previews.len, @min(mirror.previews.len, session_client.max_previews));
        for (snapshot.previews[0..shown], 0..) |preview, index| {
            var entry = &mirror.previews[index];
            entry.id = preview.id;
            entry.kind = preview.kind;
            var n = @min(entry.bytes.len, preview.text.len);
            while (n < preview.text.len and n > 0 and preview.text[n] & 0xc0 == 0x80) n -= 1;
            @memcpy(entry.bytes[0..n], preview.text[0..n]);
            entry.len = n;
            mirror.preview_count += 1;
        }
        return mirror;
    }

    /// Startup attach: adopt the owner epoch and any already-running task.
    fn adoptRemoteSession(self: *Ui, client: session_client.Client) void {
        const snapshot = client.snapshot();
        self.remote_epoch = snapshot.control_epoch;
        self.remote_observed_busy = snapshot.busy;
        self.remote_kind = snapshot.task_kind;
        self.baselineSuggestionNotice();
        self.seedRemoteInputHistory(snapshot);
        if (snapshot.busy) {
            self.busy = true;
            self.mode = snapshot.mode orelse .calling_model;
            self.setNotice(.quiet, "Attached; task is running");
        } else if (snapshot.attached) {
            self.setNotice(.quiet, "Ready");
        }
    }

    /// Apply an owned remote event directly while its payload is alive. Only
    /// the terminal uses the Bridge completion path.
    fn pumpRemote(self: *Ui) !void {
        // A launcher login start, like a first submit, may create its worker.
        // Adopt that first epoch from the accepted receipt, not an earlier poll.
        // A switch receipt owns adoption and the current draft; two different
        // workers can publish the same epoch. Don't poll the candidate early.
        if (self.hasAsync(.submit) or self.hasAsync(.switch_session) or self.hasAsync(.change_directory) or (self.codex_opening and self.codex_from_launcher)) return;
        const client = self.remote() orelse return;
        var snapshot = client.snapshot();
        if (snapshot.control_epoch != self.remote_epoch) {
            try self.resetSessionView(snapshot);
            self.showSavedCommands();
            snapshot = client.snapshot();
        }
        self.retryDeliveryAck();
        if (self.terminal_delivery != null) return;
        if (self.bridgeEmpty()) {
            const delivered = pollRemote(client, self.allocator) catch |err| blk: {
                self.setNotice(.warning, self.describeError(err));
                self.requestDraw();
                break :blk null;
            };
            if (delivered) |value| {
                var item = value;
                defer item.deinit();
                self.inject_epoch = item.epoch;
                self.adoptReplayHistory(&item);
                if (self.replay_refused and (item.history_replay or item.history_display_reset)) return;
                if (item.event == .finished and !item.event.finished.archived_summary) {
                    const host = self.bridge.host();
                    host.emit_fn(host.context, item.event, self.cancel) catch |err| {
                        self.setNotice(.warning, "Display queue rejected a session event; reattach to resync");
                        self.requestDraw();
                        return err;
                    };
                    self.replayed_terminal = item.history_replay or item.terminal_predates_watch;
                    if (item.delivery_sequence != 0) self.terminal_delivery = .{ .epoch = item.delivery_epoch, .sequence = item.delivery_sequence };
                } else {
                    // A receipt from an unrelated local event must never name
                    // this live event's record.
                    self.delivery_receipt = null;
                    if (item.history_replay) {
                        try self.applyHistoryItem(&item);
                    } else try self.applyNumberedEvent(item.event, item.display_truncated, item.canonical_complete, item.tool_ordinal);
                    // 0 means "single raw event"; a coalesced item keeps the full
                    // first..last interval so no interior raw sequence is lost.
                    const first = if (item.delivery_first_sequence == 0)
                        item.delivery_sequence
                    else
                        item.delivery_first_sequence;
                    self.admitDeliverySpan(item.delivery_epoch, first, item.delivery_sequence);
                }
            }
        }
        // A snapshot can already say idle while its earlier live events are
        // still queued. Do not count those pending events as idle samples.
        if (client.snapshot().busy or (!client.buffered() and self.bridgeEmpty()))
            self.adoptRemoteActivity(client.snapshot());
    }

    /// Single-sequence admission; the terminal path and fixture tests use it.
    fn admitDelivery(self: *Ui, epoch: u64, sequence: u64) void {
        self.admitDeliverySpan(epoch, sequence, sequence);
    }

    /// Admit one applied live payload covering raw sequences `first..last`.
    ///
    /// C may coalesce several contiguous raw events into one item, so the last
    /// sequence alone is NOT the coverage: acknowledging only it would strand
    /// `first..last-1` in the server ring. The payload was applied as a whole,
    /// so displaying it proves the whole interval; the fence keeps the real
    /// span and the ACK range covers every original raw event.
    fn admitDeliverySpan(self: *Ui, epoch: u64, first: u64, last: u64) void {
        const receipt = self.delivery_receipt;
        self.delivery_receipt = null;
        if (last == 0) return;
        const span_first = if (first == 0 or first > last) last else first;
        if (epoch == 0 or (self.delivery_epoch != 0 and epoch != self.delivery_epoch)) {
            self.delivery_fault = true;
            self.setNotice(.warning, "Delivery epoch changed; reattach to resync");
            self.requestDraw();
            return;
        }
        if (last <= self.delivery_acked) return;
        // A retransmission is never applied twice; a retained interval (single or
        // coalesced) already covers every sequence it represents.
        for (self.delivery_fences.items) |fence| {
            const start = if (fence.first == 0) fence.sequence else fence.first;
            if (last >= start and span_first <= fence.sequence) return;
        }
        self.delivery_epoch = epoch;
        self.delivery_admitted = @max(self.delivery_admitted, last);
        var fence = DeliveryFence{ .epoch = epoch, .sequence = last, .first = span_first };
        if (receipt) |value| {
            fence.permission_id = value.permission_id;
            fence.permission_epoch = value.permission_epoch;
            fence.reasoning = value.reasoning;
            if (value.id != 0) {
                if (self.record_index.get(value.id)) |index| {
                    const record = &self.records.items[index];
                    if (record.stream_generation == value.generation) {
                        fence.record_id = record.id;
                        fence.generation = record.stream_generation;
                        fence.reasoning = fence.reasoning or record.kind == .reasoning;
                        // Only a payload that appended source can own a source
                        // target. An empty increment keeps the record's explicit
                        // UX ownership but no new source to display.
                        if (value.source) {
                            if (record.stream) |stream| fence.target = stream.acceptedSourceEnd();
                        }
                    }
                }
            }
        }
        self.pushDeliveryFence(fence);
    }

    /// Fences are never coalesced while proof is outstanding: every admitted
    /// sequence owns its own target, so an unmovable later target (a held CR, an
    /// undisplayed tail) cannot swallow the proof of earlier already-shown
    /// events. Only entries whose exact interval was already handed over are
    /// merged, and only to keep the retained set bounded.
    fn pushDeliveryFence(self: *Ui, fence: DeliveryFence) void {
        self.pruneDeliveryFences();
        if (self.unenqueuedFenceCount() >= delivery_fence_capacity or
            self.delivery_fences.items.len >= delivery_fence_capacity * 2 + 2)
        {
            // The poll gate above should have stopped admission already. Keep the
            // failure truthful: never drop a fence and never ACK what it covered.
            self.delivery_fault = true;
            self.setNotice(.warning, "Display delivery backlog exceeded; reattach to resync");
            self.requestDraw();
            return;
        }
        self.delivery_fences.append(self.allocator, fence) catch {
            self.delivery_fault = true;
            self.setNotice(.warning, "Display delivery fence allocation failed; reattach to resync");
            self.requestDraw();
        };
    }

    /// Fences whose exact interval has NOT been handed to the ACK channel yet.
    /// This is the real UI delivery capacity: an already-enqueued later proof
    /// must free capacity while its retained sequence keeps the watermark honest.
    fn unenqueuedFenceCount(self: *const Ui) usize {
        var count: usize = 0;
        for (self.delivery_fences.items) |fence| {
            if (!fence.enqueued) count += 1;
        }
        return count;
    }

    /// Drop fences the contiguous ACK watermark already passed. A proven-but-
    /// later entry stays: only `delivery_acked` (proven AND handed over) may
    /// release a sequence, never a high `admitted` value.
    fn pruneDeliveryFences(self: *Ui) void {
        var drop: usize = 0;
        while (drop < self.delivery_fences.items.len and
            self.delivery_fences.items[drop].sequence <= self.delivery_acked)
        {
            drop += 1;
        }
        if (drop == 0) return;
        const keep = self.delivery_fences.items.len - drop;
        std.mem.copyForwards(DeliveryFence, self.delivery_fences.items[0..keep], self.delivery_fences.items[drop..]);
        self.delivery_fences.shrinkRetainingCapacity(keep);
    }

    /// Merge adjacent retained entries whose proof was already enqueued. No hole
    /// can be crossed (a hole is an unproven entry between them), so this bounds
    /// the retained set without inventing coverage.
    fn coalesceEnqueuedFences(self: *Ui) void {
        if (self.delivery_fences.items.len < 2) return;
        var write: usize = 1;
        for (self.delivery_fences.items[1..]) |fence| {
            const previous = &self.delivery_fences.items[write - 1];
            if (previous.enqueued and previous.proven and fence.enqueued and fence.proven) {
                previous.sequence = @max(previous.sequence, fence.sequence);
                continue;
            }
            self.delivery_fences.items[write] = fence;
            write += 1;
        }
        self.delivery_fences.shrinkRetainingCapacity(write);
    }

    /// Authoritative REMOVAL (withdrawn canonical text, reasoning retired by UX,
    /// or another explicit removal): the sequence keeps its ordering but the record is
    /// gone, so only a fresh frame of the applied state can settle it.
    fn retargetDeliveryFences(self: *Ui, record_id: u64) void {
        if (record_id == 0) return;
        for (self.delivery_fences.items) |*fence| {
            if (fence.proven or fence.enqueued or fence.record_id != record_id) continue;
            fence.record_id = 0;
            fence.generation = 0;
            fence.target = 0;
            fence.reasoning = false; // Explicitly retired; never wait for a later thinking window.
        }
    }

    /// Explicit CANONICAL REPLACEMENT: the same sequences now require the
    /// replacement's own source (or its rows, when it has no incremental body)
    /// to be displayed. Nothing here infers a replacement from an unexplained
    /// generation mismatch.
    fn retargetDeliveryFencesTo(self: *Ui, record_id: u64, generation: u64, target: usize) void {
        if (record_id == 0) return;
        for (self.delivery_fences.items) |*fence| {
            if (fence.proven or fence.enqueued or fence.record_id != record_id) continue;
            fence.generation = generation;
            fence.target = target;
        }
    }

    /// Source fence prefixes and all-row proof are renderer-owned numbers: a
    /// `max(row.end)` reconstruction could overclaim a table prefix or an
    /// atomic suffix, so there is deliberately no local fallback.
    fn bodyShownEnd(stream: *const body_stream.Body, shown: usize) usize {
        return stream.visibleSourceEndForRows(shown);
    }

    /// Proof is published, then handed over: the contiguous prefix uses the
    /// cumulative watermark, and every independently proven run past a hole uses
    /// an exact range. A failure keeps the exact proof for retry.
    fn retryDeliveryAck(self: *Ui) void {
        if (self.delivery_fault or self.delivery_epoch == 0) return;
        self.advanceContiguousDelivery();
        self.pruneDeliveryFences();
        self.enqueueDeliveryProof();
        self.advanceContiguousDelivery();
        self.pruneDeliveryFences();
    }

    /// Contiguous watermarks only: `delivery_proven` stops at the first unproven
    /// hole, `delivery_acked` additionally stops at the first proven-but-not-yet-
    /// handed-over entry. Neither is ever a max(sequence).
    fn advanceContiguousDelivery(self: *Ui) void {
        var proven = self.delivery_proven;
        var acked = self.delivery_acked;
        var ack_open = true;
        for (self.delivery_fences.items) |fence| {
            if (!fence.proven) break;
            proven = @max(proven, fence.sequence);
            if (!ack_open) continue;
            if (fence.enqueued) acked = @max(acked, fence.sequence) else ack_open = false;
        }
        self.delivery_proven = proven;
        self.delivery_acked = acked;
    }

    fn enqueueDeliveryProof(self: *Ui) void {
        const client = self.remote() orelse return;
        if (client.snapshot().control_epoch != self.remote_epoch) return;
        // Only a genuinely complete prefix may use the cumulative watermark.
        if (self.delivery_proven > self.delivery_acked) {
            if (self.delivery_ack_unsupported) return;
            client.acknowledge(self.delivery_epoch, self.delivery_proven) catch |err| {
                // Unsupported is permanent for this adapter: say so once instead
                // of implying the live stream was retired backend-side.
                if (err == error.Unsupported and !self.delivery_ack_unsupported) {
                    self.delivery_ack_unsupported = true;
                    self.setNotice(.warning, "Live delivery ACK unsupported; display retained");
                    self.requestDraw();
                }
                return;
            };
            self.delivery_acked = self.delivery_proven;
            self.pruneDeliveryFences();
            return;
        }
        if (self.delivery_range_unsupported) return;
        // Exact ranges of consecutive proven sequences. A hole (unproven entry)
        // ends the run, so a range can never bridge undisplayed content.
        var enqueued_any = false;
        var index: usize = 0;
        while (index < self.delivery_fences.items.len) : (index += 1) {
            const start = self.delivery_fences.items[index];
            if (!start.proven or start.enqueued) continue;
            var end = index;
            while (end + 1 < self.delivery_fences.items.len) {
                const next = self.delivery_fences.items[end + 1];
                if (!next.proven or next.enqueued) break;
                const next_first = if (next.first == 0) next.sequence else next.first;
                if (next_first != self.delivery_fences.items[end].sequence + 1) break;
                end += 1;
            }
            const first = if (start.first == 0) start.sequence else start.first;
            const last = self.delivery_fences.items[end].sequence;
            client.acknowledgeRange(self.delivery_epoch, first, last) catch |err| {
                // Keep the exact interval un-enqueued so the same range is retried.
                if (err == error.Unsupported and !self.delivery_range_unsupported) {
                    self.delivery_range_unsupported = true;
                    self.setNotice(.warning, "Live delivery range ACK unsupported; display retained");
                    self.requestDraw();
                }
                break;
            };
            // Marking is not structural, so the scan can continue in this pass.
            for (self.delivery_fences.items[index .. end + 1]) |*fence| fence.enqueued = true;
            index = end;
            enqueued_any = true;
        }
        if (enqueued_any) self.coalesceEnqueuedFences();
    }

    /// The UX retires a thinking window when prose starts, a tool runs, or the
    /// user hides it. That is an intentional replacement, not a lost stream.
    fn toolsPending(self: *const Ui) bool {
        return self.tool_views.entries.items.len != 0 or self.active_tool != null;
    }

    fn reasoningReplaced(self: *const Ui) bool {
        return !self.show_reasoning or self.draft != null or self.toolsPending();
    }

    /// One fence against already-published display proof. Nothing here looks at
    /// `Body.finished`: an active stream's displayed prefix is provable on its
    /// own, and a cropped/hidden row simply leaves the fence unmet.
    fn deliveryFenceProven(self: *const Ui, fence: DeliveryFence, frame_valid: bool) bool {
        if (fence.epoch != self.delivery_epoch) return false;
        // Coverage can only come from a frame staged AFTER this sequence was
        // admitted. An event applied after the frame was built is never covered
        // by that earlier admission snapshot, whatever its target looks like.
        if (fence.sequence > self.frame_delivery_sequence) return false;
        if (fence.permission_id) |id| {
            const permission = self.permission orelse return false;
            return frame_valid and permission.epoch == fence.permission_epoch and permission.id == id and self.frame_permission == id;
        }
        if (fence.reasoning) {
            // An intentionally replaced thinking window (prose began, a tool ran,
            // the user hid it) is settled by that explicit UX rule; otherwise only
            // a frame that actually draws its newest rows proves it.
            if (self.reasoningReplaced()) return frame_valid and self.frame_delivery_shown;
            if (fence.record_id == 0) return false;
            const index = self.record_index.get(fence.record_id) orelse return false;
            if (self.records.items[index].stream_generation != fence.generation) return false;
            return frame_valid and self.frame_delivery_reasoning;
        }
        if (fence.record_id == 0) {
            if (!frame_valid or !self.frame_delivery_shown) return false;
            return true;
        }
        const index = self.record_index.get(fence.record_id) orelse return false;
        const record = &self.records.items[index];
        if (record.stream_generation != fence.generation) return false;
        if (fence.target != 0) return record.delivery_visible >= fence.target;
        return record.delivery_complete;
    }

    /// Mark every independently shown fence this frame's admission snapshot
    /// covers, continuing PAST unmet earlier holes, then publish exactly what can
    /// be claimed. A hole never blocks a later metadata/source proof, and later
    /// proofs never widen the contiguous watermarks over that hole.
    /// There is deliberately NO inference from a vanished/re-generated record:
    /// only an explicit canonical replacement/removal retargets a fence.
    fn promoteDeliveryFences(self: *Ui, frame_valid: bool) void {
        if (self.delivery_fault or self.delivery_epoch == 0) return;
        self.pruneDeliveryFences();
        for (self.delivery_fences.items) |*fence| {
            if (fence.proven) continue;
            if (self.deliveryFenceProven(fence.*, frame_valid)) fence.proven = true;
        }
        self.retryDeliveryAck();
    }

    fn tableWaitBlocksAdmission(self: *const Ui, record: *const Record, start: usize) bool {
        if (self.unenqueuedFenceCount() < delivery_fence_capacity) return false;
        for (self.delivery_fences.items) |fence| {
            if (!fence.proven and fence.record_id == record.id and fence.generation == record.stream_generation and fence.target > start) return true;
        }
        return false;
    }

    fn displayBackpressured(self: *const Ui) bool {
        // Live delivery fences are the first bound: at capacity no further event
        // may be polled, so an unprovable prefix is never dropped or fabricated.
        // Only proof that has NOT been handed over counts against capacity.
        if (self.unenqueuedFenceCount() >= delivery_fence_capacity) return true;
        // Only assistant records own a Body. Released history and the staged
        // tool/reasoning suffix cannot contribute pending stream bytes.
        for (self.records.items[self.live_start..self.stageStart()]) |record| {
            if (!record.output) if (record.stream) |stream| {
                if (stream.pendingBytes() >= 64 * 1024 or stream.windowBytes() >= 128 * 1024) return true;
            };
        }
        return false;
    }

    /// Drain at most the existing per-tick event budget. The first poll may
    /// fetch one page; subsequent polls only consume buffered items.
    fn pumpDisplay(self: *Ui) !void {
        self.retryDeliveryAck();
        if (self.terminal_notice_pending != null) return;
        for (0..64) |index| {
            // A remote terminal must settle before this batch polls the item that
            // follows it: finished(task 1) plus state/text(task 2) can share one
            // read, and the next task must not be closed as task 1's residue.
            if (self.remote() != null) {
                try self.finishReadyTask();
                if (self.terminal_notice_pending != null) break;
                if (self.terminal_delivery) |delivery| {
                    if (self.bridge.terminal != null) break;
                    self.terminal_delivery = null;
                    // A terminal event has no record of its own: its result rows
                    // are proven by the next complete frame, not by leftovers.
                    self.delivery_receipt = null;
                    self.admitDelivery(delivery.epoch, delivery.sequence);
                    self.requestDraw();
                }
            }
            if (self.displayBackpressured()) {
                // Uncover the stream; only its ordinary fresh-frame proof can
                // release this pressure. Do not poll past the admission bound.
                if (self.jobs != null) self.displaceJobs();
                break;
            }
            if (index == 0 or (if (self.remote()) |client| client.buffered() else false))
                try self.pumpRemote();
            if (self.bridge.pop()) |value| {
                var item = value;
                defer item.deinit();
                try self.event(item);
            } else if (self.remote()) |client| {
                // Direct remote events still consume budget.
                if (!client.buffered()) break;
            } else break;
        }
    }

    /// Take the next delta that belongs to the current control epoch. Deltas a
    /// replaced controller queued before takeover are discarded, never rendered
    /// or allowed to authorize anything in the new session view.
    fn pollRemote(client: session_client.Client, a: std.mem.Allocator) !?session_client.Item {
        for (0..8) |_| {
            const polled = try client.poll(a);
            var item = polled orelse return null;
            if (item.epoch != 0 and item.epoch != client.snapshot().control_epoch) {
                item.deinit();
                // Never turn stale-item draining into repeated blocking page
                // requests in one UI tick.
                if (!client.buffered()) return null;
                continue;
            }
            return item;
        }
        return null;
    }

    /// Seed once from the owner's checkpoint user prompts. This is independent
    /// of the display-history window, which may start after these prompts.
    fn seedRemoteInputHistory(self: *Ui, snapshot: *const session_client.Snapshot) void {
        if (self.input_history_seeded or snapshot.input_history.len == 0) return;
        var next: @TypeOf(self.input_history) = .{};
        defer next.deinit(self.allocator);
        for (snapshot.input_history) |prompt| {
            if (!historyPrompt(prompt)) continue;
            const owned = next.prepare(self.allocator, prompt) catch return;
            next.commit(self.allocator, owned);
        }
        if (self.input_history.index != null and self.history_draft != null) self.restoreHistoryDraft();
        std.mem.swap(@TypeOf(next), &self.input_history, &next);
        self.input_history_seeded = true;
    }

    /// Local foreground startup uses the same checkpoint contract without a
    /// remote snapshot. The borrowed messages are consumed before any task.
    fn seedLocalInputHistory(self: *Ui) void {
        const history = self.connection.initial_history_fn orelse return;
        var prompt_buf: std.ArrayList(u8) = .empty;
        defer prompt_buf.deinit(self.allocator);
        for (history(self.connection.context)) |message| {
            if (message.role != .user or message.origin == .review_instruction) continue;
            prompt_buf.clearRetainingCapacity();
            for (message.blocks) |block| {
                const prompt = switch (block) {
                    .text => |value| value,
                    else => continue,
                };
                if (prompt_buf.items.len != 0) prompt_buf.append(self.allocator, '\n') catch break;
                prompt_buf.appendSlice(self.allocator, prompt) catch break;
            }
            if (prompt_buf.items.len == 0) continue;
            if (!historyPrompt(prompt_buf.items)) continue;
            const owned = self.input_history.prepare(self.allocator, prompt_buf.items) catch continue;
            self.input_history.commit(self.allocator, owned);
        }
        self.input_history_seeded = self.input_history.entries.items.len != 0;
    }

    /// History carries the same host-projected events as live delivery.
    fn applyHistoryItem(self: *Ui, item: *const session_client.Item) !void {
        self.applying_history = true;
        defer self.applying_history = false;
        try self.applyNumberedEvent(item.event, item.display_truncated, item.canonical_complete, item.tool_ordinal);
    }

    /// Poll returns only items whose epoch still matches the current controller,
    /// so a real history snapshot may reset and seed the session input history.
    /// Display replay never becomes execution: only complete, unreduced
    /// canonical user_committed text is copied. A reset leaves an ordinary
    /// editor untouched; only an unsent draft parked by Up browsing is moved
    /// back so the reset cannot lose it. Live/queued events carry neither
    /// marker, so they cannot duplicate a history entry.
    fn adoptReplayHistory(self: *Ui, item: *const session_client.Item) void {
        if (item.history_display_reset) {
            self.replay_refused = self.delivery_admitted != self.delivery_acked;
            for (self.records.items) |record| {
                if (record.kind == .reasoning) continue;
                if (record.stream) |stream| {
                    if (stream.windowBytes() != 0 or stream.decoder.carry_len != 0 or stream.decoder.held_cr or record.pending_stream_rows != 0)
                        self.replay_refused = true;
                }
            }
            if (self.replay_refused) {
                self.setNotice(.warning, "History reset refused; unacknowledged display retained");
                self.requestDraw();
                return;
            }
            // Replace the current view with one canonical baseline, including a
            // submit whose receipt overtook the baseline. Do not clear native
            // scrollback, the composer, pending commands, or owner barriers.
            self.freezeToolStage();
            self.discardResizedFrame();
            self.clearPermission();
            self.clearActiveTool();
            self.clearToolCaptions();
            self.tool_calls.deinit(self.allocator);
            self.tool_calls = .{};
            self.tool_views.clear(self.allocator);
            // The startup banner and local notices are not canonical history;
            // a first baseline must not erase them before the first frame.
            var kept: usize = 0;
            for (self.records.items) |*record| {
                if (record.kind.localTranscript() and record.notice_duration_ms == null) {
                    self.records.items[kept] = record.*;
                    kept += 1;
                } else record.deinit(self.allocator);
            }
            self.records.items.len = kept;
            self.resetRecordScan();
            self.record_index.clearRetainingCapacity();
            for (self.records.items, 0..) |record, index| self.record_index.putAssumeCapacityNoClobber(record.id, index);
            self.draft = null;
            self.reasoning = null;
            self.requestDraw();
        }
        if (item.history_reset) {
            if (self.input_history.index != null and self.history_draft != null) {
                self.restoreHistoryDraft();
            } else self.dropHistoryDraft();
            if (!self.input_history_seeded) self.input_history.deinit(self.allocator);
        }
        if (self.input_history_seeded or !item.history_replay or item.display_truncated or !item.canonical_complete) return;
        const committed = switch (item.event) {
            .user_committed => |value| value.text,
            else => return,
        };
        if (!historyPrompt(committed)) return;
        const owned = self.input_history.prepare(self.allocator, committed) catch return;
        self.input_history.commit(self.allocator, owned);
    }

    fn bridgeEmpty(self: *const Ui) bool {
        std.debug.assert(std.c.pthread_mutex_lock(&self.bridge.mutex) == .SUCCESS);
        defer std.debug.assert(std.c.pthread_mutex_unlock(&self.bridge.mutex) == .SUCCESS);
        return self.bridge.outstanding == 0 and self.bridge.active == 0;
    }

    /// Track owner-reported activity. A task that becomes idle without a
    /// delivered terminal is settled explicitly after a second observation, so
    /// a lost result never leaves the composer stuck in a busy state.
    fn remoteSynchronizing(self: *const Ui) bool {
        const client = self.remote() orelse return false;
        return self.remoteSnapshotSynchronizing(client.snapshot());
    }

    fn remoteSnapshotSynchronizing(self: *const Ui, snapshot: *const session_client.Snapshot) bool {
        return snapshot.attached and (!snapshot.available or snapshot.control_epoch != self.remote_epoch);
    }

    fn adoptRemoteActivity(self: *Ui, snapshot: *const session_client.Snapshot) void {
        const syncing = self.remoteSnapshotSynchronizing(snapshot);
        if (syncing != self.remote_observed_sync) {
            self.remote_observed_sync = syncing;
            if (!syncing and self.notice.kind == .syncing) self.setNotice(.quiet, "Ready");
            self.requestDraw();
        }
        if (snapshot.busy) {
            self.remote_idle_ticks = 0;
            // The owner can stay busy across two tasks, and a handled terminal no
            // longer clears the local view when the owner still reports busy, so
            // this busy sample may be the same task rather than a next one.
            // Re-adopt only when the local view really is idle and nothing is
            // waiting for ordered evidence, or a continuous next task could never
            // become visible.
            if (!self.remote_terminal_wait and !self.busy) {
                self.clearDisconnect();
                self.busy = true;
                self.mode = snapshot.mode orelse .calling_model;
                self.remote_kind = snapshot.task_kind;
                self.setNotice(.quiet, "Attached; task is running");
                self.requestDraw();
            }
        } else if (self.busy and (self.remote_observed_busy or self.remote_idle_ticks != 0)) {
            // Consecutive idle samples must keep accumulating after the first one
            // clears `remote_observed_busy`; entering this branch at all already
            // requires a busy sample, either now or when the count started.
            self.remote_idle_ticks +|= 1;
            if (self.remote_idle_ticks >= 2 and self.bridge.terminal == null and self.bridgeEmpty()) {
                if (self.remote_terminal_wait) self.releaseRemoteTerminalWait() else self.settleRemoteIdle();
            }
        }
        self.remote_observed_busy = snapshot.busy;
    }

    /// Owner-ordered idle consumed a terminal that was already handled: the task
    /// view may end, but the delivered result and its notice stay visible. This
    /// is not the missing-terminal path.
    fn releaseRemoteTerminalWait(self: *Ui) void {
        self.remote_terminal_wait = false;
        self.busy = false;
        self.mode = null;
        self.remote_idle_ticks = 0;
        self.requestDraw();
    }

    fn settleRemoteIdle(self: *Ui) void {
        self.freezeToolStage();
        self.remote_terminal_wait = false;
        self.busy = false;
        self.mode = null;
        self.remote_idle_ticks = 0;
        if (self.draft) |index| {
            self.records.items[index].interrupted = true;
            if (self.records.items[index].stream) |stream| stream.finish() catch |err| {
                self.setNotice(.warning, self.describeError(err));
            };
        }
        self.discardReasoning();
        self.draft = null;
        self.clearActiveTool();
        self.clearToolCaptions();
        self.tool_views.clear(self.allocator);
        self.clearPermission();
        self.last_terminal = null;
        self.setNotice(.hint, "Remote task ended without a terminal result; reattach to verify");
        self.requestDraw();
    }

    /// A new control epoch (attach/takeover/session switch) revokes every piece
    /// of display authority that belonged to the old session.
    fn resetSessionView(self: *Ui, snapshot: *const session_client.Snapshot) !void {
        // A committed view change revokes input intent even when the two workers
        // reuse an epoch or the display reset itself cannot finish.
        self.discardDeferredSubmit();
        if (self.codex_open or self.codex_opening) self.closeCodexLogin();
        self.closeJobs();
        self.closeResumePicker();
        self.clearResumePending();
        self.task_top = 0;
        self.staged_band = .{};
        // Revoke old frame and approval authority even if the bridge is busy.
        // Do not adopt the new epoch or destroy the old display until both
        // operations succeed.
        self.clearPermission();
        self.discardResizedFrame();
        self.frame_permission = null;
        self.frame_fresh = false;
        self.displayed_stop = null;
        self.frame_stop = null;
        self.displayed_model_epoch = null;
        self.displayed_model_generation = null;
        self.frame_model_epoch = null;
        self.frame_model_generation = null;
        self.displayed_command_generation = null;
        self.frame_command_generation = null;
        self.displayed_provider_generation = null;
        self.frame_provider_generation = null;
        self.displayed_settings_generation = null;
        self.frame_settings_generation = null;
        self.displayed_picker_fingerprint = null;
        self.frame_picker_fingerprint = null;
        self.displayed_proxy_fingerprint = null;
        self.frame_proxy_fingerprint = null;
        self.delivery_proven = 0;
        self.delivery_receipt = null;
        self.frame_delivery_epoch = 0;
        self.frame_delivery_sequence = 0;
        self.bridge.reset() catch |err| {
            self.setNotice(.warning, "UI reset failed; reattach to resync");
            self.requestDraw();
            return err;
        };
        const host = self.bridge.host();
        if (host.rebase_permission_fn) |rebase| rebase(host.context) catch |err| {
            self.setNotice(.warning, "UI reset failed; reattach to resync");
            self.requestDraw();
            return err;
        };
        // The owner's snapshot is the only source of epoch identity.
        self.remote_epoch = snapshot.control_epoch;
        self.discardWithdrawn();
        self.observed_refresh = self.connection.current().metadata_refresh;
        self.baselineSuggestionNotice();
        self.delivery_epoch = 0;
        self.delivery_admitted = 0;
        self.delivery_proven = 0;
        self.delivery_acked = 0;
        self.delivery_fault = false;
        self.delivery_ack_unsupported = false;
        self.delivery_range_unsupported = false;
        self.delivery_fences.clearRetainingCapacity();
        self.delivery_receipt = null;
        self.frame_delivery_epoch = 0;
        self.frame_delivery_sequence = 0;
        self.frame_delivery_shown = false;
        self.frame_delivery_reasoning = false;
        self.terminal_delivery = null;
        self.replayed_terminal = false;
        self.replay_refused = false;
        self.clearPermission();
        self.stop_open = false;
        self.stop_danger = false;
        self.stop_identity = null;
        self.stop_generation +%= 1;
        self.displayed_stop = null;
        self.frame_stop = null;
        self.detachInbox();
        self.queue_owner = null;
        self.inbox.deinit();
        self.inbox = .{};
        self.clearActiveTool();
        self.clearToolCaptions();
        self.tool_calls.deinit(self.allocator);
        self.tool_calls = .{};
        self.tool_views.clear(self.allocator);
        self.freezeToolStage();
        self.discardResizedFrame();
        for (self.records.items) |*record| record.deinit(self.allocator);
        self.records.clearRetainingCapacity();
        self.resetRecordScan();
        self.record_index.clearRetainingCapacity();
        self.draft = null;
        self.reasoning = null;
        self.last_terminal = null;
        self.mode = null;
        self.compaction_active = false;
        self.compaction_status_id = null;
        self.display = .{};
        self.effort_flash = null;
        self.fast_step = 0;
        self.fast_next_ms = 0;
        self.history_notice_shown = false;
        self.settings_error_seen = null;
        self.log_error_seen = null;
        self.checkpoint_error_seen = null;
        self.title_error_seen = null;
        self.settings_notice_seen = .{ null, null };
        self.terminal_notice_pending = null;
        self.clearDeferredNotices();
        self.notice = .{ .event = self.notice.event }; // Don't reuse a prior owner's waiting receipt.
        self.poisoned = false;
        self.closeSettingsMenu();
        self.closeProviderPicker();
        self.closeModelPicker();
        self.closeCommandMenu();
        self.secret_mode = false;
        self.secret_quarantine = false;
        self.secret.wipe();
        self.secret_provider = null;
        if (!self.codex_quarantine) {
            self.parser.abandonPaste();
            self.parser.secretMode(false);
        }
        self.input_history.deinit(self.allocator);
        self.input_history_seeded = false;
        self.wipeEditor();
        self.seedRemoteInputHistory(snapshot);
        self.discardResizedFrame();
        self.displayed_permission = null;
        self.displayed_permission_choice = null;
        self.frame_permission = null;
        self.frame_permission_choice = null;
        self.displayed_model_epoch = null;
        self.displayed_model_generation = null;
        self.displayed_command_generation = null;
        self.displayed_provider_generation = null;
        self.displayed_settings_generation = null;
        self.displayed_picker_fingerprint = null;
        self.frame_picker_fingerprint = null;
        self.displayed_proxy_fingerprint = null;
        self.frame_proxy_fingerprint = null;
        self.model_epoch +%= 1;
        self.command_menu.changed();
        self.task_epoch +%= 1;
        self.remote_kind = snapshot.task_kind;
        self.remote_observed_busy = snapshot.busy;
        self.remote_idle_ticks = 0;
        self.remote_terminal_wait = false;
        self.busy = snapshot.busy;
        if (snapshot.busy) self.mode = snapshot.mode orelse self.mode;
        self.setNotice(.quiet, if (snapshot.busy) "Attached; task is running" else "Ready");
        self.display_changed = true;
        self.resize_waiting = false;
        self.frame_fresh = false;
        self.dirty = true;
    }

    fn replaceNoticeStorage(self: *Ui, value: []u8) void {
        if (self.notice_owned) |old| {
            self.retireNotice(); // Its caption might borrow old until this point.
            self.allocator.free(old);
        }
        self.notice_owned = value;
    }

    fn adoptNotice(self: *Ui, kind: NoticeKind, value: []u8) void {
        self.replaceNoticeStorage(value);
        self.setNotice(kind, value);
    }

    /// Session-management commands are parsed before busy/steering handling: they
    /// never enter model history, Steering, FollowUp or an inference request.
    fn runManageText(self: *Ui, command: []const u8) bool {
        const trimmed = std.mem.trim(u8, command, " \t");
        if (trimmed.len == 0 or trimmed[0] != '/') return false;
        const name_end = std.mem.findAny(u8, trimmed, " \t\r\n") orelse trimmed.len;
        const name = trimmed[0..name_end];
        if (std.mem.eql(u8, name, "/cd")) {
            self.changeDirectoryText(null);
            return true;
        }
        const is_resume = std.mem.eql(u8, name, "/resume");
        const is_new = std.mem.eql(u8, name, "/new");
        if (!is_resume and !is_new) return false;
        const single_line = std.mem.findAny(u8, trimmed, "\x00\r\n") == null;
        const has_args = name_end != trimmed.len;
        const backend = self.remote() orelse {
            self.wipeEditor();
            self.setNotice(.warning, "Session commands need a session connection");
            return true;
        };
        if (!single_line or has_args) {
            self.wipeEditor();
            self.setNotice(.warning, if (!single_line) "Session commands are single-line" else if (is_resume) "Usage: /resume" else "Usage: /new");
        } else {
            self.recordSlash(if (is_resume) .resume_list else .new_session);
            const admitted = if (is_resume) self.requestResumeList(backend) else self.applyManage(backend, .new_session);
            if (admitted and self.editor.bytes.items.len != 0) self.wipeEditor();
        }
        return true;
    }

    fn changeDirectoryText(self: *Ui, selected: ?[]const u8) void {
        if (self.parser.pasted or self.parser.batch_paste or (self.editor_pasted and !self.parser.standalone_enter)) {
            self.setNotice(.pasted_draft, "Finish pasting, then press Enter separately");
            return; // Do not discard a possible paste marker later in this feed.
        }
        // Tab edits the draft, never switches projects via a CR in its read
        // or a second read arriving before the new composer reached the TTY.
        if (self.directory_browse_revision == self.editor_revision) return;
        self.parser.stop_feed = true;
        // Validate raw bytes, not submit's trimmed command or the folded display.
        const raw = self.editor.bytes.items;
        if (self.editor.paste_lossy or !directoryTextSafe(raw) or (self.editor_pasted and !std.mem.startsWith(u8, raw, "/cd"))) {
            self.setNotice(.warning, directoryError(error.InvalidPath));
            return;
        }
        if (!self.settingsIdle() or !self.composerMounted() or self.resume_pending != null or self.resume_picker != null or
            self.deferred_submit != null or self.terminal_notice_pending != null or self.mode != null or self.active_tool != null or
            self.presentationWaiting() or self.connection.current().busy)
        {
            self.setNotice(.hint, directory_idle_hint);
            return;
        }
        const command = std.mem.trimStart(u8, raw, " ");
        const path = selected orelse directoryArgument(command);
        if (path.len == 0) {
            self.wipeEditor();
            const dir = self.connection.current().project_dir orelse {
                self.setNotice(.warning, "Current project unavailable");
                return;
            };
            self.recordSlash(.cd);
            self.showDirectory(dir);
            return;
        }
        const client = self.remote() orelse {
            self.setNotice(.warning, "Session commands need a session connection");
            return;
        };
        const snapshot = client.snapshot();
        if (snapshot.busy or snapshot.steering != 0 or snapshot.follow_up != 0 or client.buffered() or !self.bridgeEmpty()) {
            self.setNotice(.hint, directory_idle_hint);
            return;
        }
        // Borrow until a synchronous reply or the channel's owned clone. Do
        // not wipe the backing editor first or send the path as conversation.
        self.recordSlash(.cd);
        _ = self.applyManage(client, .{ .change_directory = path });
    }

    fn showDirectory(self: *Ui, path: []const u8) void {
        if (directoryTextSafe(path) and std.mem.indexOfScalar(u8, path, '\\') == null) return self.publishNotice(path);
        // An existing directory (or symlink target) may contain arbitrary
        // filesystem bytes. Preserve them without manufacturing terminal rows.
        var escaped: std.Io.Writer.Allocating = .init(self.allocator);
        defer escaped.deinit();
        for (path) |byte| {
            if (byte >= 0x20 and byte < 0x7f and byte != '\\') {
                escaped.writer.writeByte(byte) catch break;
            } else escaped.writer.print("\\x{x:0>2}", .{byte}) catch break;
        } else return self.publishNotice(escaped.written());
        self.setNotice(.warning, "Out of memory");
    }

    fn acceptDirectory(self: *Ui, outcome: *const session_client.Outcome, pending: ?*const AsyncPending) void {
        if (outcome.switched) {
            self.resetSessionView(self.remote().?.snapshot()) catch return;
        } else if (pending) |request| self.clearSubmittedEditor(request) else self.wipeEditor();
        if (outcome.notice) |path| self.showDirectory(path);
        self.requestDraw();
    }

    fn closeJobs(self: *Ui) void {
        if (self.jobs) |*panel| panel.deinit(self.allocator);
        self.jobs = null;
    }

    fn displaceJobs(self: *Ui) void {
        if (self.jobs == null and !self.jobs_displaced) return;
        self.closeJobs();
        self.jobs_displaced = true;
        self.frame_replaces_jobs = false; // An older staged frame cannot release input.
        self.requestDraw();
    }

    fn jobsFailed(self: *Ui, err: anyerror) void {
        self.closeJobs();
        self.setNotice(.warning, self.describeError(err));
    }

    fn jobsContextCurrent(self: *const Ui) bool {
        const panel = if (self.jobs) |*value| value else return false;
        return self.remote() == null or (panel.epoch == self.remote_epoch and self.resumeContextCurrent(panel.epoch, panel.session_id, panel.launcher));
    }

    fn acceptJobs(self: *Ui, outcome: *const session_client.Outcome) void {
        if (!self.jobsContextCurrent()) return self.closeJobs();
        const jobs = outcome.background_jobs orelse return self.jobsFailed(error.BackgroundJobsUnavailable);
        self.jobs.?.load(self.allocator, jobs, self.clock_ms) catch |err| self.jobsFailed(err);
    }

    fn openDetail(self: *Ui, kind: DetailKind) void {
        self.parser.stop_feed = true;
        self.jobs = .{ .kind = kind };
        if (self.remote()) |client| {
            const snapshot = client.snapshot();
            self.jobs.?.epoch = self.remote_epoch;
            self.jobs.?.session_id = snapshot.session_id;
            if (snapshot.launcher_dir) |dir| self.jobs.?.launcher = self.allocator.dupe(u8, dir) catch |err| return self.jobsFailed(err);
            if (!self.jobsContextCurrent()) return self.jobsFailed(error.StaleControl);
        }
        if (kind == .usage) {
            const state = self.connection.current();
            self.jobs.?.document = @import("usage.zig").details(self.allocator, state.usage_totals, state.quota, self.wallSeconds(), self.display.context, .{
                .embedded_ssh = self.terminal.remote,
                .events = if (self.terminal.remote) @import("../platform/terminal_remote.zig").widthEvents() else null,
                .reported = self.terminal.physicalSize(),
                .layout = self.size,
            }) catch |err| return self.jobsFailed(err);
        } else if (self.remote()) |client| {
            const action: session_client.Manage = .background_jobs;
            if (self.connection.async_actions != null) {
                const pending = self.beginAsync(.{ .manage = action }, .manage) orelse return self.closeJobs();
                self.jobs.?.ticket = pending.ticket;
            } else {
                var outcome = client.manage(self.allocator, action) catch |err| return self.jobsFailed(err);
                defer outcome.deinit(self.allocator);
                self.acceptJobs(&outcome);
            }
        } else {
            const list = self.connection.background_jobs_fn orelse return self.jobsFailed(error.BackgroundJobsUnavailable);
            const jobs = list(self.connection.context, self.allocator) catch |err| return self.jobsFailed(err);
            defer self.allocator.free(jobs);
            self.jobs.?.load(self.allocator, jobs, self.clock_ms) catch |err| return self.jobsFailed(err);
        }
        if (self.jobs != null) {
            self.wipeEditor();
            self.closeCommandMenu();
        }
    }

    fn jobsKey(self: *Ui, event_: input.Event) void {
        if (self.parser.pasted or self.parser.batch_paste) return;
        if (!self.jobsContextCurrent() or event_ == .escape or event_ == .quit) {
            self.closeJobs();
            self.parser.stop_feed = true;
            return;
        }
        const panel = &self.jobs.?;
        const lines = if (panel.wrapped) |wrapped| wrapped.lines.len else return;
        switch (event_) {
            .up, .page_up => panel.top -|= if (event_ == .up) 1 else panel.page,
            .down, .page_down => panel.top = @min(lines -| panel.page, panel.top +| if (event_ == .down) @as(usize, 1) else panel.page),
            else => {},
        }
    }

    fn clearResumePending(self: *Ui) void {
        if (self.resume_pending) |pending| {
            if (pending.launcher) |launcher| self.allocator.free(launcher);
        }
        self.resume_pending = null;
    }

    fn closeResumePicker(self: *Ui) void {
        if (self.resume_picker) |*picker| picker.deinit(self.allocator);
        self.resume_picker = null;
        self.revokeResumeChoice();
    }

    fn revokeResumeChoice(self: *Ui) void {
        self.deferred_resume = null;
        self.displayed_resume_generation = null;
        self.frame_resume_generation = null;
        self.frame_resume_spinning = false;
    }

    fn resumeOwnsInput(self: *Ui) bool {
        return self.composerMounted() and !self.jobs_displaced and !self.codex_open and !self.codex_opening and !self.codex_quarantine and
            self.resume_pending == null and !self.parser.secret and !self.parser.pasted and !self.parser.batch_paste and
            !self.parser.edits_only and self.parser.drain == null and self.parser.escape_len == 0 and self.parser.utf8_len == 0 and
            !self.exitAuthorized() and !self.remoteSynchronizing() and !self.normalAsyncPending() and !self.hasAsync(.open_stop) and !self.hasAsync(.release_stop);
    }

    // Called outside finishFrame, after its arena and delivery accounting are released.
    fn flushDeferredResume(self: *Ui) void {
        const pending = self.deferred_resume orelse return;
        if (self.frame.len != 0) return;
        self.deferred_resume = null;
        const picker = self.resume_picker orelse return;
        if (!self.resumeOwnsInput() or !self.frame_resume_spinning or self.displayed_resume_generation != pending.generation or
            picker.git != null or picker.generation != pending.generation or picker.selected != pending.index or
            pending.index >= picker.sessions.len or !std.mem.eql(u8, &picker.sessions[pending.index].id, &pending.id)) return;
        self.resumeKey(.enter); // Recheck session, launcher and control epoch on the ordinary confirmation path.
    }

    fn resumeContextCurrent(self: *const Ui, epoch: u64, session_id: ?[32]u8, launcher: ?[]const u8) bool {
        const client = self.remote() orelse return false;
        const current = client.snapshot();
        if (current.control_epoch != epoch or !std.meta.eql(current.session_id, session_id)) return false;
        if (current.launcher_dir) |dir| return if (launcher) |old| std.mem.eql(u8, dir, old) else false;
        return launcher == null;
    }

    fn gitProject(self: *const Ui, state: Connection.State, buf: []u8) ?[]const u8 {
        if (state.project_dir) |project| return project;
        if (self.remote() != null) return null;
        return buf[0 .. Io.Dir.cwd().realPath(self.io, buf) catch return null];
    }

    fn gitContextCurrent(self: *const Ui, picker: *const resume_picker_module.Picker, allow_creation: bool) bool {
        const current = self.connection.current();
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const path = self.gitProject(current, &buf) orelse return false;
        if (!std.mem.eql(u8, path, picker.git.?.project)) return false;
        if (allow_creation and current.control_epoch != 0 and current.session_id != null) return true;
        return current.control_epoch == picker.epoch and std.meta.eql(current.session_id, picker.session_id);
    }

    fn openGitReview(self: *Ui) void {
        self.parser.stop_feed = true;
        const state = self.connection.current();
        var cwd_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const project = self.gitProject(state, &cwd_buf) orelse {
            self.setNotice(.warning, "Current project unavailable");
            return;
        };
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        var moved = false;
        defer if (!moved) arena.deinit();
        const a = arena.allocator();
        const path = a.dupe(u8, project) catch {
            self.setNotice(.warning, "Out of memory");
            return;
        };
        const commits = @import("git_review.zig").load(a, self.io, path) catch |err| {
            self.setNotice(.warning, switch (err) {
                error.OutOfMemory => "Out of memory",
                error.NotGitRepository => "Current project is not a Git repository",
                error.EmptyGitHistory => "No Git commits to review",
                else => "Git history unavailable; check the repository and its history",
            });
            return;
        };
        if (commits.len == 0) {
            self.setNotice(.warning, "No Git commits to review");
            return;
        }
        self.closeResumePicker();
        self.resume_serial +%= 1;
        self.resume_picker = .{ .git = .{ .arena = arena, .project = path, .commits = commits }, .generation = self.resume_serial, .session_id = state.session_id, .epoch = state.control_epoch, .launcher = null };
        moved = true;
        self.recordSlash(.review_git);
        self.wipeEditor();
        self.closeCommandMenu();
        self.setNotice(.quiet, "Ready");
    }

    fn openResumeRequest(self: *Ui, client: session_client.Client) void {
        _ = self.requestResumeList(client);
    }

    fn requestResumeList(self: *Ui, client: session_client.Client) bool {
        self.clearResumePending();
        const snapshot = client.snapshot();
        const launcher = if (snapshot.launcher_dir) |dir| self.allocator.dupe(u8, dir) catch {
            self.setNotice(.warning, "Out of memory; session list not requested");
            return false;
        } else null;
        self.resume_pending = .{ .epoch = snapshot.control_epoch, .session_id = snapshot.session_id, .launcher = launcher };
        return self.applyManage(client, .saved_sessions);
    }

    fn resumeKey(self: *Ui, event_: input.Event) void {
        const picker = &self.resume_picker.?;
        const is_git = picker.git != null;
        // While admission is in flight only its receipt can settle the picker:
        // the first worker's identity can become visible before that receipt.
        if (is_git and self.hasAsync(.submit)) return;
        const valid = if (is_git)
            self.gitContextCurrent(picker, false)
        else
            self.resumeContextCurrent(picker.epoch, picker.session_id, picker.launcher);
        if (!valid) {
            self.parser.stop_feed = true;
            self.closeResumePicker();
            self.setNotice(.warning, if (is_git) "Session context changed; reopen /review git" else "Session context changed; reopen /resume");
            return;
        }
        if (event_ == .paste_start) {
            self.resume_serial +%= 1;
            picker.generation = self.resume_serial;
            return;
        }
        if (self.parser.pasted or self.parser.batch_paste) return;
        switch (event_) {
            .escape, .left, .cancel => {
                self.parser.stop_feed = true;
                self.closeResumePicker();
            },
            .up, .down => {
                self.resume_serial +%= 1;
                picker.move(event_ == .down);
                picker.generation = self.resume_serial;
            },
            .enter => {
                if (self.displayed_resume_generation != picker.generation or self.normalAsyncPending()) return;
                if (self.frame.len != 0) {
                    // Only a manual Enter on a previously delivered choice may
                    // wait for a spinner redraw of that very same menu generation.
                    if (!is_git and self.frame_fresh and self.frame_resume_spinning and self.frame_resume_generation == picker.generation and
                        self.parser.standalone_enter and self.resumeOwnsInput() and self.deferred_resume == null)
                        self.deferred_resume = .{ .generation = picker.generation, .index = picker.selected, .id = picker.sessions[picker.selected].id };
                    return;
                }
                if (picker.git) |list| {
                    if (!self.settingsIdle() or self.blocksSubmit() or self.terminal_notice_pending != null) return;
                    // Every retry needs a new visible selection, including after a refusal.
                    self.resume_serial +%= 1;
                    picker.generation = self.resume_serial;
                    self.parser.stop_feed = true;
                    const prompt = gitReviewPrompt(self.allocator, list.commits[picker.selected]) catch |err| {
                        self.setNotice(.warning, self.describeError(err));
                        return;
                    };
                    defer self.allocator.free(prompt);
                    self.submitTask(prompt, .review, picker.generation, if (picker.session_id == null) .persist_review_git else null) catch |err| {
                        self.setNotice(.warning, self.describeError(err));
                    };
                    return;
                }
                // Move the selected project out before freeing the picker rows.
                // applyManage consumes synchronously or clones the request.
                const row = &picker.sessions[picker.selected];
                const target: session_client.ResumeTarget = .{ .id = row.id, .title = row.title, .project = row.project };
                const project = row.project;
                row.project = null;
                defer if (project) |path| self.allocator.free(path);
                self.parser.stop_feed = true;
                self.closeResumePicker();
                if (self.remote()) |client| _ = self.applyManage(client, .{ .@"resume" = target });
            },
            else => {},
        }
    }

    fn applyManage(self: *Ui, client: session_client.Client, request: session_client.Manage) bool {
        // A successful switch must publish its boundary before the first history
        // event, even if no further display allocation can be made. The reset
        // retains these two capacities; the client supplies the owned caption.
        if (request == .@"resume") self.reserveRecord() catch {
            self.setNotice(.warning, "Out of memory");
            return false;
        };
        if (self.connection.async_actions != null) {
            const purpose: AsyncPurpose = switch (request) {
                .new_session, .@"resume" => .switch_session,
                .change_directory => .change_directory,
                else => .manage,
            };
            const admitted = self.beginAsync(.{ .manage = request }, purpose) != null;
            if (!admitted and request == .saved_sessions) self.clearResumePending();
            return admitted;
        }
        var outcome = client.manage(self.allocator, request) catch |err| {
            if (request == .saved_sessions) self.clearResumePending();
            self.manageFailure(request, err);
            self.requestDraw();
            return false;
        };
        defer outcome.deinit(self.allocator);
        if (request == .change_directory) self.acceptDirectory(&outcome, null) else self.acceptManage(&outcome, request == .@"resume");
        if (request == .saved_sessions) self.clearResumePending();
        return true;
    }

    fn acceptManage(self: *Ui, outcome: *session_client.Outcome, preserve_editor: bool) void {
        if (outcome.saved_sessions) |sessions| {
            if (self.resume_pending) |pending| {
                if (self.resumeContextCurrent(pending.epoch, pending.session_id, pending.launcher)) {
                    if (sessions.len == 0) {
                        self.setNotice(.warning, "No saved sessions");
                    } else {
                        self.closeResumePicker();
                        self.resume_serial +%= 1;
                        self.resume_picker = .{ .sessions = sessions, .epoch = pending.epoch, .session_id = pending.session_id, .launcher = pending.launcher, .generation = self.resume_serial };
                        self.resume_pending = null;
                        outcome.saved_sessions = null;
                        self.setNotice(.quiet, "Ready");
                    }
                }
            }
            self.clearResumePending();
        }
        if (outcome.switched) if (self.remote()) |client| {
            if (preserve_editor) {
                // A recalled entry still belongs to the old owner. Preserve the
                // user's unsent draft behind it, including its paste provenance.
                if (self.input_history.index != null) self.restoreHistoryDraft();
                const parked = self.editor;
                const pasted = self.editor_pasted;
                const command_mode = self.command_mode;
                self.editor = .{ .allocator = self.allocator };
                const result = self.resetSessionView(client.snapshot());
                self.editor.deinit();
                self.editor = parked;
                self.editor_pasted = pasted;
                self.command_mode = command_mode;
                result catch return;
            } else self.resetSessionView(client.snapshot()) catch return;
        };
        // Leaving the owner view ends any handled-terminal wait; the result and
        // its notice stay as the last known state instead of a busy display.
        if (self.remote()) |client| if (!client.snapshot().attached and self.remote_terminal_wait) self.releaseRemoteTerminalWait();
        if (outcome.notice) |notice| {
            if (outcome.restored and outcome.switched) {
                // Local transcript only. The canonical baseline retains notices,
                // and its history items cannot overtake this switch receipt.
                const index = self.addRecord(.notice, "") catch {
                    self.setNotice(.warning, "Display notice unavailable; inspect operation state");
                    return;
                };
                self.records.items[index].body = .fromOwnedSlice(notice);
                self.records.items[index].resume_divider = .pending;
                self.history_notice_shown = true;
            } else self.adoptNotice(.plain, notice);
            outcome.notice = null;
        }
        if (outcome.switched and outcome.restored) self.showSavedCommands();
        self.requestDraw();
    }

    /// A user decision, explicit revocation, or terminal retires this exact request.
    fn settlePermissionDelivery(self: *Ui, id: u64, epoch: u64) void {
        for (self.delivery_fences.items) |*fence| {
            if (fence.permission_epoch == epoch and fence.permission_id == id) fence.proven = true;
        }
    }

    /// 释放当前审批的描述并清空审批状态（包括已显示的审批 id/choice）。
    fn clearPermission(self: *Ui) void {
        if (self.permission) |permission| {
            // An approval can disappear between reads, even halfway through its
            // opening marker. Never deliver its continuation to the composer.
            if (!self.parser.secret) self.parser.abandonPaste();
            self.allocator.free(permission.description);
        }
        self.frame_permission = null;
        self.permission = null;
        self.displayed_permission = null;
        self.displayed_permission_choice = null;
        self.frame_permission_choice = null;
    }

    fn add(self: *Ui, kind: Kind, data: []const u8) !usize {
        return self.addRecord(kind, data);
    }

    fn addRecord(self: *Ui, kind: Kind, data: []const u8) !usize {
        // Prepare every fallible part before publishing an id.
        // A failed body allocation owns no display row.
        try self.reserveRecord();
        var prepared = Record{ .kind = kind };
        errdefer prepared.deinit(self.allocator);
        if (kind == .reasoning) try prepared.attachTail(self.allocator, @max(1, self.size.columns -| 1));
        try prepared.append(self.allocator, data);

        self.records.appendAssumeCapacity(prepared);
        const index = self.records.items.len - 1;
        self.registerRecord(index) catch |err| {
            // Still unpublished: do not retarget fences or remove id zero.
            _ = self.records.pop();
            return err;
        };
        if (kind.localTranscript()) {
            self.compact_composer = false;
            if (self.idle_breaks != 0 or self.frame_idle_breaks != 0) self.idle_notice_barrier = true;
        }
        self.requestDraw();
        return index;
    }

    fn removeRecord(self: *Ui, index: usize) void {
        // A record that is intentionally replaced never keeps an unprovable
        // identity: its fences stay ordered but wait for a fresh frame of the
        // replacement instead of fabricating stale/ABA proof.
        self.retargetDeliveryFences(self.records.items[index].id);
        self.forgetRecord(index);
        var removed = self.records.orderedRemove(index);
        removed.deinit(self.allocator);
        if (self.draft) |i| self.draft = if (i == index) null else if (i > index) i - 1 else i;
        if (self.reasoning) |i| self.reasoning = if (i == index) null else if (i > index) i - 1 else i;
        if (index < self.live_start) self.resetRecordScan();
    }

    fn discardReasoning(self: *Ui) void {
        self.removeRecord(self.reasoning orelse return);
    }

    fn clearActiveTool(self: *Ui) void {
        if (self.active_tool) |active| active.caption.deinit(self.allocator);
        self.active_tool = null;
    }

    fn clearToolCaptions(self: *Ui) void {
        self.tool_calls.clear(self.allocator);
    }

    fn captureToolCaptions(self: *Ui, blocks: []const p.Block) !void {
        try self.tool_calls.capture(self.allocator, blocks);
    }

    /// Consume the canonical FIFO even when a pre-Bridge typed ready summary
    /// supplies the caption. A provisional row never supplies execution text.
    fn executionCaption(self: *Ui, name: []const u8, identity: ?p.ToolDisplayKey) !presentation.Caption {
        const call = try self.tool_calls.take(name, self.allocator);
        defer call.deinit(self.allocator);
        // Prepared background metadata is authoritative even when canonical
        // arguments happened to yield an ordinary bash or control caption.
        if (identity) |value| {
            if (try self.tool_views.cloneReadyCaption(self.allocator, value)) |caption| {
                if (caption.display != null or call.detail == null) return caption;
                caption.deinit(self.allocator);
            }
        }
        return presentation.fromCall(self.allocator, call);
    }

    /// File rows use the strict file diagnostic; automatic bash rows never
    /// use the verbose failure formatter (which can include stderr/stdout).
    fn stageFailureReason(a: std.mem.Allocator, kind: shared.tools.Kind, result: r.Execution) !?[]const u8 {
        if (result.cleanup_failed) return try a.dupe(u8, "cleanup failed");
        if (result.canceled or std.mem.trim(u8, result.text, " \t\r\n").len == 0) return null;
        switch (kind) {
            .read, .image, .edit, .write => return shared.tools.fileReason(a, result.text),
            .bash => if (try shared.tools.bashHostReason(a, result.text)) |reason| return reason,
            else => {},
        }
        const Facts = struct { timed_out: bool = false, signal: ?i64 = null, exit_code: ?i64 = null, @"error": ?[]const u8 = null };
        const facts = std.json.parseFromSlice(Facts, a, result.text, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        defer if (facts) |value| value.deinit();
        if (kind == .bash) if (facts) |parsed| {
            if (parsed.value.timed_out) return try a.dupe(u8, "timed out");
            if (parsed.value.signal) |signal| return try std.fmt.allocPrint(a, "signal {d}", .{signal});
            if (parsed.value.exit_code) |code| if (code != 0) return try std.fmt.allocPrint(a, "exit {d}", .{code});
        };
        const name = if (facts) |parsed| parsed.value.@"error" orelse "" else result.text;
        for ([_][]const u8{ "AccessDenied", "FileNotFound", "PermissionDenied", "IsDir", "NotDir", "InvalidUtf8", "OutsideRoot", "ProtectedSessionFile", "AmbiguousMatch", "NoMatch", "Timeout" }) |known| {
            if (std.mem.eql(u8, name, known)) return try a.dupe(u8, known);
        }
        return try a.dupe(u8, if (kind == .bash) "command failed" else "tool failed");
    }

    pub fn freezeToolStage(self: *Ui) void {
        self.batch_page = null;
        self.batch_offset = 0;
        self.stage_batch_history = null;
        self.stage_ordinary = 0;
        self.stage_failures.clearAndFree(self.allocator);
        self.stage_failure_head = 0;
    }

    fn stageFailures(self: *const Ui) []const u64 {
        return self.stage_failures.items[self.stage_failure_head..];
    }

    /// Newest complete calls fitting in physical rows. Never render older
    /// failures just to measure the page, or give half a call delivery credit.
    fn failurePage(self: *const Ui, room: usize) struct { ids: []const u64, rows: usize } {
        const ids = self.stageFailures();
        var first = ids.len;
        var rows: usize = 0;
        while (first != 0 and rows < room) {
            const record = &self.records.items[self.record_index.get(ids[first - 1]).?];
            const height = record.commandRowCount();
            if (height > room - rows) break;
            rows += height;
            first -= 1;
        }
        return .{ .ids = ids[first..], .rows = rows };
    }

    fn stageCount(self: *const Ui) usize {
        return self.stage_ordinary + self.stageFailures().len;
    }

    // Any later user/prose/notice/local result seals the stage; reasoning is
    // projected separately. Skip the entire live suffix in the transcript scan.
    fn stageStart(self: *const Ui) usize {
        if (self.stageCount() == 0) return self.records.items.len;
        const ordinary = if (self.stage_ordinary != 0) self.stage_ids[0] else std.math.maxInt(u64);
        const failed = if (self.stageFailures().len != 0) self.stageFailures()[0] else std.math.maxInt(u64);
        return self.record_index.get(@min(ordinary, failed, self.stage_batch_history orelse std.math.maxInt(u64))).?;
    }

    // At the admission bound, waiting for the terminal event to seal the stage
    // can deadlock. Hand a chronological prefix back to the normal transcript
    // writer. This changes layout ownership only: output and delivery still
    // require the ordinary full fresh frame. Do not skip older ordinary rows.
    fn spillStagePage(self: *Ui) bool {
        const failures = self.stageFailures();
        if (self.unenqueuedFenceCount() < delivery_fence_capacity) return false;
        if (self.stage_batch_history != null) {
            self.freezeToolStage();
            return true;
        }
        // An off-screen multi-row result cannot prove delivery from a cropped
        // tail. Release the stage to the chronological native transcript, whose
        // full-frame proof covers every child, including rows scrolled above it.
        for (self.delivery_fences.items) |fence| {
            if (fence.proven or fence.enqueued) continue;
            const record = &self.records.items[self.record_index.get(fence.record_id) orelse continue];
            if (record.batch != null and !record.delivery_complete) {
                self.freezeToolStage();
                return true;
            }
        }
        if (failures.len == 0) return false;
        for (self.delivery_fences.items) |fence| {
            if (fence.proven or fence.record_id < failures[0]) continue;
            const record = &self.records.items[self.record_index.get(fence.record_id) orelse continue];
            if (record.command_row and record.command_spans.items[0].outcome == .failed and
                record.stream_generation == fence.generation and !record.delivery_complete) break;
        } else return false;

        const page = failures[0..@min(failures.len, self.size.rows)];
        const last = page[page.len - 1];
        var keep: usize = 0;
        for (self.stage_ids[0..self.stage_ordinary]) |id| {
            if (id <= last) continue;
            self.stage_ids[keep] = id;
            keep += 1;
        }
        self.stage_ordinary = keep;
        self.stage_failure_head += page.len;
        const rest = self.stageFailures();
        if (self.stage_failure_head >= rest.len) {
            std.mem.copyForwards(u64, self.stage_failures.items[0..rest.len], rest);
            self.stage_failures.shrinkRetainingCapacity(rest.len);
            self.stage_failure_head = 0;
        }
        return true;
    }

    fn trackStageResult(self: *Ui, id: u64, failed: bool) void {
        if (failed) {
            self.stage_failures.appendAssumeCapacity(id);
            return;
        }
        if (self.stage_ordinary == tool_window) {
            const displaced = self.stage_ids[0];
            const displaced_index = self.record_index.get(displaced).?;
            if (self.records.items[displaced_index].batch == null) {
                const replacement = &self.records.items[self.record_index.get(id).?];
                // Rollover substitutes this exact new row, not an arbitrary later
                // frame. Repeated evictions carry the same obligations forward.
                for (self.delivery_fences.items) |*fence| {
                    if (fence.proven or fence.enqueued or fence.record_id != displaced) continue;
                    fence.record_id = id;
                    fence.generation = replacement.stream_generation;
                }
                self.removeRecord(displaced_index);
            } else if (self.stage_batch_history == null) self.stage_batch_history = displaced;
            // A complete batch leaves the window as ONE call. Unlike transient
            // ordinary rows its record/fence survives for native scrollback.
            self.stage_ids[0 .. tool_window - 1].* = self.stage_ids[1..].*;
            self.stage_ordinary -= 1;
        }
        self.stage_ids[self.stage_ordinary] = id;
        self.stage_ordinary += 1;
    }

    fn finishToolRows(self: *Ui, status: r.Status) void {
        // Decoration is best effort. The authoritative terminal, interrupted
        // draft, permission release and stage cleanup must always settle.
        var waiting_ticket: ?u64 = null;
        if (status == .canceled) {
            if (self.active_tool) |active| {
                self.interruptedToolRow(active.tool_number, active.caption, .running) catch {};
            } else if (self.tool_views.interrupted) |entry| {
                if (self.tool_views.cancel_ticket) |ticket| {
                    for (&self.async_pending) |*slot| if (slot.*) |*pending| {
                        if (pending.ticket != ticket) continue;
                        pending.canceled_preview = entry;
                        self.tool_views.interrupted = null;
                        waiting_ticket = ticket;
                        break;
                    };
                } else self.interruptedPendingRow(entry);
            }
        }
        self.freezeToolStage();
        self.clearActiveTool();
        self.tool_views.clear(self.allocator);
        self.tool_views.cancel_ticket = waiting_ticket;
    }

    fn interruptedPendingRow(self: *Ui, entry: tool_views_module.Entry) void {
        self.interruptedToolRow(entry.tool_number, entry.caption, if (entry.ready) .ready else .preview) catch {};
    }

    // Display only: no fabricated execution/result, elapsed time, or counts.
    fn interruptedToolRow(self: *Ui, number: u64, caption: presentation.Caption, phase: enum { running, ready, preview }) !void {
        const state: []const u8 = switch (phase) {
            .running => "canceled",
            .ready => "request interrupted",
            .preview => "preview interrupted",
        };
        var record: Record = .{ .kind = .tool, .tool_number = number };
        errdefer record.deinit(self.allocator);
        if (caption.batch) |batch| {
            record.batch = try batch.clone(self.allocator);
            record.batch_not_started = phase != .running;
            // Keep measured child outcomes. A canceled parent without a final
            // batch result does not prove how an individual child ended.
            for (record.batch.?.rows) |*row| if (row.phase == .queued or row.phase == .running) {
                row.phase = if (record.batch_not_started) .skipped else null;
            };
        }
        const label = try std.fmt.allocPrint(self.allocator, "{s}{s}{s}", .{ caption.label, if (caption.label.len == 0) "" else " · ", state });
        defer self.allocator.free(label);
        try record.setCommand(self.allocator, .{ .kind = caption.kind, .name = if (caption.batch != null) "batch_bash" else caption.name, .label = label }, .canceled, null);
        try self.reserveRecord();
        const index = self.records.items.len;
        self.records.appendAssumeCapacity(record);
        self.registerRecord(index) catch |err| {
            _ = self.records.pop();
            return err;
        };
        // This is a terminal transcript row, not a fourth live result. Do not
        // evict a staged completion or transfer its outstanding frame proof.
    }

    fn toolCompleted(self: *Ui, number: ?u64, caption: presentation.Caption, result: r.Execution, local: bool) !void {
        const completion = shared.tools.Completion.fromExecution(result);
        const outcome = completion.outcome;
        const replacement: ?presentation.Caption = if (completion.display) |display|
            try presentation.withBackground(self.allocator, caption, display)
        else
            null;
        defer if (replacement) |value| value.deinit(self.allocator);
        const effective = replacement orelse caption;
        var prepared: Record = .{ .kind = .tool };
        errdefer prepared.deinit(self.allocator);
        if (effective.batch) |batch| {
            prepared.batch = try batch.clone(self.allocator);
            try prepared.batch.?.settleResult(self.allocator, result);
            try prepared.setCommand(self.allocator, .{ .kind = .bash, .name = "batch_bash", .label = "" }, outcome, completion.duration_ms);
        } else {
            const observed = if (outcome == .success) try presentation.completed(self.allocator, effective, completion.file_stats) else blk: {
                const label = try self.allocator.dupe(u8, effective.label);
                errdefer self.allocator.free(label);
                const name = if (effective.name) |display_name| try self.allocator.dupe(u8, display_name) else null;
                errdefer if (name) |display_name| self.allocator.free(display_name);
                break :blk presentation.Caption{
                    .kind = effective.kind,
                    .name = name,
                    .label = label,
                    .display = effective.display,
                    .failure_reason = if (local or outcome != .failed) null else try stageFailureReason(self.allocator, effective.kind, result),
                };
            };
            defer observed.deinit(self.allocator);
            // The reason is owned by this completion, not by the Caption contract.
            defer if (observed.failure_reason) |reason| self.allocator.free(reason);
            const handoff = if (effective.display) |display| display.action == .start and outcome == .success else false;
            try prepared.setCommand(self.allocator, observed, outcome, if (handoff) null else completion.duration_ms);
        }
        const pin = outcome == .failed and prepared.batch == null;
        if (!local and pin) try self.stage_failures.ensureUnusedCapacity(self.allocator, 1);
        try self.reserveRecord();
        const index = self.records.items.len;
        self.records.appendAssumeCapacity(prepared);
        self.registerRecord(index) catch |err| {
            _ = self.records.pop();
            return err;
        };
        self.records.items[index].tool_number = number orelse self.tool_views.takeNumber();
        if (local) self.freezeToolStage() else self.trackStageResult(self.records.items[index].id, pin);
        self.requestDraw();
    }

    fn localCommandOutput(self: *Ui, data: []const u8, truncated: bool) !void {
        const output = try local_command_output.format(self.allocator, data);
        defer self.allocator.free(output.text);
        _ = try self.add(.tool, output.text);
        // A runtime or Bridge cap can cut the JSON envelope itself. Preserve
        // that outer provenance even when the formatter falls back to literal.
        if (truncated) _ = try self.add(.notice, "Local command result was truncated; some output is unavailable.");
    }

    /// Only the currently running call owns the animated execution clock.
    fn pendingCommand(self: *Ui, a: std.mem.Allocator, columns: usize) ![]const u8 {
        const spinner = activity.spinner(self.clock_ms);
        const caption = self.active_tool.?.caption;
        const label = try presentation.commandText(a, caption, .pending, spinner);
        defer a.free(label);
        const label_start = presentation.commandPrefixLen(caption, .pending, spinner);
        const start = self.active_tool.?.started_ms;
        const background_start = if (caption.display) |display| display.action == .start else false;
        // The band opens on the first character after the tool name and moves
        // one column per 40ms frame; the status slot keeps the shared global
        // pulse, and the duration stays wall-clock accurate.
        const elapsed = self.clock_ms -| start;
        const fast_elapsed = self.fast_step *| flow_interval_ms;
        return numberedCommandLine(a, self.active_tool.?.tool_number, label, &.{.{ .start = 0, .end = label.len, .outcome = .pending, .label_start = label_start, .flow_elapsed_ms = fast_elapsed }}, columns, if (background_start) null else elapsed, self.clock_ms);
    }

    /// Ready order and the canonical caption FIFO share the same submission
    /// sequence. The running entry still occupies its view until tool_result,
    /// but has already consumed its FIFO slot at tool_started.
    fn waitingBatch(self: *const Ui, entry: tool_views_module.Entry) ?shared.tools.Batch {
        if (!entry.ready or entry.caption.kind != .bash) return null;
        const consumed: usize = if (self.active_tool) |active| if (active.display_key) |identity| @intFromBool(self.tool_views.get(identity) != null) else 0 else 0;
        const index = (self.tool_calls.cursor -| consumed) + entry.order;
        if (index >= self.tool_calls.items.items.len) return null;
        return self.tool_calls.items.items[index].batch;
    }

    fn appendActiveCommand(self: *Ui, a: std.mem.Allocator, lines: *std.ArrayList([]const u8), columns: usize) !void {
        const active = self.active_tool.?;
        if (active.caption.batch) |batch| return appendBatchLines(a, lines, active.tool_number, batch, columns, self.clock_ms, self.fast_step *| flow_interval_ms, .pending, self.clock_ms -| active.started_ms);
        try lines.append(a, try self.pendingCommand(a, columns));
    }

    fn waitingCommand(self: *Ui, a: std.mem.Allocator, entry: tool_views_module.Entry, columns: usize) ![]const u8 {
        var observed: ?presentation.Caption = null;
        defer if (observed) |value| value.deinit(a);
        const caption = if (entry.write_progress != null and entry.caption.kind == .write) blk: {
            observed = try presentation.provisionalWrite(a, entry.caption, entry.write_progress.?);
            break :blk observed.?;
        } else entry.caption;
        const label = try presentation.commandText(a, caption, .pending, " ");
        defer a.free(label);
        const label_start = presentation.commandPrefixLen(caption, .pending, " ");
        const generating = !entry.ready and entry.write_progress != null and entry.caption.kind == .write;
        // Generating and approval rows remain muted and static, without an
        // execution time; tool_started owns the row flow clock and its timer.
        return numberedCommandLine(a, entry.tool_number, label, &.{.{ .start = 0, .end = label.len, .outcome = .pending, .write_marks = if (caption.write_marks) |marks| marks.shifted(label_start) else null, .generating = generating, .label_start = label_start }}, columns, null, if (generating) self.clock_ms else null);
    }

    /// Each producer assignment starts a new occurrence even if its text is
    /// unchanged. Observing/drawing an occurrence never renews its receipt.
    fn setNotice(self: *Ui, kind: NoticeKind, message: []const u8) void {
        self.retireNotice();
        self.notice = .{ .kind = kind, .text = message, .event = self.notice.event +% 1 };
    }

    fn retireNotice(self: *Ui) void {
        if (self.notice.kind.surface() == .transcript and self.notice.delivery != .published) {
            if (self.appendSafePoint()) self.publishCurrentNotice();
            if (self.notice.delivery != .published) self.deferCurrentNotice() catch {
                // No allocation is required to remember the gap. Do not let later
                // notices pass it; report it once after the retained prefix.
                self.notice_gap = true;
            };
        }
        self.notice = .{ .event = self.notice.event };
    }

    fn deferCurrentNotice(self: *Ui) !void {
        if (self.notice_gap) return;
        try self.deferred_notices.ensureUnusedCapacity(self.allocator, 1);
        const text_ = try self.allocator.dupe(u8, self.notice.text);
        self.deferred_notices.appendAssumeCapacity(.{ .kind = self.notice.kind, .text = text_ });
    }

    fn clearDeferredNotices(self: *Ui) void {
        for (self.deferred_notices.items) |item| self.allocator.free(item.text);
        self.deferred_notices.deinit(self.allocator);
        self.deferred_notices = .empty;
        self.notice_gap = false;
    }

    fn persistentNotice(self: *Ui) bool {
        return self.notice.kind.surface() == .hint and switch (self.notice.kind) {
            .confirm_stop => self.stop_open,
            .queue_conflict => !self.queueOwnerMatches(),
            .settings_title => self.settings_open and self.settings_value_picker != null,
            .settings_hint => self.settings_open and (self.settings_value_picker != null or self.proxy_address_open),
            .pasted_draft => self.editor_pasted,
            .secret_hint, .secret_empty => self.secret_mode,
            .callback_hint => self.codex_open,
            .approval_hint => self.permission != null,
            else => true,
        };
    }

    fn hint(self: *Ui, a: std.mem.Allocator, state: Connection.State) ![]const u8 {
        const persistent = self.persistentNotice();
        if (self.secret_quarantine) return "Esc closes";
        if (self.secret_mode) return if (persistent) self.notice.text else "";
        if (!self.stop_open) {
            if (self.permission) |permission| {
                if (permission.clipped) return "Preview clipped; this request can only be denied";
            }
        }
        if (self.settings_open) {
            if (self.settingsPasteField()) |field| if (field.lossy.*) return invalid_menu_paste_hint;
            if (self.settings_value_picker) |picker| {
                const title = settingsValueTitle(picker.key);
                if (persistent and self.notice.kind != .settings_title) return std.fmt.allocPrint(a, "{s}: {s}", .{ title, self.notice.text });
                return title;
            }
            return if (persistent) self.notice.text else "";
        }
        if (self.provider_open) return if (persistent) self.notice.text else "";
        if (self.jobs != null and self.permission == null and !self.stop_open) return "";
        if (self.model_picker) |*picker| {
            if (picker.query.paste_lossy) return invalid_menu_paste_hint;
            if (persistent) return self.notice.text;
            if (state.model_providers.len == 0) {
                const setup = setupHint(state) orelse missingSetupHint(state);
                return if (setup == .login) selected_login_hint else "No logged-in providers: /login, then /model";
            }
            return "";
        }
        if (self.commandMenuVisible()) return if (self.directory_menu != null and persistent) self.notice.text else "";
        return self.idleHint(state).render(a);
    }

    const IdleHint = struct {
        notice: []const u8 = "",
        pending_effort: ?[]const u8 = null,
        warning: ?[]const u8 = null,

        fn present(self: IdleHint) bool {
            return self.notice.len != 0 or self.pending_effort != null or self.warning != null;
        }
        fn render(self: IdleHint, a: std.mem.Allocator) ![]const u8 {
            const notice = if (self.pending_effort) |effort| try std.fmt.allocPrint(a, "Default thinking: {s}; awaiting model capabilities", .{effort}) else self.notice;
            return if (self.warning) |warning| try std.fmt.allocPrint(a, "{s}{s}{s}", .{ notice, if (notice.len != 0) " | " else "", warning }) else notice;
        }
    };

    fn idleHint(self: *Ui, state: Connection.State) IdleHint {
        var notice: []const u8 = if (self.persistentNotice()) self.notice.text else "";
        if (notice.len == 0 and self.permission == null and !self.stop_open and self.observed_refresh.origin == .manual and self.observed_refresh.phase != .finished)
            notice = self.observed_refresh.message();
        var suppress_setup = false;
        if (notice.len == 0 and !configured(state)) {
            const setup = setupHint(state) orelse if (state.settings_notice == null or state.model.len == 0) missingSetupHint(state) else null;
            if (setup) |cause| {
                const owner: ?SettingsNotice.Event = if (state.settings_notice) |n| n.event else null;
                suppress_setup = self.notice.delivery == .published and self.notice.rejected_setup == cause and std.meta.eql(self.notice.rejected_owner, owner);
                if (!suppress_setup) notice = cause.text();
            }
        }
        if (notice.len == 0 and !suppress_setup and self.remote() != null and !state.available) notice = "Daemon connection unavailable; exit and reconnect";
        // Background activity is rendered in the separate activity row below,
        // not mixed into the actionable notice line.
        var result: IdleHint = .{ .notice = notice };
        if (notice.len == 0) if (state.pending_default_effort) |effort| {
            result.pending_effort = effort.name() orelse "unknown";
        };
        // Persistent capability pending remains a neutral footer state; every
        // other owner notice was already migrated once into the transcript.
        if (state.settings_notice) |warning| {
            if (warning.kind == .capability_pending and self.notice.kind != .capability_pending) result.warning = warning.text;
        }
        return result;
    }

    /// Keep the command and elapsed time legible; IDs belong in /jobs and completion notices.
    fn backgroundJobLine(self: *Ui, a: std.mem.Allocator, job: background_status.Job, single: bool) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(a);
        errdefer out.deinit();
        try out.writer.writeAll(if (single) "background: " else "  ");
        try out.writer.print("{s} ", .{activity.spinner(self.clock_ms)});
        var buf: [32]u8 = undefined;
        const elapsed = elapsedSeconds(&buf, self.clock_ms -| job.started_ms);
        const room = self.size.columns -| 1 -| text.width(out.written());
        const command_space = @min(12, text.width(job.command.slice()));
        const suffix_cols = elapsed.len + 3;
        const show_elapsed = room >= suffix_cols + command_space;
        const command = try presentation.singleLine(a, job.command.slice(), if (show_elapsed) room - suffix_cols else room);
        defer a.free(command);
        try out.writer.writeAll(command);
        if (show_elapsed) try out.writer.print(" · {s}", .{elapsed});
        return out.toOwnedSlice();
    }

    /// 新的思考只占一行，不抢占正文或未结束的工具。
    fn appendDraft(self: *Ui, kind: Kind, value: []const u8) !void {
        if (value.len == 0) return;
        if (kind == .reasoning and (self.draft != null or self.toolsPending())) return;
        const prior = if (kind == .reasoning) self.reasoning else self.draft;
        if (prior) |index| {
            try self.records.items[index].append(self.allocator, value);
        } else {
            const index = try self.add(kind, value);
            if (kind == .reasoning) self.reasoning = index else self.draft = index;
        }
        if (kind == .assistant) {
            self.freezeToolStage();
            self.discardReasoning();
        }
    }

    /// Canonical visible body replaces the draft. Reasoning is deliberately not
    /// retained in UI history; Runtime protocol history remains untouched.
    fn replaceCommitted(self: *Ui, blocks: []const p.Block, clipped: bool, blocks_complete: bool) !void {
        self.discardReasoning();
        var withdrawn_preview = false;
        var truncated_stream = false;
        var revised_stream = false;
        if (self.draft) |i| {
            const record = &self.records.items[i];
            // Bounded canonical text for the ONE exact comparison. The proof
            // that a complete, untruncated canonical body fits the mirror is
            // upstream (64 KiB total copy budget < 128 KiB mirror), so no
            // equivalence between deltas and canonical is ever assumed.
            var canonical: std.ArrayList(u8) = .empty;
            defer canonical.deinit(self.allocator);
            for (blocks) |block| switch (block) {
                .text => |v| try canonical.appendSlice(self.allocator, v),
                else => {},
            };
            if (record.stream != null) {
                if (canonical.items.len == 0 and !clipped and blocks_complete) {
                    // Explicitly withdrawn text is explained; a tool-only answer
                    // never had final prose to withdraw, so it stays silent.
                    withdrawn_preview = blocks.len == 0 and
                        (record.stream.?.visibleRows().len != 0 or record.stream_written != 0);
                    self.removeRecord(i);
                } else {
                    if (!clipped and blocks_complete and canonical.items.len <= canonical_mirror_limit) {
                        const same = !record.clipped and !record.mirror_full and record.body.items.len == canonical.items.len and
                            std.mem.eql(u8, record.body.items, canonical.items);
                        if (!same) {
                            record.output = false;
                            revised_stream = record.stream_written != 0;
                            record.stream_revised = revised_stream;
                            try record.resetStream();
                            record.body.clearRetainingCapacity();
                            record.clipped = false;
                            record.mirror_full = false;
                            try record.append(self.allocator, canonical.items);
                            // Explicit canonical replacement: the older sequences
                            // now require the REPLACEMENT's own source to be shown,
                            // never the retired generation's.
                            if (record.stream) |stream|
                                self.retargetDeliveryFencesTo(record.id, record.stream_generation, stream.acceptedSourceEnd());
                        }
                        record.stream.?.finish() catch {};
                        // A finished body is a new render generation: drop the
                        // cached rows so the next layout re-builds and pins it.
                        // Without a pin the renderer cannot report coverage.
                        record.invalidate();
                    } else {
                        // A clipped/partial canonical is NOT a complete body: keep
                        // the already displayed long stream, mark it explicitly.
                        record.clipped = true;
                        truncated_stream = true;
                        record.stream.?.finish() catch {};
                        record.invalidate();
                    }
                }
            } else {
                record.body.clearRetainingCapacity();
                record.clipped = false;
                record.invalidate();
                for (blocks) |block| switch (block) {
                    .text => |v| try record.append(self.allocator, v),
                    else => {},
                };
                if (clipped) {
                    record.clipped = true;
                    record.invalidate();
                }
                if (record.body.items.len == 0) {
                    withdrawn_preview = record.flow_prefix != null or record.pending_flow_prefix != null;
                    // Authoritative withdrawal: the record is gone, so its fences
                    // settle only through a fresh frame of the applied state.
                    self.removeRecord(i);
                } else {
                    // Rebuilt from canonical blocks without an incremental body:
                    // the same sequences now own the replacement's rows.
                    self.retargetDeliveryFencesTo(record.id, record.stream_generation, 0);
                }
            }
        } else {
            // No prior draft (e.g. reasoning-only preview was discarded): the
            // canonical text creates the record exactly as before.
            for (blocks) |block| switch (block) {
                .text => |v| try self.appendDraft(.assistant, v),
                else => {},
            };
            if (self.draft) |i| {
                const record = &self.records.items[i];
                if (clipped) {
                    record.clipped = true;
                    record.invalidate();
                }
                if (record.body.items.len == 0) {
                    withdrawn_preview = record.flow_prefix != null or record.pending_flow_prefix != null;
                    self.removeRecord(i);
                }
            }
        }
        self.draft = null;
        if (withdrawn_preview) _ = try self.add(.notice, "Stream preview withdrawn (final response has no text)");
        if (truncated_stream) _ = try self.add(.notice, "Final response was truncated for display; the streamed preview above is unchanged");
    }

    /// 把一个 bridge 事件应用到 UI 状态：追加文本、更新状态、插入审批或工具记录等。
    fn event(self: *Ui, item: bridge_module.Item) !void {
        return self.applyEvent(item.event, item.display_truncated, item.canonical_complete);
    }

    /// Pre-application display identity, so the receipt can name the record that
    /// this event actually advanced without predicting later state.
    const DeliveryBefore = struct {
        draft_id: u64,
        reasoning_id: u64,
        next_id: u64,
    };

    fn captureDeliveryBefore(self: *const Ui) DeliveryBefore {
        return .{
            .draft_id = if (self.draft) |index| self.records.items[index].id else 0,
            .reasoning_id = if (self.reasoning) |index| self.records.items[index].id else 0,
            .next_id = self.next_record_id,
        };
    }

    /// The newest record this event created, or null when it created none.
    fn newestDeliveryRecord(self: *const Ui, before_next_id: u64) ?usize {
        if (self.records.items.len == 0) return null;
        const index = self.records.items.len - 1;
        if (self.records.items[index].id >= before_next_id) return index;
        return null;
    }

    /// Receipt capture is payload-aware, not tag-aware: an exactly empty raw
    /// text/reasoning payload appends no source, so it cannot point at the
    /// current body's accepted end. A held CR keeps that end unmoved across the
    /// resolving LF too, so "accepted end unchanged" would be the wrong rule;
    /// only the actual payload length can say whether this event added source.
    fn captureDeliveryReceipt(self: *Ui, before: DeliveryBefore, applied: r.Event) void {
        self.delivery_receipt = null;
        var candidate: ?usize = null;
        var reasoning = false;
        var source = true;
        switch (applied) {
            .permission => |permission| {
                self.delivery_receipt = .{ .id = 0, .generation = 0, .permission_id = permission.id, .permission_epoch = self.inject_epoch };
                return;
            },
            .text => |v| {
                // No bytes were appended, so nothing new needs displaying. The
                // sequence is a metadata fence: its own fresh frame proves it,
                // never the older body's held-CR target (unreachable for it).
                if (v.len == 0) return;
                candidate = self.recordIndexOfId(before.draft_id);
            },
            .assistant_committed => candidate = self.recordIndexOfId(before.draft_id),
            .reasoning => |v| {
                // Empty thinking keeps its explicit UX ownership (the record's
                // newest rows prove it) but carries no new source.
                candidate = self.recordIndexOfId(before.reasoning_id);
                reasoning = true;
                source = v.len != 0;
            },
            // Both own their newly appended row, not the active draft's source.
            .background_completed, .tool_result => source = false,
            .finished => |result| if (result.archived_summary) {
                source = false;
            } else return,
            .user_committed, .compacted, .compaction_failed, .compaction_skipped, .retry_progress, .fallback => {},
            else => return,
        }
        if (candidate == null) candidate = self.newestDeliveryRecord(before.next_id);
        // A suppressed increment created no record. Its sequence needs a fresh
        // frame, not the reasoning row of some future inference round.
        const index = candidate orelse return;
        self.delivery_receipt = .{
            .id = self.records.items[index].id,
            .generation = self.records.items[index].stream_generation,
            .reasoning = reasoning or self.records.items[index].kind == .reasoning,
            .source = source,
        };
    }

    fn recordIndexOfId(self: *const Ui, id: u64) ?usize {
        if (id == 0) return null;
        return self.record_index.get(id);
    }

    fn beginCompactionStatus(self: *Ui) !void {
        if (self.compaction_active) return;
        self.compaction_active = true;
        const index = try self.add(.notice, "Compacting context...");
        self.records.items[index].single_row = true;
        self.compaction_status_id = self.records.items[index].id;
    }

    fn finishCompactionStatus(self: *Ui, message: []const u8) !void {
        if (self.compaction_status_id) |id| {
            self.compaction_status_id = null;
            if (self.recordIndexOfId(id)) |index| {
                const record = &self.records.items[index];
                // A notice already committed to scrollback cannot be edited
                // reliably; keep it as history and append the outcome.
                if (!record.output) {
                    record.body.clearRetainingCapacity();
                    try record.append(self.allocator, message);
                    record.single_row = false;
                    record.invalidate();
                    self.requestDraw();
                    return;
                }
            }
        }
        _ = try self.add(.notice, message);
    }

    fn compactionFailureNotice(err: anyerror, name: []const u8) []const u8 {
        return switch (err) {
            error.NoCompactionCandidate => "No history can be safely compacted yet; context was not changed.",
            error.InsufficientCompaction => "Compaction did not reduce context enough; context was not changed.",
            // Refused before the request: nothing about a summary text could
            // bring the retained part back under the budget.
            error.CompactionImpossible => "Nothing can be compacted: the retained messages alone already exceed the input budget.",
            error.InvalidSummary => "Summary was empty or invalid; context was not changed.",
            error.SummaryRequestedTool => "Summary requested tools; context was not changed.",
            error.SummaryFailed => "Summary request failed; context was not changed.",
            // An unclassified failure shows the name the owner reported.
            else => if (name.len != 0) name else @errorName(err),
        };
    }

    fn settleInterruptedCompaction(self: *Ui) void {
        if (!self.compaction_active) return;
        self.compaction_active = false;
        self.finishCompactionStatus("Compaction interrupted; context was not changed.") catch {};
    }

    /// One typed event applied to the UI. Local workers reach this through the
    /// Bridge; owned remote display deltas reuse the same path directly.
    fn applyEvent(self: *Ui, event_: r.Event, display_truncated: bool, canonical_complete: bool) !void {
        return self.applyNumberedEvent(event_, display_truncated, canonical_complete, null);
    }

    fn applyNumberedEvent(self: *Ui, event_: r.Event, display_truncated: bool, canonical_complete: bool, ordinal: ?u64) !void {
        const delivery_before = self.captureDeliveryBefore();
        defer self.captureDeliveryReceipt(delivery_before, event_);
        self.requestDraw();
        // Cold archives contain measured counters, not a live completion,
        // failure explanation, quota sample, or controller state transition.
        if (event_ == .finished and event_.finished.archived_summary) {
            const archived = event_.finished;
            const i = try self.addRecord(.notice, switch (archived.status) {
                .success => "",
                .failed => "Failed",
                .canceled => "Canceled",
                .paused => "Paused",
            });
            self.records.items[i].notice_level = switch (archived.status) {
                .success => .plain,
                .failed => .failure,
                .canceled, .paused => .warning,
            };
            self.records.items[i].notice_duration_ms = archived.duration_ms;
            self.records.items[i].notice_files_edited = archived.files_edited;
            self.records.items[i].notice_tool_calls = archived.tool_calls;
            return;
        }
        self.display.observe(event_, self.clock_ms);
        switch (event_) {
            .state => |state| {
                // An ordered owner state after a handled terminal is the next
                // task. That holds both while a busy snapshot still waits for
                // owner idle and after a terminal that already saw idle owner
                // state: the busy boolean alone could never prove either case.
                if (self.remote() != null and (self.remote_terminal_wait or self.last_terminal != null)) {
                    self.clearDisconnect();
                    self.remote_terminal_wait = false;
                    self.last_terminal = null;
                    self.tool_views.cancel_ticket = null; // A late receipt cannot append to the next task.
                    self.busy = true;
                    // Old idle samples belong to the finished task and must not
                    // settle the new one; this ordered state is its first busy
                    // evidence even when the snapshot itself still says idle.
                    self.remote_idle_ticks = 0;
                    self.remote_observed_busy = true;
                    self.remote_kind = if (self.remote()) |client| client.snapshot().task_kind else self.remote_kind;
                    self.setNotice(.quiet, "Attached; task is running");
                }
                if (state == .compacting) try self.beginCompactionStatus();
                self.mode = state;
            },
            .user_committed => |v| {
                _ = try self.add(.user, v.text);
                self.clearActiveTool();
                self.tool_views.clearGeneration(self.allocator);
                // Live rows carry the task watermark; cold rows carry the
                // owner's reconstructed ordinal, including through steering.
                if (ordinal) |watermark| self.tool_views.last_number = watermark else if (self.applying_history) self.tool_views.last_number = 0;
                self.draft = null;
                self.discardReasoning();
            },
            .permission_cleared => |id| {
                self.settlePermissionDelivery(id, self.inject_epoch);
                if (self.permission) |permission| if (permission.id == id and permission.epoch == self.inject_epoch) self.clearPermission();
            },
            .text => |v| {
                try self.appendDraft(.assistant, v);
                if (display_truncated and self.draft != null) {
                    self.records.items[self.draft.?].clipped = true;
                    self.records.items[self.draft.?].invalidate();
                }
            },
            .reasoning => |v| {
                try self.appendDraft(.reasoning, v);
                if (display_truncated and self.reasoning != null) {
                    self.records.items[self.reasoning.?].clipped = true;
                    self.records.items[self.reasoning.?].invalidate();
                }
            },
            .assistant_committed => |blocks| {
                try self.captureToolCaptions(blocks);
                try self.replaceCommitted(blocks, display_truncated, canonical_complete);
            },
            .permission => |permission| {
                self.revokeResumeChoice();
                self.displaceJobs(); // A late list receipt cannot cover or own this approval.
                self.closeModelPicker();
                const was_pasting = self.parser.pasted;
                if (was_pasting and self.editor.terminal_paste_id == self.parser.paste_id) {
                    // The approval takes input away from this draft before its terminator.
                    self.editor.paste_lossy = true;
                    self.editor.endPaste();
                    self.parser.abandonPaste();
                }
                self.clearPermission();
                self.permission = .{ .id = permission.id, .description = try self.allocator.dupe(u8, permission.description), .clipped = display_truncated, .choice = if (was_pasting) .deny else .allow_once, .epoch = self.inject_epoch };
                self.permission_scroll = 0;
            },
            .tool_started => |tool| {
                const caption = try self.executionCaption(tool.name, tool.display_key);
                if (self.commandKind()) self.freezeToolStage();
                self.discardReasoning();
                self.clearActiveTool();
                self.active_tool = .{ .id = tool.id, .tool_number = ordinal orelse self.tool_views.numberFor(tool.display_key) orelse self.tool_views.takeNumber(), .caption = caption, .started_ms = tool.started_ms orelse self.clock_ms, .display_key = tool.display_key };
                self.fast_step = 0;
                self.fast_next_ms = self.clock_ms +| flow_interval_ms;
            },
            .batch_progress => |progress| {
                if (self.active_tool) |*active| {
                    if (active.id == progress.id and active.caption.kind == .bash and active.caption.display == null and !active.caption.single_bash and progress.total >= 1 and progress.total <= p.BatchProgress.max_commands and progress.index < progress.total) {
                        // Clipped canonical args may leave only the typed host
                        // progress to identify the group. Never inspect a label.
                        if (active.caption.batch == null) active.caption.batch = try shared.tools.Batch.init(self.allocator, progress.total);
                        try active.caption.batch.?.update(self.allocator, progress);
                    }
                }
            },
            .tool_result => |tool| {
                // FIFO also covers prepare failures/denials without a start.
                // Normal model tools keep captions; explicit local commands also
                // project bounded literal streams without changing canonical data.
                // A local command's own output block already carries stdout,
                // stderr and the exit code, so its caption stays a bare marker.
                const local = tool.local;
                var result = tool.result;
                result.truncated = result.truncated or display_truncated;
                self.discardReasoning(); // Also covers results delivered without a start.
                if (self.active_tool) |active| {
                    if (active.id == tool.id) {
                        // Both events may arrive in one UI tick; use the worker's
                        // measured result, never queue-drain time as execution time.
                        try self.toolCompleted(ordinal orelse active.tool_number, active.caption, result, local);
                        if (active.display_key orelse tool.display_key) |identity| self.tool_views.remove(self.allocator, identity);
                        self.clearActiveTool();
                    }
                } else {
                    const caption = try self.executionCaption(tool.name, tool.display_key);
                    defer caption.deinit(self.allocator);
                    try self.toolCompleted(ordinal orelse self.tool_views.numberFor(tool.display_key), caption, result, local);
                    if (tool.display_key) |identity| self.tool_views.remove(self.allocator, identity);
                }
                if (local and !result.denied) try self.localCommandOutput(result.text, result.truncated);
            },
            .context_snapshot => {},
            .usage => {},
            .retry_progress => |retry| {
                var buf: [64]u8 = undefined;
                _ = try self.add(.notice, retry.notice(&buf));
            },
            .fallback => {
                // Responses 不支持时仅降级一次，之后本进程都使用 Chat。
                _ = try self.add(.notice, "Responses unsupported: switched once to Chat for this process.");
            },
            .compacted => |v| {
                self.compaction_active = false;
                const message = try std.fmt.allocPrint(self.allocator, "Context compacted: estimated input {d} -> {d} tokens. Display history is separate.", .{ v.before, v.after });
                defer self.allocator.free(message);
                try self.finishCompactionStatus(message);
            },
            .compaction_failed => |failure| {
                self.compaction_active = false;
                try self.finishCompactionStatus(compactionFailureNotice(failure.err, failure.name));
            },
            .compaction_skipped => |value| {
                self.compaction_active = false;
                _ = try self.add(.notice, switch (value.reason) {
                    .recent => "Automatic compaction skipped: context has not grown enough since the last compaction.",
                    .rejected => "Automatic compaction skipped: the last automatic summary was rejected; context remains within budget.",
                });
            },
            .background_completed => |terminal| try self.appendBackgroundCompletion(terminal),
            // 这些事件对 UI 没有需要展示的内容。
            .finished => |result| self.finishToolRows(result.status),
            // Raw arguments only feed the shared meter above. Visible rows use
            // bounded typed snapshots produced before Bridge text clipping.
            .tool_preview => {},
            .tool_view => |view| {
                if (ordinal) |n| try self.tool_views.upsertOwned(self.allocator, view, n) else try self.tool_views.upsert(self.allocator, view);
                if (self.toolsPending()) self.discardReasoning();
            },
            .tool_views => |stream| switch (stream.phase) {
                .begin => self.tool_views.begin(self.allocator, stream.generation),
                .commit => self.tool_views.commit(self.allocator, stream.generation),
                .discard => self.tool_views.discard(self.allocator, stream.generation),
            },
        }
    }

    fn canDisconnectBusy(self: *Ui) bool {
        return self.busy and self.remote() != null and self.terminal.remote and !self.remoteSynchronizing() and
            self.composerMounted() and self.editor.bytes.items.len == 0 and !self.editor.paste_lossy and
            !self.command_mode and !self.jobs_displaced and self.resume_picker == null and self.resume_pending == null and
            !self.codex_open and !self.codex_opening and !self.codex_quarantine and !self.hasAsync(.open_stop) and !self.hasAsync(.release_stop);
    }

    fn clearDisconnect(self: *Ui) void {
        if (self.disconnect == null) return;
        self.disconnect = null;
        self.requestDraw();
    }

    fn refreshDisconnect(self: *Ui) void {
        if (self.disconnect) |d| if (self.clock_ms >= d.until_ms or self.task_epoch != d.task_epoch or !self.canDisconnectBusy()) self.clearDisconnect();
    }

    fn quitEmptyComposer(self: *Ui) void {
        std.debug.assert(self.editor.bytes.items.len == 0);
        if (self.busy) {
            if (!self.canDisconnectBusy()) return;
            self.refreshDisconnect();
            if (self.disconnect) |d| {
                if (!d.shown) return;
                self.clearDisconnect();
                self.ctrl_d_exit = true; // Release the SSH view, never cancel its daemon-owned task.
                self.parser.stop_feed = true;
            } else self.disconnect = .{ .until_ms = self.clock_ms +| 1000, .task_epoch = self.task_epoch };
            return;
        }
        if (self.future != null or self.deferred_submit != null or self.command_mode or
            self.resume_pending != null or self.presentationWaiting() or self.remoteSynchronizing()) return;
        const queue = self.queueSnapshot();
        if (queue.active or queue.steering != 0 or queue.follow_up != 0) return;
        self.ctrl_d_exit = true;
        self.parser.stop_feed = true;
    }
    fn exitAuthorized(self: *const Ui) bool {
        return self.ctrl_d_exit or interrupt.signal() != 0;
    }
    fn settingsIdle(self: *const Ui) bool {
        return !self.busy and !self.remoteSynchronizing() and self.future == null and self.permission == null and !self.poisoned and
            !self.exitAuthorized() and !self.secret_mode and !self.secret_quarantine and !self.codex_open and
            !self.codex_opening and !self.codex_quarantine and !self.parser.pasted;
    }
    /// No worker can still publish after its Future was joined. Check borrowed
    /// Bridge items as well as the queue, without reset's cancellation side effects.
    fn idleEnter(self: *Ui) bool {
        if (self.deferred_submit != null or self.presentationWaiting() or !self.settingsIdle() or self.parser.batch_paste or
            self.parser.escape_len != 0 or self.parser.utf8_len != 0 or self.stop_open or
            self.settings_open or self.provider_open or self.model_picker != null or
            self.command_mode or self.mode != null or self.active_tool != null or self.draft != null or
            self.size.columns < 9 or self.size.rows < 7 or
            std.mem.trim(u8, self.editor.bytes.items, " \t\r\n").len != 0) return false;
        const queue = self.inbox.snapshot();
        if (queue.steering != 0 or queue.follow_up != 0) return false;
        std.debug.assert(std.c.pthread_mutex_lock(&self.bridge.mutex) == .SUCCESS);
        defer std.debug.assert(std.c.pthread_mutex_unlock(&self.bridge.mutex) == .SUCCESS);
        return self.bridge.active == 0 and self.bridge.outstanding == 0 and
            self.bridge.pending == null and self.bridge.terminal == null;
    }

    fn commandSuggestion(value: []const u8) bool {
        const start = commandStart(value);
        return start.len != 0 and (start[0] == '/' or start[0] == '!');
    }

    fn suggestionFrame(self: *Ui, state: Connection.State) ?SuggestionFrame {
        if (state.suggestion.status == .ready and commandStart(state.suggestion.text.slice()).len == 0) return null;
        if ((state.suggestion.status != .generating and state.suggestion.status != .ready) or !configured(state) or state.busy or
            !self.settingsIdle() or !self.composerMounted() or self.presentationWaiting() or
            self.jobs_displaced or self.resume_pending != null or self.resume_picker != null or self.commandMenuVisible() or
            self.mode != null or self.active_tool != null or self.draft != null or self.deferred_submit != null or
            self.terminal_notice_pending != null or self.idle_breaks != 0 or self.command_mode or self.editor.bytes.items.len != 0 or
            self.parser.escape_len != 0 or self.parser.utf8_len != 0 or self.size.columns < 9 or self.size.rows < 7) return null;
        if (self.remote()) |client| {
            const snapshot = client.snapshot();
            if (!snapshot.attached or !snapshot.available or snapshot.control_epoch != state.control_epoch or
                !std.meta.eql(snapshot.session_id, state.session_id) or client.buffered()) return null;
        }
        const queue = self.queueSnapshot();
        if (queue.active or queue.confirming or queue.steering != 0 or queue.follow_up != 0 or queue.preview_count != 0) return null;
        // A hidden generation transition cannot release passive resize or
        // displace an actionable hint. The same projection drives drawing.
        if (state.suggestion.status == .generating and (state.background.active_count != 0 or self.idleHint(state).present() or self.flashingEffort() != null)) return null;
        return .{
            .status = state.suggestion.status,
            .generation = state.suggestion.generation,
            .text_hash = std.hash.Wyhash.hash(0, state.suggestion.text.slice()),
            .epoch = state.control_epoch,
            .session = state.session_id,
            .revision = self.editor_revision,
            .task_epoch = self.task_epoch,
        };
    }

    fn closeModelPicker(self: *Ui) void {
        if (self.model_picker) |*picker| picker.deinit();
        self.model_picker = null;
        self.displayed_model_epoch = null;
        self.displayed_model_generation = null;
    }
    /// Project the current draft, not how its bytes entered the composer.
    fn refreshCommandMenu(self: *Ui) void {
        const active = self.settingsIdle() and !self.command_mode and self.jobs == null and self.resume_picker == null and self.model_picker == null and !self.provider_open and !self.settings_open and !self.editor.paste_lossy;
        if (!active) {
            self.command_matches = .{};
            return;
        }
        const found = command_menu_module.suggestions(self.editor.bytes.items, self.editor.cursor, self.parser.pasted);
        // Session management is only executable with a remote adapter; hide it
        // from local foreground mode instead of advertising a dead command.
        var matches = command_menu_module.Matches{};
        if (self.remote() != null) {
            matches = found;
        } else {
            for (found.commands[0..found.len]) |command| {
                if (command_menu_module.sessionOnly(command)) continue;
                matches.commands[matches.len] = command;
                matches.len += 1;
            }
        }
        if (matches.len == 0) {
            self.command_matches = .{};
            return;
        }
        // Compare identities too: /m -> /lg has the same number of candidates.
        if (!std.mem.eql(command_menu_module.Command, self.command_matches.commands[0..self.command_matches.len], matches.commands[0..matches.len])) self.command_menu.changed();
        self.command_matches = matches;
    }
    fn clearDirectoryMenu(self: *Ui) void {
        const menu = self.directory_menu orelse return;
        self.directory_menu = null;
        self.allocator.free(menu.project);
        self.allocator.free(menu.partial);
        directories.free(self.allocator, menu.items);
        self.command_menu.changed();
    }

    fn directoryEditing(self: *const Ui) bool {
        return std.mem.startsWith(u8, self.editor.bytes.items, "/cd ") and self.editor.cursor == self.editor.bytes.items.len and
            !self.editor.paste_lossy and !self.parser.pasted and !self.command_mode and
            self.remote() != null and self.settingsIdle() and self.composerMounted() and !self.jobs_displaced and
            self.resume_pending == null and self.resume_picker == null and !self.presentationWaiting();
    }

    /// Coalesce typed bytes until drawing or a navigation key. Empty results
    /// are cached too: idle redraws never rescan an unchanged directory.
    fn refreshDirectoryMenu(self: *Ui) !void {
        if (!self.directoryEditing()) {
            // A transient pending operation may hide the popup. Don't turn
            // its completion (or an idle metadata tick) into a disk rescan.
            if (!std.mem.startsWith(u8, self.editor.bytes.items, "/cd ")) self.clearDirectoryMenu();
            return;
        }
        const project = self.connection.current().project_dir orelse return self.clearDirectoryMenu();
        const partial = directoryArgument(self.editor.bytes.items);
        if (partial.len >= std.Io.Dir.max_path_bytes) return self.clearDirectoryMenu();
        if (self.directory_menu) |old| {
            if (std.mem.eql(u8, old.project, project) and std.mem.eql(u8, old.partial, partial)) return;
            self.clearDirectoryMenu();
        }
        if (self.directory_oom_revision == self.editor_revision) return;
        self.loadDirectoryMenu(project, partial) catch |err| switch (err) {
            error.OutOfMemory => self.directory_oom_revision = self.editor_revision,
            else => return err,
        };
    }

    fn loadDirectoryMenu(self: *Ui, project: []const u8, partial: []const u8) !void {
        const a = self.allocator;
        const owned_project = try a.dupe(u8, project);
        errdefer a.free(owned_project);
        const owned_partial = try a.dupe(u8, partial);
        errdefer a.free(owned_partial);
        const items: [][]const u8 = directories.list(a, self.io, project, self.connection.home_dir, partial) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            else => &.{}, // Manual path entry remains available.
        };
        self.directory_menu = .{ .project = owned_project, .partial = owned_partial, .items = items };
        self.command_menu.changed();
        for (items, 0..) |item, i| if (std.mem.eql(u8, partial, item)) {
            self.command_menu.selected = i;
            break;
        };
    }

    fn commandMenuVisible(self: *const Ui) bool {
        const directory = if (self.directory_menu) |menu| menu.items.len != 0 and self.directoryEditing() else false;
        return self.settingsIdle() and !self.command_mode and !self.parser.pasted and !self.editor.paste_lossy and (directory or self.command_matches.len != 0) and self.command_menu.state == .open and self.jobs == null and self.resume_picker == null and self.model_picker == null and !self.provider_open and !self.settings_open;
    }
    fn closeCommandMenu(self: *Ui) void {
        self.clearDirectoryMenu();
        self.command_matches = .{};
        self.command_menu.changed();
        self.displayed_command_generation = null;
    }
    fn commandChoiceShown(self: *const Ui) bool {
        return !self.parser.batch_paste and self.commandMenuVisible() and self.frame.len == 0 and
            self.displayed_command_generation == self.command_menu.generation;
    }
    /// Tab only edits the composer, never opens a picker or starts a job. Like
    /// menu confirmation, completion may only use a fully shown current choice.
    fn completeCommandMenu(self: *Ui) !void {
        if (!self.commandChoiceShown()) return;
        const command = self.command_menu.choice(self.command_matches) orelse return;
        const value = command_menu_module.info(command).value;
        if (!std.mem.eql(u8, self.editor.bytes.items, value)) {
            // Prepare before clearing so allocation failure leaves the input intact.
            try self.editor.bytes.ensureTotalCapacity(self.editor.allocator, value.len);
            self.editor.clear();
            self.editor.bytes.appendSliceAssumeCapacity(value);
            self.editor.cursor = value.len;
        }
        self.closeCommandMenu();
        self.refreshCommandMenu();
        self.command_menu.state = .completed;
    }

    /// A bounded or cached listing can omit a valid literal. On Enter only,
    /// probe that spelling (including symlink/.. traversal); uncertainty must
    /// not redirect the user's command to a different, similarly named target.
    fn preferLiteralDirectory(self: *const Ui, menu: DirectoryMenu) bool {
        const path = menu.partial;
        const home_path = std.mem.eql(u8, path, "~") or std.mem.startsWith(u8, path, "~/");
        const base = if (home_path) self.connection.home_dir orelse return true else menu.project;
        if (!std.fs.path.isAbsolute(base)) return true;
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const target = if (std.fs.path.isAbsolute(path))
            std.fmt.bufPrint(&buf, "{s}/.", .{path}) catch return true
        else
            std.fmt.bufPrint(&buf, "{s}{s}{s}/.", .{ base, if (std.mem.endsWith(u8, base, "/")) "" else "/", if (home_path) std.mem.trimStart(u8, path[1..], "/") else path }) catch return true;
        std.Io.Dir.accessAbsolute(self.io, target, .{ .execute = true }) catch |err| return err != error.FileNotFound;
        return true;
    }

    fn chooseDirectory(self: *Ui, browse: bool) !void {
        const menu = self.directory_menu.?;
        const item = menu.items[self.command_menu.selected];
        // A pasted path is literal until the user explicitly navigates the
        // menu. An existing typed path also wins over a cached similar name.
        if (!browse and !menu.moved) {
            if (self.editor_pasted) return self.submit();
            if (menu.partial.len != 0 and (std.mem.eql(u8, item, menu.partial) or
                std.mem.endsWith(u8, menu.partial, "/") or self.preferLiteralDirectory(menu))) return self.submit();
        }
        if (!self.commandChoiceShown()) return;
        // The selected path is borrowed until manage returns or the channel
        // clones it. On refusal the original partial draft remains editable.
        if (!browse) return self.changeDirectoryText(item);
        // The editor will parse this again: don't let a leading filename
        // space become another command separator. Menu labels stay unchanged.
        const prefix = if (item[0] == ' ') "/cd ./" else "/cd ";
        try self.editor.bytes.ensureTotalCapacity(self.editor.allocator, prefix.len + item.len + 1);
        self.editor.clear();
        self.editor.bytes.appendSliceAssumeCapacity(prefix);
        self.editor.bytes.appendSliceAssumeCapacity(item);
        self.editor.bytes.appendAssumeCapacity('/');
        self.editor.cursor = self.editor.bytes.items.len;
        self.input_history.index = null;
        self.dropHistoryDraft();
        self.editor_revision +%= 1;
        self.clearDirectoryMenu();
        self.directory_browse_revision = self.editor_revision;
    }

    /// Only a fully acknowledged, current menu may choose an action. Enter
    /// submits through the usual guarded command path.
    fn acceptCommandMenu(self: *Ui) !void {
        if (!self.commandChoiceShown() or (self.editor_pasted and !self.parser.standalone_enter)) return;
        const command = self.command_menu.choice(self.command_matches) orelse return;
        const item = command_menu_module.info(command);
        self.editor.clear();
        _ = try self.editor.insert(item.value);
        self.closeCommandMenu();
        self.command_matches = command_menu_module.suggestions(self.editor.bytes.items, self.editor.cursor, false);
        self.command_menu.dismiss();
        try self.submit();
    }
    fn backToCommands(self: *Ui, selected: command_menu_module.Command) !void {
        // Prepare before closing the child menu; no stale child-frame authority
        // can confirm the newly opened parent, even if a write is in flight.
        try self.editor.bytes.ensureTotalCapacity(self.editor.allocator, 1);
        self.closeModelPicker();
        self.closeProviderPicker();
        self.closeSettingsMenu();
        self.wipeEditor();
        self.editor.bytes.appendSliceAssumeCapacity("/");
        self.editor.cursor = 1;
        self.closeCommandMenu();
        self.refreshCommandMenu();
        for (self.command_matches.commands[0..self.command_matches.len], 0..) |command, index| {
            if (command == selected) self.command_menu.selected = index;
        }
        self.setNotice(.quiet, "Ready");
    }
    const SettingsModelPicker = enum { none, image, suggestion };

    fn openSettingsModel(self: *Ui, picker: SettingsModelPicker, state: Connection.State) void {
        self.borrowSettingsEditor(.{ .allocator = self.allocator });
        self.settings_model_picker = picker;
        self.settings_menu.clear();
        const selected_ref = switch (picker) {
            .none => unreachable,
            .image => if (state.image_enabled) state.image_model else null,
            .suggestion => state.suggestion_model,
        };
        self.settings_menu.selected = settings_model_module.indexOf(self.settingsFallback(), self.settingsModels(state), state.model_providers, "", selected_ref);
        self.frame_settings_generation = null;
        self.setNotice(.quiet, "Ready");
    }
    fn settingsModelOpen(self: *const Ui) bool {
        return self.settings_model_picker != .none;
    }
    /// Any settings child that borrows the editor as a bounded query.
    fn settingsQueryOpen(self: *const Ui) bool {
        return self.settingsModelOpen() or self.proxy_open;
    }
    fn settingsModels(self: *const Ui, state: Connection.State) []const core_config.Model {
        return switch (self.settings_model_picker) {
            .none => unreachable,
            .image => state.image_models,
            .suggestion => state.suggestion_models,
        };
    }
    fn settingsFallback(self: *const Ui) settings_model_module.Fallback {
        return switch (self.settings_model_picker) {
            .none => unreachable,
            .image => .off,
            .suggestion => .current_task,
        };
    }
    fn dropSettingsDraft(self: *Ui) void {
        if (self.settings_draft) |*draft| {
            draft.clear();
            std.crypto.secureZero(u8, draft.bytes.allocatedSlice());
            draft.deinit();
        }
        self.settings_draft = null;
    }
    fn anyProxyOpen(self: *const Ui) bool {
        return self.proxy_open or self.proxy_sub_open or self.proxy_address_open;
    }
    fn borrowSettingsEditor(self: *Ui, next: input.Editor) void {
        std.debug.assert(self.settings_draft == null);
        self.settings_draft = self.editor;
        self.editor = next;
        self.editor_pasted = false;
    }
    fn beginProxyPicker(self: *Ui) void {
        self.borrowSettingsEditor(.{ .allocator = self.allocator });
        self.proxy_open = true;
        self.proxy_sub_open = true;
        self.proxy_address_open = false;
        self.settings_menu.clear();
        self.settings_menu.selected = 0;
        self.displayed_proxy_fingerprint = null;
        self.frame_proxy_fingerprint = null;
        self.displayed_settings_generation = null;
        self.frame_settings_generation = null;
        self.parser.stop_feed = true;
    }
    /// Prefill is committed only after its buffer exists, so a failed open can
    /// neither leak nor drop the parent draft. The current endpoint is never
    /// rewritten by the UI; the owner publishes what it saved.
    fn beginProxyAddress(self: *Ui, state: Connection.State) !void {
        var buffer: [settings_menu_module.endpoint_buffer_bytes]u8 = undefined;
        const current = endpointText(&buffer, state);
        var next: input.Editor = .{ .allocator = self.allocator };
        errdefer next.deinit();
        try next.bytes.ensureTotalCapacity(self.allocator, current.len);
        next.bytes.appendSliceAssumeCapacity(current);
        next.cursor = current.len;
        self.dropHistoryDraft();
        self.vertical_column = null;
        self.input_history.index = null;
        self.borrowSettingsEditor(next);
        self.proxy_open = false;
        self.proxy_sub_open = true;
        self.proxy_address_open = true;
        self.settings_menu.clear();
        self.settings_menu.selected = 0;
        self.displayed_proxy_fingerprint = null;
        self.frame_proxy_fingerprint = null;
        self.displayed_settings_generation = null;
        self.frame_settings_generation = null;
        self.parser.stop_feed = true;
        self.setNotice(.settings_hint, "Address");
    }
    fn restoreSettingsEditor(self: *Ui) void {
        const draft = self.settings_draft orelse return;
        self.dropHistoryDraft();
        self.vertical_column = null;
        self.input_history.index = null;
        std.crypto.secureZero(u8, self.editor.bytes.allocatedSlice());
        self.editor.clear();
        self.editor.deinit();
        self.editor = draft;
        self.settings_draft = null;
        self.editor_pasted = false;
    }
    fn closeSettingsMenu(self: *Ui) void {
        self.restoreSettingsEditor();
        self.settings_open = false;
        self.settings_model_picker = .none;
        self.proxy_open = false;
        self.proxy_sub_open = false;
        self.proxy_address_open = false;
        self.displayed_picker_fingerprint = null;
        self.frame_picker_fingerprint = null;
        self.displayed_proxy_fingerprint = null;
        self.frame_proxy_fingerprint = null;
        self.settings_value_picker = null;
        self.settings_menu.clear();
        self.parser.stop_feed = true;
        self.displayed_settings_generation = null;
    }
    fn openSettingsMenu(self: *Ui) void {
        self.closeModelPicker();
        self.closeProviderPicker();
        self.closeCommandMenu();
        self.closeSettingsMenu();
        self.settings_menu.selected = 0;
        self.settings_open = true;
        self.parser.stop_feed = true;
        self.setNotice(.quiet, "Ready");
    }
    fn backToSettings(self: *Ui) void {
        const parent: usize = switch (self.settings_model_picker) {
            .image => 3,
            .suggestion => 5,
            .none => if (self.anyProxyOpen()) 4 else 0,
        };
        self.restoreSettingsEditor();
        self.displayed_picker_fingerprint = null;
        self.frame_picker_fingerprint = null;
        self.displayed_proxy_fingerprint = null;
        self.frame_proxy_fingerprint = null;
        self.settings_value_picker = null;
        self.settings_model_picker = .none;
        self.proxy_open = false;
        self.proxy_sub_open = false;
        self.proxy_address_open = false;
        self.settings_menu.clear();
        self.settings_menu.selected = parent;
        self.displayed_settings_generation = null;
        self.frame_settings_generation = null;
        self.parser.stop_feed = true;
        self.setNotice(.quiet, "Ready");
    }
    fn settingsValueTitle(key_: preference.Key) []const u8 {
        return switch (key_) {
            .compaction_enabled => "Auto compaction",
            .command_timeout_ms => "Command timeout (s)",
            .request_timeout_ms => "All inference request timeout (s)",
            .show_reported_usage => unreachable, // Legacy preference; no menu entry.
        };
    }
    fn openSettingsValue(self: *Ui, key_: preference.Key, state: Connection.State) void {
        const current: ?u32 = switch (key_) {
            .compaction_enabled => @intFromBool(state.limits.compaction_enabled),
            .command_timeout_ms => state.limits.command_timeout_ms,
            .request_timeout_ms => state.limits.request_timeout_ms,
            .show_reported_usage => return,
        };
        self.settings_return_selected = self.settings_menu.selected;
        self.settings_value_picker = settings_value_module.Picker.init(key_, current, state.limits);
        self.settings_menu.clear();
        self.settings_menu.selected = 0;
        for (0..self.settings_value_picker.?.count()) |index| {
            const value = self.settings_value_picker.?.chosen(index) catch continue;
            if (value == current) {
                self.settings_menu.selected = index;
                break;
            }
        }
        self.displayed_settings_generation = null;
        self.frame_settings_generation = null;
        self.parser.stop_feed = true;
        self.setNotice(.settings_title, settingsValueTitle(key_));
    }
    fn backFromSettingsValue(self: *Ui) void {
        self.settings_value_picker = null;
        self.settings_menu.clear();
        self.settings_menu.selected = self.settings_return_selected;
        self.displayed_settings_generation = null;
        self.frame_settings_generation = null;
        self.parser.stop_feed = true;
        self.setNotice(.quiet, "Ready");
    }
    fn savePreference(self: *Ui, key_: preference.Key, value: ?u32) bool {
        self.bridge.reset() catch {
            self.setNotice(.warning, "Settings require a drained session bridge");
            return false;
        };
        const save = self.connection.preference_fn orelse {
            self.setNotice(.warning, "Global settings unavailable; changes disabled");
            return false;
        };
        if (self.connection.async_actions != null) {
            _ = self.beginAsync(.{ .preference = .{ .key = key_, .value = value } }, .preference);
            return false;
        }
        save(self.connection.context, key_, value) catch |err| {
            self.settingsSaveFailure(err);
            return false;
        };
        self.display.context = self.connection.current().initial_context;
        self.frame_settings_generation = null;
        self.publishNotice("Settings saved");
        return true;
    }
    fn settingsValueKey(self: *Ui, event_: input.Event) !void {
        const picker = &self.settings_value_picker.?;
        if (event_ == .left or event_ == .escape or event_ == .cancel) {
            if (picker.editing) {
                picker.editing = false;
                picker.clear();
                self.settings_menu.clear();
                self.displayed_settings_generation = null;
                self.frame_settings_generation = null;
                self.parser.stop_feed = true;
                self.setNotice(.quiet, "Ready");
            } else self.backFromSettingsValue();
            return;
        }
        switch (event_) {
            .paste_start => self.settings_menu.generation +%= 1,
            .text => |value| {
                if (picker.editing) {
                    if (picker.append(value.value)) {
                        self.setNotice(.settings_title, settingsValueTitle(picker.key));
                    } else {
                        if (value.pasted) picker.paste_lossy = true;
                        self.setNotice(.warning, "Use positive seconds with up to three decimal places");
                    }
                    self.settings_menu.generation +%= 1;
                }
            },
            .backspace, .delete, .clear, .kill_start, .kill_end => if (picker.editing) {
                if (event_ == .backspace or event_ == .delete) picker.backspace() else picker.clear();
                self.settings_menu.generation +%= 1;
            },
            .up, .down => if (!picker.editing) self.settings_menu.move(event_ == .down, picker.count()),
            .enter => {
                if (!self.settingsIdle() or self.frame.len != 0 or
                    self.displayed_settings_generation != self.settings_menu.generation) return;
                self.settings_menu.generation +%= 1;
                self.displayed_settings_generation = null;
                self.parser.stop_feed = true;
                if (!self.connection.current().global_settings_available) {
                    self.setNotice(.warning, "Global settings unavailable; changes disabled");
                    return;
                }
                if (picker.editing) {
                    const selected = picker.submitCustom() catch {
                        self.setNotice(.warning, "Invalid value; previous setting kept");
                        return;
                    };
                    self.settings_menu.clear();
                    self.settings_menu.selected = selected;
                    self.frame_settings_generation = null;
                    self.setNotice(.settings_hint, "Value staged; Enter after redraw saves");
                    return;
                }
                if (picker.isCustom(self.settings_menu.selected)) {
                    picker.beginCustom();
                    self.settings_menu.clear();
                    self.frame_settings_generation = null;
                    self.setNotice(.settings_hint, "Enter seconds with up to three decimal places");
                    return;
                }
                const value = picker.chosen(self.settings_menu.selected) catch {
                    self.setNotice(.warning, "Invalid value; previous setting kept");
                    return;
                };
                if (self.savePreference(picker.key, value)) self.backFromSettingsValue();
            },
            else => {},
        }
    }
    /// The main editor is exclusively a bounded child query while a settings
    /// model picker is open. Revoke before allocating: an insertion OOM cannot
    /// retain the old ACK.
    fn pickerQueryChanged(self: *Ui) void {
        self.settings_menu.selected = 0;
        self.settings_menu.generation +%= 1;
        self.displayed_settings_generation = null;
        self.frame_settings_generation = null;
        self.displayed_picker_fingerprint = null;
        self.frame_picker_fingerprint = null;
    }
    fn proxyQueryChanged(self: *Ui) void {
        self.settings_menu.selected = 0;
        self.settings_menu.generation +%= 1;
        self.displayed_settings_generation = null;
        self.frame_settings_generation = null;
        self.displayed_proxy_fingerprint = null;
        self.frame_proxy_fingerprint = null;
    }
    fn settingsQueryChanged(self: *Ui) void {
        if (self.proxy_open) self.proxyQueryChanged() else self.pickerQueryChanged();
    }
    /// Any address edit revokes the acknowledgement; only a fresh complete
    /// frame can authorize a save, even inside one read or paste batch.
    fn proxyAddressChanged(self: *Ui) void {
        self.settings_menu.generation +%= 1;
        self.displayed_settings_generation = null;
        self.frame_settings_generation = null;
    }
    fn addressFits(self: *const Ui, columns: usize) bool {
        return text.width("Address> ") + text.width(self.editor.bytes.items) <= columns;
    }
    /// Back from a proxy child lands on the row that owned it; the Settings
    /// root and its draft are untouched.
    fn backToProxySubmenu(self: *Ui, selected: usize) void {
        self.restoreSettingsEditor();
        self.proxy_open = false;
        self.proxy_address_open = false;
        self.proxy_sub_open = true;
        self.displayed_proxy_fingerprint = null;
        self.frame_proxy_fingerprint = null;
        self.settings_menu.clear();
        self.settings_menu.selected = selected;
        self.displayed_settings_generation = null;
        self.frame_settings_generation = null;
        self.parser.stop_feed = true;
        self.setNotice(.quiet, "Ready");
    }
    fn openProxyAddress(self: *Ui) void {
        self.beginProxyAddress(self.connection.current()) catch {
            self.setNotice(.warning, "Out of memory; address editor not opened");
        };
    }
    fn proxyAddressNotice(cleared: bool) []const u8 {
        return if (cleared) "Cleared proxy override; new sessions use system settings" else "Saved proxy address; main route applies in a new session";
    }

    /// Empty input removes the proxy override through the same owner callback. The UI
    /// never mutates its own endpoint: a failed save keeps the old value.
    fn saveProxyAddress(self: *Ui, state: Connection.State) void {
        if (!state.global_settings_available) {
            self.setNotice(.warning, "Global settings unavailable; changes disabled");
            return;
        }
        const raw = std.mem.trim(u8, self.editor.bytes.items, " \t");
        const invalid_address = "Invalid proxy address; use host:port, [IPv6]:port, or clear for system settings";
        const parsed = core_config.parseProxyEndpoint(raw) catch {
            self.setNotice(.warning, invalid_address);
            return;
        };
        const save = self.connection.proxy_address_fn orelse {
            self.setNotice(.warning, "Global settings unavailable; changes disabled");
            return;
        };
        var buffer: [settings_menu_module.endpoint_buffer_bytes]u8 = undefined;
        const value: []const u8 = if (parsed) |endpoint| blk: {
            if (endpoint.address.len == 0 or endpoint.port == 0) {
                self.setNotice(.warning, invalid_address);
                return;
            }
            if (std.mem.findScalar(u8, endpoint.address, ':') != null)
                break :blk std.fmt.bufPrint(&buffer, "[{s}]:{d}", .{ endpoint.address, endpoint.port }) catch {
                    self.setNotice(.warning, invalid_address);
                    return;
                };
            break :blk std.fmt.bufPrint(&buffer, "{s}:{d}", .{ endpoint.address, endpoint.port }) catch {
                self.setNotice(.warning, invalid_address);
                return;
            };
        } else "";
        self.bridge.reset() catch {
            self.setNotice(.warning, "Settings require a drained session bridge");
            return;
        };
        if (self.connection.async_actions != null) {
            _ = self.beginAsync(.{ .proxy_address = value }, .proxy_address);
            return;
        }
        save(self.connection.context, value) catch |err| {
            self.settingsSaveFailure(err);
            return;
        };
        // The owner publishes; then the submenu shows the saved endpoint.
        self.display.context = self.connection.current().initial_context;
        self.backToProxySubmenu(0);
        self.publishNotice(proxyAddressNotice(parsed == null));
    }
    fn proxySubKey(self: *Ui, event_: input.Event) !void {
        switch (event_) {
            .escape, .cancel, .left => self.backToSettings(),
            .up, .down => self.settings_menu.move(event_ == .down, settings_menu_module.proxy_labels.len),
            .paste_start => self.settings_menu.generation +%= 1,
            .enter => {
                if (!self.settingsIdle() or self.frame.len != 0 or
                    self.displayed_settings_generation != self.settings_menu.generation) return;
                // Opening a child consumes the acknowledgement.
                self.settings_menu.generation +%= 1;
                self.displayed_settings_generation = null;
                self.frame_settings_generation = null;
                self.parser.stop_feed = true;
                const state = self.connection.current();
                if (!state.global_settings_available) {
                    self.setNotice(.warning, "Global settings unavailable; changes disabled");
                    return;
                }
                if (self.settings_menu.selected == 0) {
                    self.openProxyAddress();
                    return;
                }
                self.beginProxyPicker();
                self.setNotice(.quiet, "Ready"); // The picker renders its own endpoint guidance.
            },
            else => {},
        }
    }
    fn proxyAddressKey(self: *Ui, event_: input.Event) !void {
        switch (event_) {
            .escape, .cancel => self.backToProxySubmenu(0),
            // Left is a cursor move while text remains; at the raw origin it
            // cancels without writing, matching the Custom value editor.
            .left => {
                if (self.editor.cursor == 0) {
                    self.backToProxySubmenu(0);
                    return;
                }
                self.proxyAddressChanged();
                self.editor.left();
            },
            .right => {
                self.proxyAddressChanged();
                self.editor.right();
            },
            .home => {
                self.proxyAddressChanged();
                self.editor.cursor = 0;
            },
            .end => {
                self.proxyAddressChanged();
                self.editor.cursor = self.editor.bytes.items.len;
            },
            .paste_start => {
                self.proxyAddressChanged();
                self.setNotice(.settings_hint, "Address pasted; review it, then Enter after redraw saves");
            },
            .text => |value| {
                self.proxyAddressChanged();
                if (value.value.len > core_config.max_proxy_endpoint_bytes -| self.editor.bytes.items.len) {
                    if (value.pasted) self.editor.paste_lossy = true;
                    self.setNotice(.warning, "Address limit: 320 bytes");
                    return;
                }
                _ = try self.editor.insert(value.value);
                if (value.pasted) self.setNotice(.settings_hint, "Address pasted; review it, then Enter after redraw saves");
            },
            .backspace, .delete, .clear, .kill_start, .kill_end => {
                self.proxyAddressChanged();
                switch (event_) {
                    .backspace => self.editor.backspace(),
                    .delete => self.editor.delete(),
                    .clear, .kill_start => self.wipeEditor(),
                    .kill_end => self.editor.killEnd(),
                    else => unreachable,
                }
            },
            .enter => {
                if (!self.settingsIdle() or self.frame.len != 0) return;
                // Visible state authorizes the save: text that cannot be shown
                // in full is refused with a reason instead of failing silently.
                if (self.editor.bytes.items.len > core_config.max_proxy_endpoint_bytes or !self.addressFits(self.size.columns -| 1)) {
                    self.proxyAddressChanged();
                    self.parser.stop_feed = true;
                    self.setNotice(.warning, "Resize: the full address must be visible to save");
                    return;
                }
                if (self.displayed_settings_generation != self.settings_menu.generation) return;
                // Consume the acknowledgement before any attempt; a repeated
                // Enter in the same read batch cannot save twice.
                self.proxyAddressChanged();
                self.parser.stop_feed = true;
                self.saveProxyAddress(self.connection.current());
            },
            else => {},
        }
    }
    /// One acknowledged Enter toggles exactly one exact model. The owner saves
    /// and republishes, so failed saves leave the checkbox and configuration
    /// unchanged. Never derive a proxy address here.
    fn toggleProxy(self: *Ui, acknowledged: ?proxy_picker_module.Fingerprint, state: Connection.State) !void {
        const previous = acknowledged orelse return;
        const current = proxy_picker_module.fingerprint(state.models, state.model_providers, state.proxy_models, state.proxy_configured, state.proxy_address, state.proxy_port) orelse return;
        if (!std.mem.eql(u8, &previous, &current)) return;
        if (!state.global_settings_available) {
            self.setNotice(.warning, "Global settings unavailable; changes disabled");
            return;
        }
        if (!state.proxy_configured) return;
        const name = proxy_picker_module.candidate(state.models, state.model_providers, self.editor.bytes.items, self.settings_menu.selected) orelse return;
        const save = self.connection.proxy_fn orelse {
            self.setNotice(.warning, "Global settings unavailable; changes disabled");
            return;
        };
        self.bridge.reset() catch {
            self.setNotice(.warning, "Settings require a drained session bridge");
            return;
        };
        if (self.connection.async_actions != null) {
            _ = self.beginAsync(.{ .proxy = .{ .model = name, .enabled = !proxy_picker_module.isSelected(state.proxy_models, name) } }, .proxy);
            return;
        }
        save(self.connection.context, name, !proxy_picker_module.isSelected(state.proxy_models, name)) catch |err| {
            self.settingsSaveFailure(err);
            return;
        };
        // The owner publishes; the UI never rewrites its own selected copy.
        self.display.context = self.connection.current().initial_context;
        self.frame_settings_generation = null;
        self.publishNotice("Saved proxy models; main route applies in a new session");
    }
    const invalid_menu_paste_hint = "Paste contained invalid or omitted text; Ctrl-U clears";
    const MenuPasteField = struct {
        id: *?u64,
        lossy: *bool,

        fn of(field: anytype) MenuPasteField {
            return .{ .id = &field.terminal_paste_id, .lossy = &field.paste_lossy };
        }
    };
    fn settingsPasteField(self: *Ui) ?MenuPasteField {
        if (self.settings_value_picker) |*picker| return if (picker.editing) MenuPasteField.of(picker) else null;
        return if (self.settingsQueryOpen() or self.proxy_address_open) MenuPasteField.of(&self.editor) else null;
    }
    /// Only the public field that saw the opening marker can accept its text.
    /// All other events in this paste (including the terminator-read suffix)
    /// are inert; the next independent key uses normal frame authority.
    fn menuInputAllowed(self: *const Ui, event_: input.Event, field: ?MenuPasteField) bool {
        if (event_ == .paste_start) {
            if (field) |f| f.id.* = self.parser.paste_id;
            return true;
        }
        if (self.parser.pasted) {
            const f = field orelse return false;
            if (f.id.* != self.parser.paste_id) return false;
            if (event_ == .invalid_input) f.lossy.* = true;
            return event_ == .text and event_.text.pasted;
        }
        if (self.parser.batch_paste or (event_ == .text and event_.text.pasted)) return false;
        return event_ != .enter or field == null or !field.?.lossy.*;
    }
    fn settingsKey(self: *Ui, event_: input.Event) !void {
        if (self.normalAsyncPending() and event_ != .escape and event_ != .cancel and event_ != .left) return;
        if (!self.menuInputAllowed(event_, self.settingsPasteField())) return;
        if (self.settings_value_picker != null) return self.settingsValueKey(event_);
        if (self.proxy_address_open) return self.proxyAddressKey(event_);
        if (self.proxy_open and (event_ == .left or event_ == .escape or event_ == .cancel)) {
            self.backToProxySubmenu(1);
            return;
        }
        // The active models picker keeps the parent marker for its breadcrumb,
        // so it must not intercept its own query, navigation or Enter.
        if (self.proxy_sub_open and !self.proxy_open) return self.proxySubKey(event_);
        if (self.settingsModelOpen() and (event_ == .left or event_ == .escape or event_ == .cancel)) {
            self.backToSettings();
            return;
        }
        switch (event_) {
            .escape, .cancel => self.closeSettingsMenu(),
            .left => try self.backToCommands(.settings),
            .paste_start => self.settings_menu.generation +%= 1,
            .text => |value| {
                if (self.settingsQueryOpen()) {
                    self.settingsQueryChanged();
                    if (value.value.len <= 256 -| self.editor.bytes.items.len) {
                        _ = try self.editor.insert(value.value);
                    } else {
                        if (value.pasted) self.editor.paste_lossy = true;
                        self.setNotice(.warning, "Search limit: 256 bytes");
                    }
                }
            },
            .backspace, .delete, .clear, .kill_start, .kill_end => if (self.settingsQueryOpen()) {
                self.settingsQueryChanged();
                switch (event_) {
                    .backspace => self.editor.backspace(),
                    .delete => self.editor.delete(),
                    .clear, .kill_start => self.wipeEditor(),
                    .kill_end => self.editor.killEnd(),
                    else => unreachable,
                }
            },
            .right => if (self.settingsQueryOpen()) {
                self.editor.right();
            },
            .home => if (self.settingsQueryOpen()) {
                self.editor.cursor = 0;
            },
            .end => if (self.settingsQueryOpen()) {
                self.editor.cursor = self.editor.bytes.items.len;
            },
            .up, .down => {
                const state = self.connection.current();
                const total: usize = if (self.proxy_open)
                    proxy_picker_module.count(state.models, state.model_providers, self.editor.bytes.items)
                else if (self.settingsModelOpen())
                    settings_model_module.count(self.settingsFallback(), self.settingsModels(state), state.model_providers, self.editor.bytes.items)
                else
                    settings_menu_module.labels.len;
                self.settings_menu.move(event_ == .down, total);
            },
            .enter => {
                if (!self.settingsIdle() or self.frame.len != 0 or
                    self.displayed_settings_generation != self.settings_menu.generation) return;
                // Revoke before any attempt, including failed saves. Discard the
                // read batch tail; only a new complete frame can authorize again.
                self.settings_menu.generation +%= 1;
                self.displayed_settings_generation = null;
                const acknowledged = self.displayed_picker_fingerprint;
                self.displayed_picker_fingerprint = null;
                self.frame_picker_fingerprint = null;
                const acknowledged_proxy = self.displayed_proxy_fingerprint;
                self.displayed_proxy_fingerprint = null;
                self.frame_proxy_fingerprint = null;
                self.parser.stop_feed = true;
                const state = self.connection.current();
                if (self.proxy_open) return self.toggleProxy(acknowledged_proxy, state);
                if (self.settingsModelOpen()) {
                    const previous = acknowledged orelse return;
                    const current = settings_model_module.fingerprint(self.settingsModels(state), state.model_providers) orelse return;
                    if (!std.mem.eql(u8, &previous, &current)) return;
                }
                if (!state.global_settings_available) {
                    self.setNotice(.warning, "Global settings unavailable; changes disabled");
                    return;
                }
                if (!self.settingsQueryOpen() and (self.settings_menu.selected == 3 or self.settings_menu.selected == 5)) {
                    self.openSettingsModel(if (self.settings_menu.selected == 3) .image else .suggestion, state);
                    return;
                }
                if (!self.settingsQueryOpen() and self.settings_menu.selected == 4) {
                    self.backToProxySubmenu(0);
                    return;
                }
                if (!self.settingsQueryOpen()) {
                    if (settings_menu_module.preferenceKey(self.settings_menu.selected)) |key_| {
                        if (key_ == .compaction_enabled) {
                            _ = self.savePreference(key_, @intFromBool(!state.limits.compaction_enabled));
                        } else self.openSettingsValue(key_, state);
                    }
                    return;
                }
                self.bridge.reset() catch {
                    self.setNotice(.warning, "Settings require a drained session bridge");
                    return;
                };
                const is_suggestion = self.settings_model_picker == .suggestion;
                const save = (if (is_suggestion) self.connection.suggestion_model_fn else self.connection.image_fn) orelse {
                    self.setNotice(.warning, "Global settings unavailable; changes disabled");
                    return;
                };
                const selected = settings_model_module.choice(self.settingsFallback(), self.settingsModels(state), state.model_providers, self.editor.bytes.items, self.settings_menu.selected) orelse return;
                if (self.connection.async_actions != null) {
                    _ = if (is_suggestion) self.beginAsync(.{ .suggestion_model = selected }, .suggestion_model) else self.beginAsync(.{ .image = selected }, .image);
                    return;
                }
                save(self.connection.context, selected) catch |err| {
                    self.settingsSaveFailure(err);
                    return;
                };
                self.backToSettings();
                // Owner publishes, UI never speculates or mutates the snapshot.
                // Schema rewrites may explicitly invalidate context.
                const updated = self.connection.current();
                self.display.context = updated.initial_context;
                self.frame_settings_generation = null;
                self.setNotice(.quiet, "Ready");
            },
            else => {},
        }
    }
    fn closeProviderPicker(self: *Ui) void {
        self.provider_open = false;
        self.provider_picker.clear(); // Lifetime generation survives close/reopen.
        self.displayed_provider_generation = null;
    }
    fn openProviderPicker(self: *Ui) void {
        self.closeModelPicker();
        self.closeCommandMenu();
        self.closeProviderPicker();
        const state = self.connection.current();
        self.provider_choices = provider_picker_module.choices(!configured(state) and state.provider == null);
        self.provider_picker.selected = 0;
        for (self.provider_choices.items[0..self.provider_choices.len], 0..) |choice, index| {
            if (choice == .provider and state.provider == choice.provider) self.provider_picker.selected = index;
        }
        self.provider_open = true;
        self.setNotice(.quiet, "Ready");
    }
    fn revokeCodexInput(self: *Ui) void {
        self.codex_callback.wipe();
        self.codex_paste_allowed = false;
        self.pending_codex_generation = null;
        self.displayed_codex_generation = null;
    }

    fn beginCodexInput(self: *Ui) void {
        self.revokeResumeChoice();
        self.revokeCodexInput();
        self.codex_submitted = false;
        self.codex_quarantine = false;
        self.parser.secretMode(true);
    }

    fn closeCodexLogin(self: *Ui) void {
        self.revokeCodexInput();
        self.codex_open = false;
        self.codex_opening = false;
        self.codex_from_launcher = false;
        self.codex_submitted = false;
        self.codex_generation = null;
        self.codex_cancel_waiting = false;
        self.codex_view_hash = 0;
        // The owner can end the flow in the middle of a read/paste (including
        // a split framing marker). Keep swallowing input until a fresh Esc.
        self.parser.quarantineSecret();
        self.codex_quarantine = true;
        self.codex_return_visible = false;
        self.frame_codex_return = false;
        self.requestDraw();
    }

    fn startCodexLogin(self: *Ui) void {
        const baseline = self.connection.current().codex_login.generation;
        if (self.connection.async_actions != null) {
            // Queue admission is not the owner's acceptance: keep the panel
            // closed until the typed RPC completion arrives.
            if (self.beginAsync(.{ .codex_login = .{ .action = .start, .generation = 0 } }, .codex_login) == null) return;
            self.closeProviderPicker();
            self.beginCodexInput();
            self.codex_baseline = baseline;
            self.codex_generation = null;
            self.codex_cancel_waiting = false;
            self.codex_view_hash = 0;
            self.codex_opening = true;
            self.codex_from_launcher = if (self.remote()) |client| !client.snapshot().attached else false;
            self.codex_open = false;
            self.parser.stop_feed = true;
            self.requestDraw();
            return;
        }
        // Local foreground owner only: the synchronous callback is the owner.
        self.connection.codexLogin(.start, 0) catch {
            self.setNotice(.warning, "OpenAI Codex login unavailable");
            return;
        };
        self.closeProviderPicker();
        self.beginCodexInput();
        self.codex_baseline = baseline;
        self.codex_generation = null;
        self.codex_cancel_waiting = false;
        self.codex_view_hash = 0;
        self.codex_opening = false;
        self.codex_open = true;
        self.setNotice(.quiet, "Ready");
        self.parser.stop_feed = true;
        self.observeCodexLogin();
        self.requestDraw();
    }

    fn cancelCodexLogin(self: *Ui) void {
        self.revokeCodexInput();
        if (self.codex_submitted and self.hasAsync(.codex_login)) {
            self.codex_cancel_waiting = true;
            return;
        }
        if (self.codex_generation) |generation| {
            if (self.connection.current().codex_login.generation != generation) {
                self.closeCodexLogin();
                self.setNotice(.warning, "OpenAI Codex login changed");
                return;
            }
            if (self.connection.async_actions != null) {
                if (self.beginAsync(.{ .codex_login = .{ .action = .cancel, .generation = generation } }, .codex_login) == null) return;
                // Keep the panel bound to this generation until the RPC is
                // accepted; the completion closes it, not queue admission.
                self.parser.stop_feed = true;
                self.requestDraw();
                return;
            }
            self.connection.codexLogin(.cancel, generation) catch |err| {
                self.setNotice(.callback_hint, @errorName(err));
                return;
            };
            self.closeCodexLogin();
            self.setNotice(.quiet, "Ready");
        } else {
            // The owner has accepted start but has not published its generation.
            // Defer cancellation until we can target that exact generation.
            self.codex_cancel_waiting = true;
        }
        self.parser.stop_feed = true;
        self.requestDraw();
    }

    fn codexFailureText(failure: corecodex.Failure) []const u8 {
        return switch (failure) {
            .unavailable => "OpenAI Codex login unavailable",
            .denied => "OpenAI Codex login denied",
            .expired => "OpenAI Codex login expired",
            .busy => "OpenAI Codex login busy",
            .invalid_response => "OpenAI Codex login response invalid",
            .storage => "OpenAI Codex login could not be saved",
            .other => "OpenAI Codex login failed",
        };
    }

    fn observeCodexLogin(self: *Ui) void {
        if (!self.codex_open and !self.codex_opening) return;
        if (self.codex_opening and self.codex_from_launcher) return;
        if (self.remote()) |client| {
            const snapshot = client.snapshot();
            if (!snapshot.attached or !snapshot.available or snapshot.control_epoch != self.remote_epoch) {
                self.closeCodexLogin();
                self.setNotice(.warning, "OpenAI Codex login disconnected");
                return;
            }
        }
        if (!self.codex_open) return;
        const view = self.connection.current().codex_login;
        if (self.codex_generation == null) {
            if (view.generation == self.codex_baseline or view.status == .idle) return;
            self.codex_generation = view.generation;
        }
        if (view.generation != self.codex_generation.?) {
            if (self.codex_view_hash != 0) self.requestDraw();
            self.revokeCodexInput();
            self.codex_view_hash = 0;
            return;
        }
        if (self.codex_cancel_waiting and !self.hasAsync(.codex_login)) {
            // Consume the deferred intent exactly once. A rejected admission is
            // not retried on every poll, which would repaint the same warning.
            self.codex_cancel_waiting = false;
            self.cancelCodexLogin();
            return;
        }
        switch (view.status) {
            .idle => self.closeCodexLogin(),
            .succeeded => {
                self.closeCodexLogin();
                self.setNotice(.quiet, "Ready");
                self.publishNotice("OpenAI Codex connected");
                self.requestDraw();
            },
            .canceled => {
                self.closeCodexLogin();
                self.setNotice(.quiet, "Ready");
                self.requestDraw();
            },
            .failed => {
                self.closeCodexLogin();
                self.setNotice(.codex_failure, codexFailureText(view.failure orelse .other));
                self.requestDraw();
            },
            .pending => {
                const hash = std.hash.Wyhash.hash(view.generation, codexAuthorizationUrl(&view));
                if (hash != self.codex_view_hash) {
                    self.revokeCodexInput();
                    self.codex_view_hash = hash;
                    self.requestDraw();
                }
            },
        }
    }

    fn codexKey(self: *Ui, event_: input.Event) void {
        // The parser also tags a CR or an escape sequence behind the paste
        // terminator. Ignore the entire read tail, not just the submit key.
        if (!self.parser.pasted and (self.parser.batch_paste or self.parser.secret_batch_paste)) return;
        if (self.codex_quarantine) {
            if (event_ == .escape and !self.parser.pasted and self.codex_return_visible) {
                self.codex_quarantine = false;
                self.codex_return_visible = false;
                self.parser.secretMode(false);
            }
            return;
        }
        if ((event_ == .escape or event_ == .cancel) and !self.parser.pasted) {
            self.cancelCodexLogin();
            return;
        }
        const gen = self.codex_generation orelse return;
        if (self.codex_submitted or self.codex_cancel_waiting or self.hasAsync(.codex_login) or
            self.displayed_codex_generation != gen or (self.frame.len != 0 and self.pending_codex_generation != gen)) return;
        switch (event_) {
            .paste_start => {
                self.codex_paste_allowed = true;
                if (!self.codex_callback.failed) self.codex_callback.wipe();
            },
            .text => |v| {
                if (v.pasted and !self.codex_paste_allowed) return;
                self.codex_callback.insert(v.value);
                if (self.codex_callback.failed) self.setNotice(.callback_hint, "Invalid callback; Ctrl-U clears");
            },
            .backspace, .delete => self.codex_callback.erase(),
            .clear, .kill_start => {
                self.codex_callback.wipe();
                self.setNotice(.quiet, "Ready");
            },
            .enter => {
                // Recheck the live owner at delivery, not just the drawn generation.
                self.observeCodexLogin();
                if (self.displayed_codex_generation != gen or self.parser.pasted or self.frame.len != 0) return;
                const callback = self.codex_callback.value() orelse {
                    self.setNotice(.callback_hint, "Paste the callback URL; Ctrl-U clears");
                    return;
                };
                const action: corecodex.Action = .{ .submit = callback };
                if (self.connection.async_actions != null) {
                    if (self.beginAsync(.{ .codex_login = .{ .action = action, .generation = gen } }, .codex_login) == null) return;
                } else self.connection.codexLogin(action, gen) catch {
                    self.revokeCodexInput();
                    self.setNotice(.callback_hint, "Callback not accepted; paste again");
                    self.parser.stop_feed = true;
                    return;
                };
                self.codex_submitted = true;
                self.revokeCodexInput();
                self.parser.secretMode(true);
                self.requestDraw();
            },
            else => {},
        }
    }

    fn beginSecret(self: *Ui, provider: ?core_config.providers.Id) void {
        self.revokeResumeChoice();
        self.secret_provider = provider;
        self.secret.wipe();
        self.secret_mode = true;
        self.parser.secretMode(true);
        self.setNotice(.quiet, "Ready");
    }
    fn providerKey(self: *Ui, event_: input.Event) !void {
        if (!self.menuInputAllowed(event_, null)) return;
        switch (event_) {
            .escape, .cancel => {
                self.closeProviderPicker();
                self.setNotice(.quiet, "Ready");
            },
            .paste_start => self.provider_picker.generation +%= 1,
            .clear, .kill_start => self.provider_picker.clear(),
            .left => try self.backToCommands(.auth),
            .up, .down => self.provider_picker.move(event_ == .down, self.provider_choices.len),
            .enter => {
                if (!self.settingsIdle() or self.frame.len != 0 or self.provider_choices.len == 0 or
                    self.displayed_provider_generation != self.provider_picker.generation) return;
                self.bridge.reset() catch {
                    self.setNotice(.warning, "Setup requires a drained session bridge");
                    return;
                };
                const choice = self.provider_choices.items[@min(self.provider_picker.selected, self.provider_choices.len - 1)];
                if (choice == .provider and choice.provider == .openai_codex) {
                    self.startCodexLogin();
                    return;
                }
                self.closeProviderPicker();
                self.beginSecret(switch (choice) {
                    .current => null,
                    .provider => |id| id,
                });
            },
            else => {},
        }
    }

    fn openModelPicker(self: *Ui) void {
        self.closeModelPicker();
        self.model_epoch +%= 1;
        self.model_picker = picker_module.Picker.init(self.allocator);
        const state = self.connection.current();
        self.model_picker.?.allow_custom = state.allow_custom_models;
        self.model_picker.?.provider = state.provider;
        self.setNotice(.quiet, "Ready");
    }
    fn selectModel(self: *Ui, name: []const u8) !void {
        if (!self.settingsIdle()) return error.Busy;
        // Completed producers have joined and complete() drained every event.
        // A reset error occurs BEFORE configuration publication.
        try self.bridge.reset();
        const before = self.connection.current();
        var inherited = !std.mem.eql(u8, before.model, name);
        for (before.models) |profile| if (std.mem.eql(u8, profile.name, name)) {
            inherited = false;
            break;
        };
        if (self.connection.async_actions != null) {
            const pending = self.beginAsync(.{ .model = name }, .model) orelse return error.Busy;
            pending.inherited = inherited;
            return error.AsyncPending;
        }
        try self.connection.selectModel(name);
        self.finishModelSelection(inherited);
    }

    fn finishModelSelection(self: *Ui, inherited: bool) void {
        const state = self.connection.current();
        self.display = .{ .context = state.initial_context, .reasoning_effort = state.reasoning_effort };
        self.effort_flash = if (state.effort_levels.contains(state.reasoning_effort))
            .{ .level = state.reasoning_effort, .until_ms = self.clock_ms +| 5000 }
        else
            null;
        self.fast_step = 0;
        self.fast_next_ms = 0;
        self.mode = null;
        self.last_terminal = null;
        self.closeModelPicker();
        self.setNotice(.plain, if (inherited) "Model selected; inherited context budget" else "Model selected");
        self.requestDraw();
    }
    /// Shift+Tab is allowed while the main task runs: the owner queues the
    /// selection at the next request boundary, so the UI only lifts the
    /// task-idle requirement. Every ownership guard stays exactly as strict as
    /// before: poison, secret/paste isolation, overlays, confirmation, approval
    /// and exit authority. This is not a relaxed settingsIdle().
    fn effortBlocker(self: *const Ui) ?ForegroundNotice {
        if (self.remoteSynchronizing()) return .{ .kind = .syncing, .text = "Synchronizing session; draft kept" };
        if (self.poisoned) return .{ .kind = .warning, .text = "Cleanup unconfirmed: exit and inspect before continuing" };
        if (self.exitAuthorized()) return .{ .kind = .warning, .text = "Session is closing" };
        if (self.permission != null or self.secret_mode or self.secret_quarantine or self.model_picker != null or
            self.provider_open or self.settings_open or self.stop_open or self.codex_open or self.codex_opening or self.commandMenuVisible())
            return .{ .kind = .warning, .text = "Finish the current interaction before changing thinking level." };
        if (self.parser.pasted or self.parser.batch_paste) return .{ .kind = .warning, .text = "Finish pasting, then press Shift+Tab." };
        return null;
    }

    fn cycleEffort(self: *Ui) void {
        if (self.effortBlocker()) |reason| {
            self.setNotice(reason.kind, reason.text);
            return;
        }
        // A running task keeps its bridge, draft, body, tool rows and busy
        // state: resetting them here would interrupt the request that the new
        // selection must not touch.
        if (!self.busy) self.bridge.reset() catch {
            self.setNotice(.warning, "Thinking selection requires a drained session bridge");
            return;
        };
        const state = self.connection.current();
        if (self.connection.async_actions != null) {
            _ = self.beginAsync(.cycle_effort, .effort);
            return;
        }
        const next = if (self.connection.cycle_effort_fn) |cycle|
            cycle(self.connection.context) catch |err| {
                self.setNotice(.warning, self.describeError(err));
                return;
            }
        else blk: {
            const selected = state.effort_levels.next(state.reasoning_effort) orelse {
                self.setNotice(.capability_pending, "Thinking capabilities unknown: declare model reasoning levels in configuration");
                return;
            };
            if (selected != state.reasoning_effort) self.connection.setEffort(selected) catch |err| {
                self.setNotice(.warning, self.describeError(err));
                return;
            };
            break :blk selected;
        };
        if (next == state.reasoning_effort) {
            self.setNotice(.warning, "This model has no other supported thinking level");
            return;
        }
        self.display.setEffort(next);
        // Confirm in the transient footer, without publishing a conversation record.
        self.effort_flash = .{ .level = next, .until_ms = self.clock_ms +| 5000 };
        // While the main task runs, its own notice (pending control, warning)
        // stays untouched; the flash is the only confirmation.
        if (!self.busy and !self.persistentNotice()) self.setNotice(.quiet, "Ready");
        self.requestDraw();
    }

    fn flashingEffort(self: *const Ui) ?[]const u8 {
        const flash = self.effort_flash orelse return null;
        return if (self.clock_ms < flash.until_ms) flash.level.name() else null;
    }

    fn expireEffortFlash(self: *Ui) void {
        if (self.effort_flash) |pending| {
            if (self.clock_ms >= pending.until_ms) {
                self.effort_flash = null;
                if (!self.resize_waiting) self.requestDraw();
            }
        }
    }
    fn modelKey(self: *Ui, event_: input.Event) !void {
        if (self.normalAsyncPending() and event_ != .escape and event_ != .cancel) return;
        const picker = &self.model_picker.?;
        if (!self.menuInputAllowed(event_, MenuPasteField.of(&picker.query))) return;
        switch (event_) {
            .escape, .cancel => {
                self.closeModelPicker();
                self.setNotice(.quiet, "Ready");
            },
            .paste_start => picker.generation +%= 1,
            .text => |value| {
                if (std.mem.indexOfScalar(u8, value.value, '\n') != null) {
                    if (value.pasted) picker.query.paste_lossy = true;
                    return;
                }
                if (!try picker.insert(value.value)) {
                    if (value.pasted) picker.query.paste_lossy = true;
                    self.setNotice(.warning, "Search limit: 1024 bytes");
                }
            },
            .clear, .kill_start => picker.clear(),
            .backspace => {
                picker.query.backspace();
                picker.changed();
            },
            .delete => {
                picker.query.delete();
                picker.changed();
            },
            .left => try self.backToCommands(.model),
            .right => picker.query.right(),
            .home => picker.query.cursor = 0,
            .end => picker.query.cursor = picker.query.bytes.items.len,
            .kill_end => {
                picker.query.killEnd();
                picker.changed();
            },
            .up, .down, .enter => {
                const state = self.connection.current();
                const model_state = state;
                const choices = try picker.choicesWithProviders(self.allocator, model_state.selection_name orelse model_state.model, model_state.context_limit, model_state.models, model_state.model_disabled, model_state.model_providers);
                defer self.allocator.free(choices);
                if (event_ == .enter) {
                    if (self.frame.len != 0 or choices.len == 0 or self.displayed_model_epoch != self.model_epoch or self.displayed_model_generation != picker.generation) return;
                    const choice = choices[@min(picker.selected, choices.len - 1)];
                    if (choice.disabled) {
                        self.setNotice(.warning, "Protocol unknown; model cannot be selected");
                        return;
                    }
                    const name = try picker.selectionName(self.allocator, choice);
                    defer self.allocator.free(name);
                    if (!picker.modelShown(name)) return;
                    self.selectModel(name) catch |err| {
                        if (err != error.AsyncPending) self.setNotice(.warning, self.describeError(err));
                    };
                } else picker.move(event_ == .down, choices.len);
            },
            else => {},
        }
    }

    /// 提交当前输入并启动后台任务。忙碀或已 poisoned 时拒绝；提交不排队。
    fn submit(self: *Ui) !void {
        if (self.exitAuthorized()) return;
        if (self.blocksSubmit()) {
            self.setNotice(.operation_pending, "Operation pending; input kept");
            return;
        }
        const raw = self.editor.bytes.items;
        const typed = std.mem.trim(u8, raw, " \t\r\n");
        const start = commandStart(raw);
        const slash = !self.command_mode and std.mem.startsWith(u8, start, "/");
        if (slash or self.command_mode or std.mem.startsWith(u8, typed, "!")) {
            // Recognize visually indented slash input for privacy, not as new
            // executable syntax. Never send a rejected command as conversation.
            if (slash and !std.mem.startsWith(u8, typed, "/")) {
                self.wipeEditor();
                self.parser.stop_feed = true;
                self.setNotice(.warning, "Type the command without leading whitespace");
                return;
            }
            if (self.parser.pasted or self.parser.batch_paste or self.parser.drain != null or self.parser.escape_len != 0 or self.parser.utf8_len != 0 or
                (self.editor_pasted and !self.parser.standalone_enter))
            {
                self.setNotice(.pasted_draft, "Finish pasting, then press Enter separately");
                return;
            }
            if (self.editor.paste_lossy or (slash and !singleCommandLine(raw))) {
                if (slash and std.mem.eql(u8, slashName(start), "/cd")) {
                    self.setNotice(.warning, directoryError(error.InvalidPath)); // Keep the literal path editable.
                } else {
                    const lossy = self.editor.paste_lossy;
                    if (slash and std.mem.eql(u8, slashName(start), "/login")) self.wipeEditor(); // May contain a credential.
                    self.parser.stop_feed = true;
                    self.setNotice(.warning, if (lossy) "Incomplete command; retype it" else "Session commands are single-line");
                }
                return;
            }
        }
        var synthetic: ?[]u8 = null;
        defer if (synthetic) |value| self.allocator.free(value);
        const command = if (self.command_mode) blk: {
            synthetic = try std.fmt.allocPrint(self.allocator, "!{s}", .{self.editor.bytes.items});
            break :blk synthetic.?;
        } else typed;
        const detail: DetailKind = if (std.mem.startsWith(u8, command, "/usage")) .usage else .jobs;
        const detail_command: []const u8 = switch (detail) {
            .jobs => "/jobs",
            .usage => "/usage",
        };
        if (!self.command_mode and std.mem.startsWith(u8, command, detail_command) and
            (command.len == detail_command.len or std.ascii.isWhitespace(command[detail_command.len])))
        {
            if (self.permission != null or self.stop_open or self.jobs != null or self.secret_mode or self.secret_quarantine) return;
            if (!std.mem.eql(u8, std.mem.trim(u8, self.editor.bytes.items, " \t"), detail_command)) {
                self.setNotice(.warning, switch (detail) {
                    .usage => "Usage: /usage",
                    .jobs => "Usage: /jobs",
                });
                return;
            }
            self.recordSlash(if (detail == .usage) .usage else .jobs);
            self.openDetail(detail);
            return;
        }
        // Handle session commands before steering. enqueueDraft rejects all
        // other slash input rather than forwarding a command to the model.
        if (!self.command_mode and self.runManageText(command)) return;
        if (self.terminal_notice_pending != null) return;
        if (self.busy) {
            if (self.command_mode) {
                self.setNotice(.warning, "Commands require an idle session");
                return;
            }
            return self.enqueueDraft(.steering);
        }
        if (self.command_mode and typed.len == 0) {
            self.setNotice(.warning, "Usage: !command");
            self.wipeEditor();
            return;
        }
        const review_arg = reviewArguments(command);
        const review = review_arg != null;
        if (review_arg) |arg| if (arg.len != 0 and !std.mem.eql(u8, arg, "git")) {
            self.wipeEditor();
            self.setNotice(.warning, "Usage: /review or /review git");
            return;
        };
        if (review and !self.settingsIdle()) {
            self.setNotice(.warning, "Review requires an idle session");
            return;
        }
        // Slash commands keep their original modal/secret and stop-feed
        // boundary. Inference/local execution alone needs the display barrier.
        if (self.idle_breaks != 0 and command.len != 0 and (command[0] != '/' or review or slashToken(command, "/compact") or slashToken(command, "/retry"))) {
            if (self.deferred_submit == null) {
                self.deferred_submit = .{ .editor = self.editor, .pasted = self.editor_pasted, .command_mode = self.command_mode, .owner = self.submitOwner() };
                self.editor = .{ .allocator = self.allocator };
                self.editor_pasted = false;
                self.command_mode = false;
                self.input_history.index = null;
                self.dropHistoryDraft();
                self.requestDraw();
            }
            return;
        }
        if (review_arg) |arg| if (arg.len != 0) return self.openGitReview();
        const model_arg: ?[]const u8 = if (modelCommand(command)) std.mem.trim(u8, command["/model".len..], " \t") else null;
        if (model_arg != null and std.mem.eql(u8, model_arg.?, "--refresh")) {
            if (!self.settingsIdle()) {
                self.setNotice(.warning, "Metadata refresh requires an idle session");
                return;
            }
            self.wipeEditor();
            const refresh = self.connection.refresh_models_fn orelse {
                self.setNotice(.warning, "Metadata refresh unavailable");
                return;
            };
            self.recordSlash(.model_refresh);
            if (self.connection.async_actions != null) {
                _ = self.beginAsync(.refresh_models, .refresh);
                return;
            }
            refresh(self.connection.context) catch |err| {
                self.setNotice(.warning, self.describeError(err));
                return;
            };
            self.observeRefresh(self.connection.current().metadata_refresh);
            return;
        }
        if (std.mem.eql(u8, command, "/settings") or std.mem.startsWith(u8, command, "/settings ") or std.mem.startsWith(u8, command, "/settings\t")) {
            const no_arguments = command.len == "/settings".len;
            if (!self.settingsIdle()) self.setNotice(.warning, "Settings require an idle session") else if (!no_arguments) self.setNotice(.warning, "Usage: /settings (no arguments)") else {
                self.wipeEditor();
                self.recordSlash(.settings);
                self.openSettingsMenu();
            }
            return;
        }
        const retry = slashToken(command, "/retry");
        if (retry or slashToken(command, "/compact")) {
            const kind: session_client.TaskKind = if (retry) .retry else .compact;
            const name = if (retry) @as([]const u8, "/retry") else "/compact";
            const no_arguments = std.mem.trim(u8, command[name.len..], " \t").len == 0;
            if (!self.settingsIdle()) {
                self.setNotice(.warning, if (retry) "Retry requires an idle session" else "Compaction requires an idle session");
                return;
            }
            if (!no_arguments) {
                self.setNotice(.warning, if (retry) "Usage: /retry (no arguments)" else "Usage: /compact (no arguments)");
                return;
            }
            self.wipeEditor();
            self.recordSlash(if (retry) .retry else .compact);
            if (self.remote()) |client| {
                _ = try self.remoteStart(client, kind, "");
            } else if (self.connection.current().runtime) |runtime| {
                if (retry and !runtime.canRetry()) {
                    self.setNotice(.warning, self.describeError(error.NoRetryAvailable));
                    return;
                }
                if (!retry and runtime.messages().len == 0) {
                    self.setNotice(.warning, "No conversation to compact yet");
                    return;
                }
                self.startHistoryTask(runtime, kind) catch |err| {
                    if (err != error.QueueOwnerChanged) return err;
                    self.showQueueConflict();
                };
            } else {
                self.rejectUnconfigured(self.connection.current());
            }
            return;
        }
        if (model_arg) |name| {
            if (!self.settingsIdle()) {
                self.setNotice(.warning, "Model selection requires an idle session");
                return;
            }
            if (name.len != 0 and (!picker_module.manualName(name) or (name[0] == '-' and std.mem.indexOfScalar(u8, name, '/') == null))) {
                self.wipeEditor();
                self.setNotice(.warning, "Usage: /model [exact-id | --refresh]");
                return;
            }
            self.recordSlash(.model);
            if (name.len == 0) {
                self.wipeEditor();
                self.openModelPicker();
            } else {
                self.selectModel(name) catch |err| {
                    if (err == error.AsyncPending) return;
                    self.wipeEditor();
                    self.setNotice(.warning, self.describeError(err));
                    return;
                };
                self.wipeEditor();
            }
            return;
        }
        if (!review and std.mem.startsWith(u8, command, "/")) {
            const login_name = std.mem.eql(u8, slashName(command), "/login");
            const auth = std.mem.eql(u8, command, "/login");
            const idle = self.settingsIdle();
            if (login_name and !auth) {
                // An accidental credential is private input, not a conversation event.
                self.wipeEditor();
                self.setNotice(.login_usage, "Use /login without arguments");
            } else if (!auth) {
                self.wipeEditor();
                self.setNotice(.warning, "Unknown command; use / to list commands");
            } else if (!idle) {
                self.setNotice(.warning, "Setup requires an idle session");
            } else {
                self.wipeEditor();
                self.bridge.reset() catch {
                    self.setNotice(.warning, "Setup requires a drained session bridge");
                    return;
                };
                self.recordSlash(.login);
                if (self.connection.configure_provider_fn != null or self.connection.codex_login_fn != null) self.openProviderPicker() else if (configured(self.connection.current())) self.setNotice(.warning, "Already configured; /login does not replace this session") else self.beginSecret(null);
            }
            return;
        }
        if (self.poisoned) {
            self.setNotice(.warning, "Cleanup unconfirmed: exit and inspect before continuing");
            return;
        }

        if (!self.command_mode and typed.len == 0) return;

        const local_command = self.command_mode or command[0] == '!';
        const submitted = if (review) review_prompt else if (self.command_mode) command else self.editor.bytes.items;
        if (local_command and !self.settingsIdle()) {
            self.setNotice(.warning, "Commands require an idle session");
            return;
        }
        if (local_command and std.mem.trim(u8, command[1..], " \t\r\n").len == 0) {
            self.setNotice(.warning, "Usage: !command");
            return;
        }
        try self.submitTask(submitted, if (review) .review else if (local_command) .command else .prompt, null, if (review) .review else null);
    }

    fn submitTask(self: *Ui, submitted: []const u8, kind: session_client.TaskKind, git_generation: ?u64, accepted_review: ?AcceptedReview) !void {
        const state = self.connection.current();
        if (self.remote()) |client| {
            if (try self.remoteStartFrom(client, kind, submitted, git_generation, accepted_review)) {
                if (accepted_review) |review| review.deliver(self);
                if (git_generation != null) self.closeResumePicker() else self.wipeEditor();
            }
            return;
        }
        const runtime = state.runtime orelse {
            if (git_generation == null) self.wipeEditor();
            self.rejectUnconfigured(state);
            return;
        };

        self.startPrompt(runtime, submitted, kind) catch |err| {
            if (err != error.QueueOwnerChanged) return err;
            self.showQueueConflict();
            self.parser.stop_feed = true;
            return;
        };
        if (accepted_review) |review| review.deliver(self);
        if (git_generation != null) self.closeResumePicker() else self.wipeEditor();
    }

    /// A rejected action is distinct from the persistent owner setup state.
    fn rejectUnconfigured(self: *Ui, state: Connection.State) void {
        const setup = setupHint(state) orelse if (state.settings_notice == null) missingSetupHint(state) else null;
        self.setNotice(.failure, if (setup) |cause| cause.text() else "Session unavailable; operation not run");
        self.notice.rejected_setup = setup;
        self.notice.rejected_owner = if (state.settings_notice) |n| n.event else null;
        self.publishCurrentNotice();
    }

    // All fallible display/history preparation precedes worker launch. Queued
    // prompts pass explicit text and never borrow or clear the current draft.
    fn startPrompt(self: *Ui, runtime: *r.Runtime, value: []const u8, kind: session_client.TaskKind) !void {
        std.debug.assert(kind.takesInput());
        if (self.displayBackpressured()) return error.DisplayBackpressured;
        if (!self.queueOwnerMatches()) return error.QueueOwnerChanged;
        try self.bridge.reset();
        self.cancel.* = .{};

        const local_command = kind == .command;
        const prompt = try self.allocator.dupe(u8, value);

        // prompt 在任务启动前的错误路径中由 errdefer 释放；启动后由 self.prompt 接管。
        errdefer self.allocator.free(prompt);
        // The accepted slash action owns the visible label. Its generated
        // instruction belongs to inference, not the transcript or Up history.
        const history_entry = if (kind != .review) try self.input_history.prepare(self.allocator, prompt) else null;
        errdefer if (history_entry) |entry| @import("input_history.zig").History.discard(self.allocator, entry);

        var record = Record{ .kind = .user };
        errdefer record.deinit(self.allocator);
        if (kind != .review) {
            try record.append(self.allocator, prompt);
            try self.reserveRecord();
        }
        self.job = .{ .runtime = runtime, .cancel = self.cancel, .prompt = prompt, .kind = switch (kind) {
            inline else => |k| @field(@TypeOf(self.job.kind), @tagName(k)),
        } };
        self.attachInbox(runtime);
        errdefer self.detachInbox();
        // Ownership is announced immediately before the worker exists, so a
        // failed start releases it and never leaves the owner holding a lock.
        try self.beginTaskOwnership();
        errdefer self.endTaskOwnership();
        const future = try Io.concurrent(self.io, task.Job.run, .{&self.job});
        if (history_entry) |entry| {
            self.records.appendAssumeCapacity(record);
            self.registerRecord(self.records.items.len - 1) catch |err| {
                var removed = self.records.pop().?;
                removed.deinit(self.allocator);
                return err;
            };
            self.input_history.commit(self.allocator, entry);
        }
        self.tool_views.clear(self.allocator);
        self.task_epoch +%= 1;
        self.dropHistoryDraft();
        self.future = future;
        self.prompt = prompt;
        self.busy = true;
        self.compact_composer = false;
        self.mode = if (local_command) .executing_tool else .calling_model;
        self.last_terminal = null;
        self.setNotice(.quiet, if (local_command) "Running command" else "Running");
        if (local_command) self.parser.stop_feed = true;
        self.display.reset();
        self.clearActiveTool();
        self.clearToolCaptions();
    }

    /// Both commands operate on owned history, without a synthetic user row.
    fn startHistoryTask(self: *Ui, runtime: *r.Runtime, kind: session_client.TaskKind) !void {
        std.debug.assert(!kind.takesInput());
        self.bridge.reset() catch {
            self.setNotice(.warning, if (kind == .retry) "Retry requires a drained session bridge" else "Compaction requires a drained session bridge");
            return;
        };
        self.cancel.* = .{};
        if (!self.queueOwnerMatches()) return error.QueueOwnerChanged;
        self.job = .{ .runtime = runtime, .cancel = self.cancel, .prompt = "", .kind = if (kind == .retry) .retry else .compact };
        self.attachInbox(runtime);
        errdefer self.detachInbox();
        try self.beginTaskOwnership();
        errdefer self.endTaskOwnership();
        const future = try Io.concurrent(self.io, task.Job.run, .{&self.job});
        self.future = future;
        self.prompt = null;
        self.task_epoch +%= 1;
        self.busy = true;
        self.compact_composer = false;
        self.mode = if (kind == .retry) .calling_model else .compacting;
        self.last_terminal = null;
        self.setNotice(.quiet, if (kind == .retry) "Retrying request..." else "Compacting context...");
        self.display.reset();
        self.clearActiveTool();
        self.clearToolCaptions();
        self.closeCommandMenu();
    }

    /// Remote task submission. The backend owns the task, its jobs and its
    /// cancellation; the UI only publishes the accepted submission locally and
    /// adopts owner-reported activity. Returns false when nothing was accepted,
    /// in which case the draft and display are unchanged.
    fn remoteStart(self: *Ui, client: session_client.Client, kind: session_client.TaskKind, value: []const u8) !bool {
        return self.remoteStartFrom(client, kind, value, null, null);
    }

    fn remoteStartFrom(self: *Ui, client: session_client.Client, kind: session_client.TaskKind, value: []const u8, git_generation: ?u64, accepted_review: ?AcceptedReview) !bool {
        if (kind.takesInput() and self.displayBackpressured()) {
            self.setNotice(.warning, "Display is catching up; draft kept");
            return false;
        }
        if (!self.queueOwnerMatches()) {
            self.showQueueConflict();
            return false;
        }
        const snapshot = client.snapshot();
        if (!snapshot.available or self.remoteSnapshotSynchronizing(snapshot)) {
            if (snapshot.attached) self.setNotice(.syncing, "Synchronizing session; draft kept") else self.setNotice(.warning, "Session unavailable; exit and reconnect");
            return false;
        }
        self.bridge.reset() catch {
            self.setNotice(.warning, "Submission requires a drained session display queue");
            return false;
        };
        // Prepare display and history ownership before the backend accepts the
        // request so an accepted task cannot lose its visible user row.
        var history_entry: ?[]u8 = null;
        if (kind.takesInput() and kind != .review) history_entry = try self.input_history.prepare(self.allocator, value);
        var history_committed = false;
        defer if (!history_committed) {
            if (history_entry) |entry| @import("input_history.zig").History.discard(self.allocator, entry);
        };
        var record = Record{ .kind = .user };
        var record_moved = false;
        defer if (!record_moved) record.deinit(self.allocator);
        if (history_entry != null) {
            try record.append(self.allocator, value);
            try self.reserveRecord();
        }
        if (self.connection.async_actions != null) {
            if (self.beginAsync(.{ .submit = .{ .kind = kind, .text = value } }, .submit)) |pending| {
                pending.git_review_generation = git_generation;
                pending.accepted_review = accepted_review;
                pending.record = record;
                pending.history_entry = history_entry;
                record_moved = true;
                history_committed = true;
            }
            return false;
        }
        client.submit(self.remote_epoch, kind, value) catch |err| {
            self.setNotice(.warning, self.describeError(err));
            return false;
        };
        self.acceptRemote(kind, &record, &history_entry);
        record_moved = true;
        history_committed = true;
        return true;
    }

    fn acceptRemote(self: *Ui, kind: session_client.TaskKind, record: *Record, history_entry: *?[]u8) void {
        // Called only for an accepted receipt, with all display storage prepared
        // before queue admission. Stream delivery is held until this point.
        if (kind.takesInput() and kind != .review) {
            self.records.appendAssumeCapacity(record.*);
            record.* = .{ .kind = .user };
            if (self.registerRecord(self.records.items.len - 1)) {
                // Reservation guarantees this; never drop an accepted receipt.
            } else |_| {
                std.debug.assert(false);
            }
        }
        if (history_entry.*) |entry| {
            self.input_history.commit(self.allocator, entry);
            history_entry.* = null;
        }
        self.dropHistoryDraft();
        self.tool_views.clear(self.allocator);
        self.task_epoch +%= 1;
        self.remote_kind = kind;
        self.remote_observed_busy = false;
        self.remote_idle_ticks = 0;
        self.remote_terminal_wait = false;
        self.busy = true;
        self.compact_composer = false;
        self.mode = switch (kind) {
            .command => .executing_tool,
            .compact => .compacting,
            .retry, .prompt, .review => .calling_model,
        };
        self.last_terminal = null;
        self.setNotice(.quiet, switch (kind) {
            .command => "Running command",
            .compact => "Compacting context...",
            .retry => "Retrying request...",
            .prompt, .review => "Running",
        });
        if (kind == .command) self.parser.stop_feed = true;
        self.display.reset();
        self.clearActiveTool();
        self.clearToolCaptions();
    }

    /// Return the unsent draft parked by Up browsing to the editor without
    /// allocating: bytes, cursor and paste provenance are the ones the user
    /// left behind. The moved value is cleared from `history_draft` first so
    /// `wipeEditor`'s own cleanup cannot free it twice.
    fn restoreHistoryDraft(self: *Ui) void {
        const draft = self.history_draft orelse return;
        const pasted = self.history_draft_pasted;
        const command_mode = self.history_draft_command_mode;
        self.history_draft = null;
        self.wipeEditor();
        self.editor.deinit();
        self.editor = draft;
        self.editor_pasted = pasted;
        self.command_mode = command_mode;
        self.history_draft_pasted = false;
        self.history_draft_command_mode = false;
        self.vertical_column = null;
    }

    fn dropHistoryDraft(self: *Ui) void {
        if (self.history_draft) |*draft| {
            draft.clear();
            std.crypto.secureZero(u8, draft.bytes.allocatedSlice());
            draft.deinit();
        }
        self.history_draft = null;
        self.history_draft_pasted = false;
        self.history_draft_command_mode = false;
    }

    fn navigateInput(self: *Ui, forward: bool) !void {
        // Only the exact raw-input origin enters history. A top visual line at
        // any other column must not discard the draft or browse history.
        if (self.editor.cursor != 0) {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const cols = self.size.columns -| 1;
            const prepared = try self.prepareComposer(a, self.connection.current(), cols);
            const visible = prepared.editable_text orelse return; // A masked hint has no editable positions.
            const cursor = self.editor.displayOffset(self.editor.cursor);
            const moved = try composer_layout.moveVerticalWithFirst(a, visible, cursor, cols, cols -| text.width(prepared.decoration.plain), forward, self.vertical_column);
            const raw = self.editor.rawOffset(moved.cursor);
            if (raw == self.editor.cursor and moved.cursor != cursor) {
                // A wrapped label has no internal caret stops. Cross it rather
                // than getting stuck when the target maps back to this edge.
                if (moved.cursor > cursor) self.editor.right() else self.editor.left();
            } else self.editor.cursor = raw;
            self.vertical_column = moved.preferred_column;
            return;
        }
        self.vertical_column = null;
        const selected = self.input_history.target(forward) orelse return;
        if (selected.index == null) {
            const saved = self.history_draft;
            const pasted = self.history_draft_pasted;
            const command_mode = self.history_draft_command_mode;
            const allocator = self.editor.allocator;
            self.history_draft = null;
            self.wipeEditor();
            self.editor.deinit();
            self.editor = saved orelse .{ .allocator = allocator };
            self.editor_pasted = pasted;
            self.command_mode = command_mode;
            self.history_draft_pasted = false;
            self.history_draft_command_mode = false;
            return;
        }
        // Allocate a replacement before moving either owner; OOM preserves the
        // selected entry, draft, original cursor and paste provenance.
        var replacement: input.Editor = .{ .allocator = self.editor.allocator };
        errdefer replacement.deinit();
        const selected_command = selected.text.len != 0 and selected.text[0] == '!';
        if (!try replacement.insert(if (selected_command) selected.text[1..] else selected.text)) return error.InputLimit;
        replacement.cursor = 0; // Repeated history keys still satisfy the rule.
        if (self.input_history.index == null) {
            self.dropHistoryDraft();
            self.history_draft = self.editor;
            self.history_draft_pasted = self.editor_pasted;
            self.history_draft_command_mode = self.command_mode;
        } else {
            self.editor.clear();
            std.crypto.secureZero(u8, self.editor.bytes.allocatedSlice());
            self.editor.deinit();
        }
        self.editor = replacement;
        self.editor_revision +%= 1;
        self.input_history.index = selected.index;
        self.editor_pasted = false;
        self.command_mode = selected_command;
    }

    fn detachInbox(self: *Ui) void {
        if (self.attached_runtime) |runtime| runtime.inbox = null;
        self.attached_runtime = null;
    }

    fn attachInbox(self: *Ui, runtime: *r.Runtime) void {
        self.queue_owner = .{ .runtime = runtime, .session = self.connection.current().session_id };
        runtime.inbox = &self.inbox;
        self.attached_runtime = runtime;
    }

    fn showQueueConflict(self: *Ui) void {
        self.setNotice(.queue_conflict, "Queue belongs to another session; Ctrl-C to confirm clearing it");
    }

    fn queueOwnerMatches(self: *Ui) bool {
        if (self.remote()) |client| {
            // The backend owns the queue; a takeover must have replaced this
            // frontend before any new send is accepted.
            return client.snapshot().control_epoch == self.remote_epoch;
        }
        const snapshot = self.inbox.snapshot();
        if (snapshot.steering + snapshot.follow_up == 0 and !snapshot.active) return true;
        const owner = self.queue_owner orelse return false;
        const state = self.connection.current();
        return state.runtime == owner.runtime and std.meta.eql(state.session_id, owner.session);
    }

    fn enqueueDraft(self: *Ui, kind: inbox_module.Kind) !void {
        if (self.command_mode) {
            self.setNotice(.warning, "Commands require an idle session");
            return;
        }
        const value = std.mem.trim(u8, self.editor.bytes.items, " \t\r\n");
        if (value.len == 0) return;
        if (std.mem.startsWith(u8, commandStart(value), "/") or value[0] == '!') {
            self.setNotice(.warning, "Only ordinary conversation text can be queued");
            self.publishCurrentNotice();
            return;
        }
        if (self.poisoned or self.stop_open or !self.queueOwnerMatches()) {
            self.setNotice(.warning, "Queue unavailable for this task/session");
            return;
        }
        if (kind == .steering and switch (self.taskKind()) {
            .command, .compact => true,
            .prompt, .review, .retry => false,
        }) {
            self.setNotice(.warning, "Local commands/compaction accept Alt-Enter FollowUp only");
            return;
        }
        if (self.remote()) |client| {
            // Delivery, pause and terminal state stay owned by the backend; a
            // failed enqueue keeps the draft so the user can retry.
            if (self.connection.async_actions != null) {
                _ = self.beginAsync(.{ .enqueue = .{ .kind = kind, .text = self.editor.bytes.items } }, .enqueue);
                return;
            }
            client.enqueue(self.remote_epoch, kind, self.editor.bytes.items) catch |err| {
                self.setNotice(.warning, self.describeError(err));
                return;
            };
            self.wipeEditor();
            self.parser.stop_feed = true;
            self.enqueueSucceeded();
            return;
        }
        if (self.attached_runtime == null) {
            self.setNotice(.warning, "Queue unavailable for this task/session");
            return;
        }
        _ = self.inbox.enqueue(self.allocator, kind, self.editor.bytes.items) catch |err| {
            self.setNotice(.warning, self.describeError(err));
            return;
        };
        self.wipeEditor();
        self.parser.stop_feed = true;
        self.enqueueSucceeded();
    }

    fn dispatchNext(self: *Ui) !void {
        // The backend dispatches its own queue; the UI never launches a remote job.
        if (self.remote() != null) return;
        if (self.terminal_notice_pending != null or self.busy or self.future != null or self.exitAuthorized() or self.poisoned or self.stop_open or
            self.secret_mode or self.secret_quarantine or self.settings_open or self.provider_open or self.model_picker != null) return;
        if (self.clock_ms < self.queue_retry_at_ms) return;
        if (!self.queueOwnerMatches()) return;
        const lease = self.inbox.claimNext() orelse {
            self.queue_retry_at_ms = 0;
            self.queue_retry_delay_ms = queue_retry_initial_ms;
            return;
        };
        const runtime = self.connection.current().runtime orelse {
            self.inbox.restore(lease);
            return;
        };
        self.startPrompt(runtime, lease.text, .prompt) catch {
            self.inbox.restore(lease);
            self.queue_retry_at_ms = self.clock_ms +| self.queue_retry_delay_ms;
            self.queue_retry_delay_ms = @min(self.queue_retry_delay_ms * 2, queue_retry_max_ms);
            self.setNotice(.warning, "Queued launch failed; message kept");
            self.requestDraw();
            return;
        };
        if (self.inbox.commit(lease)) |value| {
            var entry = value;
            entry.deinit();
            self.queue_retry_at_ms = 0;
            self.queue_retry_delay_ms = queue_retry_initial_ms;
        }
        self.requestDraw();
    }

    fn stopIdentity(self: *Ui) StopIdentity {
        const state = self.connection.current();
        return .{ .runtime = state.runtime, .session = state.session_id, .task_epoch = self.task_epoch, .revision = self.queueSnapshot().revision, .busy = self.busy, .remote_epoch = self.remote_epoch };
    }

    fn invalidateStop(self: *Ui) void {
        self.stop_generation +%= 1;
        self.displayed_stop = null;
        self.frame_stop = null;
        self.requestDraw();
    }

    fn refreshStop(self: *Ui) void {
        const revision = self.queueSnapshot().revision;
        if (self.queue_revision != revision) {
            self.queue_revision = revision;
            self.requestDraw();
        }
        if (!self.stop_open) return;
        const identity = self.stopIdentity();
        if (self.remote() != null) {
            if (self.stop_identity) |old| {
                if (old.remote_epoch != identity.remote_epoch or !std.meta.eql(old.session, identity.session)) {
                    // The owner behind this modal was replaced. Close against the
                    // old identity (its epoch no longer matches, so no release is
                    // sent) instead of rebinding Esc to the new session.
                    self.closeStop();
                    return;
                }
            }
        }
        if (!std.meta.eql(self.stop_identity, @as(?StopIdentity, identity))) {
            self.stop_identity = identity;
            self.stop_danger = false;
            self.invalidateStop();
        }
    }

    fn closeStop(self: *Ui) void {
        // Release only the owner this modal was opened against. A takeover or
        // session switch since then owns a different barrier and must not be
        // unbound by a late close; busy/revision changes never block release.
        const was_open = self.stop_open;
        const identity = self.stop_identity;
        if (self.remote()) |client| {
            if (was_open and identity != null) {
                const current = client.snapshot();
                if (identity.?.remote_epoch == current.control_epoch and std.meta.eql(identity.?.session, current.session_id)) {
                    if (self.connection.async_actions != null) {
                        _ = self.beginAsync(.{ .confirming = false }, .release_stop);
                    } else client.setConfirming(identity.?.remote_epoch, false) catch {
                        // The modal is already gone, so stop gating on it; the
                        // owner clears the barrier on detach/EOF instead.
                        self.setNotice(.failure, "Stop dismissed; remote confirmation barrier not released until disconnect");
                        self.publishCurrentNotice();
                    };
                }
            }
        } else self.inbox.pauseClaims(false);
        self.stop_open = false;
        self.stop_instance +%= 1;
        self.stop_danger = false;
        self.stop_identity = null;
        self.invalidateStop();
        self.parser.stop_feed = true;
    }

    fn stopKey(self: *Ui, event_: input.Event) void {
        self.refreshStop();
        if (!self.stop_open) return;
        switch (event_) {
            .escape => self.closeStop(),
            .left, .right, .up, .down, .tab => {
                self.stop_danger = switch (event_) {
                    .right, .down => true,
                    .left, .up => false,
                    else => !self.stop_danger,
                };
                self.invalidateStop();
                self.parser.stop_feed = true;
            },
            .enter => {
                if (self.displayed_stop != self.stop_generation or self.parser.pasted or
                    self.parser.utf8_len != 0 or self.parser.escape_len != 0)
                {
                    // A held Enter started before ACK cannot become a later
                    // dangerous authorization merely because output caught up.
                    self.stop_danger = false;
                    self.invalidateStop();
                    self.parser.stop_feed = true;
                    return;
                }
                if (!self.stop_danger) return self.closeStop();
                const identity = self.stop_identity orelse return;
                if (!std.meta.eql(identity, self.stopIdentity())) {
                    self.refreshStop();
                    return;
                }
                if (self.remote()) |client| {
                    if (self.connection.async_actions != null) {
                        _ = self.beginAsync(.{ .cancel_clear = identity.revision }, .cancel_clear);
                        self.displayed_stop = null;
                        return;
                    }
                    client.cancelClear(self.remote_epoch, identity.revision) catch |err| {
                        self.setNotice(.warning, self.describeError(err));
                        self.closeStop();
                        return;
                    };
                } else if (!self.inbox.cancelClear(identity.revision, self.cancel)) {
                    self.refreshStop();
                    return;
                }
                self.captureCancel(null);
                self.clearPermission();
                // The owner clears its own barrier on a successful cancel/clear.
                self.stop_open = false;
                self.stop_identity = null;
                self.invalidateStop();
                self.parser.stop_feed = true;
                self.setNotice(.hint, "Stop requested; queue cleared; draft kept");
            },
            .paste_start => {
                self.stop_danger = false;
                self.invalidateStop();
                // Consume the paste through its terminator; batch_paste keeps
                // its tail quarantined without stranding Parser.pasted=true.
            },
            .cancel => {
                self.stop_danger = false;
                self.invalidateStop();
                self.parser.stop_feed = true;
            },
            else => {},
        }
    }

    fn openStop(self: *Ui) void {
        const snapshot = self.queueSnapshot();
        if (!self.busy and snapshot.steering + snapshot.follow_up == 0) return;
        if (self.remote()) |client| {
            // The owner gates new launches behind its own confirming flag and
            // adopts a fresh snapshot on success, so request the barrier before
            // the modal claims anything and authorize against the adopted queue
            // revision. A rejected request must never open a fake-safe modal.
            if (self.connection.async_actions != null) {
                _ = self.beginAsync(.{ .confirming = true }, .open_stop);
                return;
            }
            client.setConfirming(self.remote_epoch, true) catch |err| {
                self.setNotice(.warning, self.describeError(err));
                self.requestDraw();
                self.parser.stop_feed = true;
                return;
            };
        } else self.inbox.pauseClaims(true);
        self.activateStop();
    }

    fn escapeQueue(self: *Ui) !void {
        self.parser.stop_feed = true;
        if (self.editor.bytes.items.len != 0) {
            self.setNotice(.warning, "Draft kept; clear it before withdrawing a pending message");
            return;
        }
        if (self.withdrawn_draft) |bytes| {
            self.withdrawn_draft = null;
            self.adoptWithdrawn(bytes);
            return;
        }
        const snapshot = self.queueSnapshot();
        if (snapshot.newest_id) |id| {
            if (self.remote()) |client| {
                if (self.connection.async_actions != null) {
                    _ = self.beginAsync(.{ .withdraw = id }, .withdraw);
                    return;
                }
                const withdrawn = client.withdraw(self.allocator, self.remote_epoch, id) catch |err| {
                    self.setNotice(.warning, self.describeError(err));
                    return;
                };
                const draft = withdrawn orelse {
                    self.setNotice(.warning, "Message already consumed; nothing withdrawn");
                    return;
                };
                defer self.allocator.free(draft);
                if (!(try self.editor.insert(draft))) {
                    self.setNotice(.warning, "Could not withdraw into the draft; pending message kept");
                    return;
                }
                self.editor_pasted = false;
                self.input_history.index = null;
                self.publishNotice("Pending message withdrawn as plain draft");
                return;
            }
            self.editor.bytes.ensureTotalCapacity(self.editor.allocator, snapshot.newest_bytes) catch |err| {
                self.setNotice(.warning, self.describeError(err));
                return;
            };
            if (self.inbox.withdraw(id)) |value| {
                var entry = value;
                defer entry.deinit();
                self.editor.bytes.appendSliceAssumeCapacity(entry.text);
                self.editor.cursor = entry.text.len;
                self.editor_pasted = false;
                self.input_history.index = null;
                self.publishNotice("Pending message withdrawn as plain draft");
            } else self.setNotice(.warning, "Message already consumed; nothing withdrawn");
            return;
        }
        if (self.busy) self.requestCancel();
    }

    fn captureCancel(self: *Ui, ticket: ?u64) void {
        if (self.active_tool == null) self.tool_views.captureCancel(self.allocator, ticket);
    }

    fn requestCancel(self: *Ui) void {
        if (self.remote()) |client| {
            // Only the current task is canceled; the attached session, its
            // queue ownership and this connection stay alive.
            if (self.connection.async_actions != null) {
                if (!self.hasAsync(.cancel)) _ = self.beginAsync(.cancel, .cancel);
                return;
            }
            client.cancel(self.remote_epoch) catch |err| {
                self.setNotice(.warning, self.describeError(err));
                return;
            };
            self.captureCancel(null);
            self.setNotice(.hint, canceling_notice);
            self.clearPermission();
            self.parser.stop_feed = true;
            return;
        }
        self.captureCancel(null);
        self.cancel.cancel();
        self.setNotice(.hint, canceling_notice);
        self.clearPermission();
    }

    fn wipeEditor(self: *Ui) void {
        self.clearDirectoryMenu();
        if (!self.parser.secret) self.parser.abandonPaste();
        self.editor_revision +%= 1;
        self.dropHistoryDraft();
        self.vertical_column = null;
        self.input_history.index = null;
        // clear 在 Debug 模式会 poison 原 items；最后再擦除，确保整个保留缓冲区为零。
        self.editor.clear();
        self.editor_pasted = false;
        self.command_mode = false;
        std.crypto.secureZero(u8, self.editor.bytes.allocatedSlice());
    }

    fn beginCommandMode(self: *Ui) void {
        self.command_mode = true;
        self.editor_revision +%= 1;
        self.input_history.index = null;
        self.dropHistoryDraft();
        self.closeCommandMenu();
        self.requestDraw();
    }

    fn endSecret(self: *Ui) void {
        self.secret_quarantine = self.parser.secret_paste;
        self.secret.wipe();
        self.secret_mode = false;
        self.secret_provider = null;
        self.parser.secretMode(false);
    }

    fn secretKey(self: *Ui, event_: input.Event) !void {
        if (self.hasAsync(.configure) and event_ != .escape and event_ != .cancel) return;
        switch (event_) {
            .text => |v| {
                self.secret.insert(v.value);
                if (self.secret.failed) self.setNotice(.secret_hint, key_rejected_hint) else if (self.notice.kind == .secret_empty) self.setNotice(.quiet, "Ready");
            },
            .paste_start => self.parser.secret_paste = true,
            .backspace, .delete => self.secret.erase(),
            .clear, .kill_start => {
                self.secret.wipe();
                self.setNotice(.quiet, "Ready");
            },
            .escape, .left => {
                // Navigation must not be smuggled behind a paste in the same
                // read. Mode changes wipe scratch and discard remaining bytes.
                if (self.parser.secret_batch_paste) return;
                const previous = self.secret_provider;
                self.endSecret();
                self.secret_quarantine = false;
                self.setNotice(.quiet, "Ready");
                if (event_ == .left) {
                    if (self.connection.configure_provider_fn != null) {
                        self.openProviderPicker();
                        for (self.provider_choices.items[0..self.provider_choices.len], 0..) |choice, index| {
                            if (choice == .provider and previous == choice.provider) self.provider_picker.selected = index;
                        }
                    } else try self.backToCommands(.auth);
                }
            },
            .cancel => {
                self.endSecret();
                self.setNotice(.quiet, "Setup canceled");
            },
            .enter => {
                const key_bytes = self.secret.value() orelse {
                    if (self.secret.failed) self.setNotice(.secret_hint, key_rejected_hint) else self.setNotice(.secret_empty, key_empty_hint);
                    return;
                };
                const named = self.secret_provider != null;
                if (self.connection.async_actions != null) {
                    if (self.beginAsync(.{ .configure = .{ .provider = self.secret_provider, .key = key_bytes } }, .configure) != null) self.secret.wipe();
                    return;
                }
                const saved = if (self.secret_provider) |id| self.connection.configureProvider(id, key_bytes) else self.connection.configure(key_bytes);
                saved catch |err| {
                    self.endSecret();
                    self.credentialFailure(err);
                    self.publishCurrentNotice();
                    return;
                };
                self.endSecret();
                // A fresh Enter authorizes the completed paste, not its read tail.
                // endSecret still wipes parser scratch and sets stop_feed.
                self.secret_quarantine = false;
                self.wipeEditor();
                self.display.context = self.connection.current().initial_context;
                self.publishNotice(if (named) "Key saved locally; use /model to select or activate it" else "Saved locally; send a message to connect");
            },
            else => {},
        }
    }

    fn selectPermission(self: *Ui, choice: ApprovalChoice) void {
        const permission = if (self.permission) |*value| value else return;
        const selected: ApprovalChoice = if (permission.clipped and choice == .allow_once) .deny else choice;
        if (permission.choice == selected) return;
        permission.choice = selected;
        // Selection is authority-bearing UI. Never let an ACK for the previous
        // choice authorize Enter after a rapid arrow or a partial frame.
        self.displayed_permission = null;
        self.displayed_permission_choice = null;
        self.requestDraw();
    }

    fn decidePermission(self: *Ui, decision: r.Decision, require_choice_ack: bool) void {
        const permission = self.permission orelse return;
        if (require_choice_ack and (self.displayed_permission != permission.id or self.displayed_permission_choice != permission.choice)) return;
        if (decision != .deny and (permission.clipped or !self.approvalFits())) {
            self.setNotice(.approval_hint, "Preview unavailable: deny and request a smaller operation");
            return;
        }
        if (self.remote()) |client| {
            if (decision != .deny and !client.snapshot().available) {
                self.displayed_permission = null;
                self.displayed_permission_choice = null;
                self.setNotice(.warning, "Session display is resynchronizing; approval not sent");
                return;
            }
            // The decision is bound to the epoch that displayed the request; the
            // backend rejects approvals from a replaced controller.
            if (self.connection.async_actions != null) {
                _ = self.beginAsync(.{ .approve = .{ .id = permission.id, .decision = decision } }, .approve);
                self.displayed_permission = null;
                self.displayed_permission_choice = null;
                return;
            }
            client.approve(permission.epoch, permission.id, decision) catch |err| {
                self.setNotice(.warning, self.describeError(err));
                self.clearPermission();
                self.parser.stop_feed = true;
                return;
            };
            self.settlePermissionDelivery(permission.id, permission.epoch);
        } else if (self.bridge.decide(permission.id, decision)) {
            self.settlePermissionDelivery(permission.id, permission.epoch);
        } else self.setNotice(.warning, "Permission expired");
        self.clearPermission();
        self.parser.stop_feed = true;
    }

    /// Modal approval selector. It never writes bytes into the ordinary
    /// composer: arrows choose, Enter confirms, and Escape safely denies.
    fn permissionKey(self: *Ui, event_: input.Event) void {
        // Paste may move the current choice to Deny, never decide. Ignore
        // its entire read (including bytes following the closing delimiter).
        if (event_ == .paste_start) return self.selectPermission(.deny);
        if (self.parser.pasted or self.parser.batch_paste) return;
        switch (event_) {
            .text => |value| {
                self.selectPermission(.deny);
                if (!value.pasted) self.setNotice(.approval_hint, "Approval is modal: use arrows and Enter; Esc denies");
            },
            .left, .up => self.selectPermission(.allow_once),
            .right, .down => self.selectPermission(.deny),
            .tab => self.selectPermission(if (self.permission.?.choice == .deny) .allow_once else .deny),
            .enter => self.decidePermission(if (self.permission.?.choice == .allow_once) .allow_once else .deny, true),
            .escape => self.decidePermission(.deny, false),
            // Two is the compact preview's minimum visible page after its hint;
            // conservative overlap prevents skipping lines.
            .page_up => {
                self.permission_scroll -|= @max(1, @min(2, self.size.rows -| 7));
                self.displayed_permission = null;
                self.displayed_permission_choice = null;
                self.frame_permission = null;
                self.frame_permission_choice = null;
            },
            .page_down => {
                self.permission_scroll +|= @max(1, @min(2, self.size.rows -| 7));
                self.displayed_permission = null;
                self.displayed_permission_choice = null;
                self.frame_permission = null;
                self.frame_permission_choice = null;
            },
            .home => {
                self.permission_scroll = 0;
                self.displayed_permission = null;
                self.displayed_permission_choice = null;
                self.frame_permission = null;
                self.frame_permission_choice = null;
            },
            .end => {
                self.permission_scroll = std.math.maxInt(usize);
                self.displayed_permission = null;
                self.displayed_permission_choice = null;
                self.frame_permission = null;
                self.frame_permission_choice = null;
            },
            else => {},
        }
    }

    fn consumeCpr(ctx: *anyopaque, sequence: []const u8) bool {
        const self: *Ui = @ptrCast(@alignCast(ctx));
        return self.terminal.consumeLateCpr(self.io, sequence);
    }

    fn feedInput(self: *Ui, bytes: []const u8) !void {
        defer if (!self.parser.pasted) {
            // Stop folding at the terminator, but a split tail scalar still
            // belongs to this particular editor, not a replacement draft.
            if (self.parser.utf8_len != 0 and self.parser.utf8_batch_paste)
                self.editor.paste = null
            else
                self.editor.endPaste();
        };
        // Even an escape prefix or paste marker that emits no key breaks the chord.
        if (!std.mem.eql(u8, bytes, "\x04")) self.clearDisconnect();
        if (!std.mem.eql(u8, bytes, "\r")) self.deferred_resume = null;
        const was_pasting = self.parser.pasted;
        try self.parser.feed(bytes, .{ .context = self, .emit_fn = key, .consume_cpr_fn = consumeCpr });
        // A split terminator can finish after the last text frame was ACKed.
        // Framing emits no editing key, so explicitly wake the revealed menu.
        if (was_pasting and !self.parser.pasted and std.mem.startsWith(u8, self.editor.bytes.items, "/")) {
            self.refreshCommandMenu();
            if (self.commandMenuVisible() or self.directoryEditing()) self.requestDraw();
        }
    }

    // Alias only at a slash-menu input owner, never in the terminal parser:
    // approval, private input, queue withdrawal and plain editing own distinct keys.
    fn menuKeyEvent(self: *Ui, event_: input.Event) input.Event {
        if (event_ != .quit) return event_;
        // Unlike standalone Esc, Ctrl-D can have a suffix in the same read.
        // Do not let that suffix confirm a parent choice or quit the composer.
        self.parser.stop_feed = true;
        return .escape;
    }

    /// 键盘事件回调（由 input.Parser 调用）。审批可见时优先处理审批按键；粘贴内容永远不能用于批准。
    fn key(ctx: *anyopaque, raw_event: input.Event) !void {
        const self: *Ui = @ptrCast(@alignCast(ctx));
        var event_ = raw_event;
        if (event_ != .quit) self.clearDisconnect();
        if (event_ != .enter) self.deferred_resume = null;
        if (event_ == .paste_start) self.editor.endPaste();
        if (self.exitAuthorized()) return;
        if (self.parser.edits_only) {
            if (!self.composerMounted() or self.resume_picker != null or self.codex_quarantine or self.codex_open or self.codex_opening) return;
            // Apply plain edits, never a menu choice, submission or shortcut.
            switch (event_) {
                .paste_start, .text, .invalid_input, .backspace, .delete, .left, .right, .cursor_left, .cursor_right, .word_left, .word_right, .home, .end, .clear, .kill_start, .kill_end, .kill_word => {},
                else => return,
            }
        }
        if (self.codex_quarantine or self.codex_open or self.codex_opening) {
            // Private typing changes no pixels; do not repaint (or disrupt
            // native terminal selection) for every byte of the callback.
            const prior_notice = self.notice.event;
            const was_quarantined = self.codex_quarantine;
            self.codexKey(event_);
            if (prior_notice != self.notice.event or was_quarantined != self.codex_quarantine) self.requestDraw();
            return;
        }
        // Keyboard input must reach the next fresh draw without waiting for the
        // ordinary cadence; it still never interrupts an already-started frame.
        self.urgent_draw = true;
        self.requestDraw();
        if (event_ != .up and event_ != .down and event_ != .page_up and event_ != .page_down) self.vertical_column = null;
        if ((event_ == .enter or event_ == .follow_up) and (self.parser.pasted or self.parser.batch_paste)) return;
        if (self.secret_mode) {
            try self.secretKey(event_);
            return;
        }
        if (self.secret_quarantine) {
            switch (event_) {
                .escape, .clear, .kill_start => {
                    self.secret_quarantine = false;
                    self.parser.secretMode(false);
                },
                else => {},
            }
            return;
        }

        // Bracketed paste owns its whole terminal read. Only data and its
        // framing may pass; same-read suffixes must never become UI shortcuts.
        if (self.parser.pasted or self.parser.batch_paste) switch (event_) {
            .paste_start, .text, .invalid_input => {},
            else => return,
        };
        if (event_ == .escape and self.hasAsync(.open_stop) and !self.stop_open) {
            _ = self.beginAsync(.{ .confirming = false }, .release_stop);
            return;
        }
        if (self.stop_open) {
            self.stopKey(event_);
            return;
        }
        if (self.jobs != null and self.permission == null) return self.jobsKey(event_);
        if (self.jobs_displaced) return;
        if ((event_ == .escape or event_ == .quit) and self.resume_pending != null and self.permission == null and !self.parser.pasted and !self.parser.batch_paste) {
            self.clearResumePending();
            self.parser.stop_feed = true;
            self.setNotice(.quiet, "Ready");
            return;
        }
        if (self.resume_picker != null and self.permission == null and !self.stop_open) return self.resumeKey(self.menuKeyEvent(event_));
        const unowned_paste = self.parser.batch_paste and self.editor.terminal_paste_id != self.parser.paste_id;
        if (event_ == .cancel and (self.busy or self.queueSnapshot().newest_id != null)) {
            if (unowned_paste) return;
            self.openStop();
            return;
        }
        if (self.permission != null) {
            self.permissionKey(event_);
            return;
        }
        if (event_ == .escape and (self.busy or self.queueSnapshot().newest_id != null)) {
            try self.escapeQueue();
            return;
        }
        if (self.command_mode and self.settingsIdle() and !self.stop_open and !self.settings_open and !self.provider_open and self.model_picker == null and self.resume_picker == null) {
            if (event_ == .escape or ((event_ == .backspace or event_ == .delete) and self.editor.bytes.items.len == 0)) {
                self.wipeEditor();
                self.setNotice(.quiet, "Ready");
                self.parser.stop_feed = true;
                self.requestDraw();
                return;
            }
        }
        if (self.settings_open and self.permission == null) return self.settingsKey(self.menuKeyEvent(event_));
        if (self.provider_open and self.permission == null) return self.providerKey(self.menuKeyEvent(event_));
        if (self.model_picker != null and self.permission == null) return self.modelKey(self.menuKeyEvent(event_));
        // The opening marker must have reached this particular draft. Includes
        // a modal's terminator-read suffix (whose events need not say pasted).
        if (event_ != .paste_start and unowned_paste) {
            if (self.parser.pasted) self.parser.abandonPaste();
            return;
        }
        self.refreshCommandMenu();
        switch (event_) {
            .enter, .tab, .up, .down, .escape, .quit => try self.refreshDirectoryMenu(),
            else => {},
        }
        if (event_ == .quit) {
            if (self.commandMenuVisible()) {
                event_ = self.menuKeyEvent(event_);
            } else {
                if (self.editor.bytes.items.len == 0) return self.quitEmptyComposer();
                if (self.editor.cursor == self.editor.bytes.items.len) return;
                event_ = .delete; // Reuse normal editing, including draft revision and menu invalidation.
            }
        }
        const before_edit_len = self.editor.bytes.items.len;
        const browse_unseen = self.directory_browse_revision == self.editor_revision;
        switch (event_) {
            .text, .backspace, .delete, .clear, .kill_start, .kill_end, .kill_word => self.editor_revision +%= 1,
            else => {},
        }
        switch (event_) {
            .backspace, .delete, .clear, .kill_start, .kill_end, .kill_word => {
                self.input_history.index = null;
                self.dropHistoryDraft();
            },
            else => {},
        }
        // Edits/cursor changes revoke old authority even if candidates stay equal.
        switch (event_) {
            .text, .paste_start, .backspace, .delete, .left, .right, .cursor_left, .cursor_right, .word_left, .word_right, .home, .end, .clear, .kill_start, .kill_end, .kill_word => {
                self.clearDirectoryMenu();
                self.command_menu.changed();
            },
            else => {},
        }
        // The slash menu is non-modal: it only captures navigation keys while it
        // is visible and the session is idle. Every other key still edits text.
        if (self.commandMenuVisible() and self.permission == null) {
            switch (event_) {
                .up, .down => {
                    const count = if (self.directory_menu) |*menu| blk: {
                        menu.moved = true;
                        break :blk menu.items.len;
                    } else self.command_matches.len;
                    self.command_menu.move(event_ == .down, count);
                    return;
                },
                .escape => {
                    self.command_menu.dismiss();
                    self.requestDraw();
                    return;
                },
                .enter => {
                    if (self.directory_menu != null) return self.chooseDirectory(false);
                    const chosen = self.command_menu.choice(self.command_matches).?;
                    // A literal command (typed or completed from an ACKed choice)
                    // keeps the fast input path, not unseen candidate acceptance.
                    if (std.mem.eql(u8, self.editor.bytes.items, command_menu_module.info(chosen).value)) {
                        try self.submit();
                    } else try self.acceptCommandMenu();
                    self.refreshCommandMenu();
                    return;
                },
                .tab => {
                    if (self.directory_menu != null) return self.chooseDirectory(true);
                    self.editor_revision +%= 1;
                    return self.completeCommandMenu();
                },
                .page_up, .page_down, .cycle_effort, .toggle_reasoning => return,
                else => {},
            }
        }
        switch (event_) {
            .paste_start => {
                self.editor.terminal_paste_id = self.parser.paste_id;
                if (!self.command_mode) self.editor.beginPaste();
                self.editor_pasted = true;
            },
            .invalid_input => self.editor.paste_lossy = true,
            .text => |v| {
                const pasted = v.pasted or self.parser.batch_paste;
                if (!pasted and !self.parser.edits_only and !self.command_mode and self.editor.bytes.items.len == 0 and self.editor.cursor == 0 and
                    self.settingsIdle() and v.value.len == 1 and v.value[0] == '!')
                {
                    self.beginCommandMode();
                    return;
                }
                _ = if (v.pasted and !self.command_mode) try self.editor.insertPasted(v.value) else try self.editor.insert(v.value);
                self.input_history.index = null;
                self.dropHistoryDraft();
                self.editor_pasted = self.editor_pasted or pasted;
            },
            .tab => {
                if ((self.directory_menu != null or self.directory_oom_revision == self.editor_revision) and self.directoryEditing() and self.command_menu.state == .open) return;
                const state = self.connection.current();
                const accept = if (self.displayed_suggestion) |shown| shown.status == .ready and !self.parser.batch_paste and
                    std.meta.eql(self.displayed_suggestion, self.suggestionFrame(state)) else false;
                self.editor_revision +%= 1;
                if (self.command_menu.state == .completed and self.command_matches.len != 0) return;
                _ = try self.editor.insert(if (accept) state.suggestion.text.slice() else "    ");
                if (accept and commandSuggestion(state.suggestion.text.slice())) self.parser.edits_only = true;
                self.input_history.index = null;
                self.dropHistoryDraft();
                self.command_menu.changed();
            },
            .enter => {
                if (self.idleEnter()) {
                    // Saturation bounds memory/work even with an unresponsive TTY.
                    self.idle_breaks +|= 1;
                    self.wipeEditor();
                } else try self.submit();
            },
            .follow_up => {
                if (self.busy) try self.enqueueDraft(.follow_up) else try self.submit();
            },
            // Active tasks/queues were handled above; idle modal handlers get
            // first refusal. Ordinary idle Ctrl-C must not erase the composer.
            .cancel => {},
            .quit => unreachable,
            .toggle_reasoning => self.show_reasoning = !self.show_reasoning,
            .cycle_effort => self.cycleEffort(),
            .escape => {},
            .up, .down => try self.navigateInput(event_ == .down),
            .page_up, .page_down => self.pageTasks(event_ == .page_down),
            .backspace => self.editor.backspace(),
            .delete => self.editor.delete(),
            .left, .cursor_left => self.editor.left(),
            .right, .cursor_right => self.editor.right(),
            .word_left => self.editor.wordLeft(),
            .word_right => self.editor.wordRight(),
            .home => self.editor.cursor = 0,
            .end => self.editor.cursor = self.editor.bytes.items.len,
            .clear => self.editor.clear(),
            .kill_start => self.editor.killStart(),
            .kill_end => self.editor.killEnd(),
            .kill_word => self.editor.killWord(),
        }
        switch (event_) {
            .backspace, .delete, .clear, .kill_start, .kill_end, .kill_word => {
                // A no-op deletion still revokes old frames, but cannot turn
                // the unseen post-Tab path into an explicitly edited command.
                if (browse_unseen and self.editor.bytes.items.len == before_edit_len) self.directory_browse_revision = self.editor_revision;
                if (self.editor.bytes.items.len == 0) {
                    self.editor_pasted = false;
                    self.editor.paste_lossy = false;
                }
            },
            else => {},
        }
        // Any editor mutation re-evaluates the slash menu; a changed token clears
        // an earlier Esc dismissal so suggestions reappear while typing.
        self.refreshCommandMenu();
    }

    fn observeRefresh(self: *Ui, refresh: @import("../core/metadata_refresh.zig").Event) void {
        if (!refresh.newer(self.observed_refresh)) return;
        // Admission supersedes prior command usage, not a newer approval or
        // private-input owner. A failed refresh RPC has no such generation.
        if (refresh.origin == .manual and refresh.generation != self.observed_refresh.generation and self.notice.kind == .login_usage)
            self.setNotice(.quiet, "Ready");
        if (refresh.phase == .finished and refresh.origin != .automatic) {
            // Advance only after the owned record exists. A subsequent local UI
            // tick can retry an allocation failure without requesting a new event.
            self.appendNotice(if (refresh.result.success()) .plain else .warning, refresh.message()) catch return;
        }
        const visible = refresh.origin != .automatic or self.observed_refresh.origin == .manual;
        self.observed_refresh = refresh;
        if (visible) self.requestDraw();
    }

    fn pollMetadata(self: *Ui) void {
        const pending_default = self.connection.current().pending_default_effort;
        const poll = self.connection.poll_models_fn orelse return;
        const changed = poll(self.connection.context, self.settingsIdle());
        const state = self.connection.current();
        self.observeRefresh(state.metadata_refresh);
        if (!changed) return;
        if (pending_default != null and state.pending_default_effort == null and
            state.effort_levels.contains(state.reasoning_effort))
            self.effort_flash = .{ .level = state.reasoning_effort, .until_ms = self.clock_ms +| 5000 };
        if (self.model_picker) |*picker| picker.changed();
        self.displayed_model_generation = null;
        self.requestDraw();
    }

    /// The only displayed wording for a delivered terminal result. Shared so a
    /// late cancel receipt or an ordered idle release can restore it verbatim.
    fn terminalNotice(result: r.Terminal) []const u8 {
        return switch (result.status) {
            .success => "Ready",
            .canceled => canceled_notice,
            .paused => if (result.model_failure == .output_limit or r.compactionPause(result.detail)) "Paused" else "Paused at round limit; send a message to continue",
            .failed => "Failed",
        };
    }

    fn recordSlash(self: *Ui, command: slash_history.Command) void {
        _ = self.addRecord(.command_input, command.label()) catch self.setNotice(.warning, "Command display unavailable");
        self.persistSlash(command);
        self.requestDraw();
    }

    fn persistSlash(self: *Ui, command: slash_history.Command) void {
        self.writeCommandHistory(command) catch {
            self.appendNotice(.warning, "Command history could not be saved") catch {};
        };
    }

    fn writeCommandHistory(self: *Ui, command: slash_history.Command) !void {
        const state = self.connection.current();
        if (state.command_history != .writable) return;
        const id = state.session_id orelse return;
        const path = state.project_dir orelse return;
        var root = try ProjectRoot.open(self.allocator, self.io, path);
        defer root.deinit();
        try slash_history.append(&root, id, command);
    }

    fn showSavedCommands(self: *Ui) void {
        self.loadCommandHistory() catch {
            self.appendNotice(.warning, "Saved command history unavailable") catch {};
        };
    }

    // Display the saved entries as one chronological group at the session boundary.
    // This also covers sessions without canonical messages. Never feed these rows
    // into the editor, the command dispatcher, or the model's history.
    fn loadCommandHistory(self: *Ui) !void {
        const state = self.connection.current();
        if (state.command_history == .none) return;
        const id = state.session_id orelse return;
        var root = try ProjectRoot.open(self.allocator, self.io, state.project_dir orelse return);
        defer root.deinit();
        const commands = try slash_history.read(&root, id, self.allocator);
        defer self.allocator.free(commands);
        try self.appendSavedCommands(commands);
    }

    fn appendSavedCommands(self: *Ui, commands: []const slash_history.Command) !void {
        if (commands.len == 0) return;
        var list: Io.Writer.Allocating = .init(self.allocator);
        defer list.deinit();
        for (commands, 0..) |command, i| {
            if (i != 0) try list.writer.writeByte('\n');
            try list.writer.writeAll(command.label());
        }
        try self.appendNotice(.plain, "Saved commands:");
        errdefer self.removeRecord(self.records.items.len - 1);
        _ = try self.addRecord(.command_input, list.written());
    }

    /// Append a severity-typed conversation notice without touching the
    /// foreground `notice` field. Publication failure inserts no record and
    /// leaves every caller-owned receipt unchanged.
    fn appendNotice(self: *Ui, level: NoticeLevel, message: []const u8) !void {
        return self.appendNoticeLayout(level, message, false);
    }

    fn appendNoticeLayout(self: *Ui, level: NoticeLevel, message: []const u8, refusal: bool) !void {
        const index = try self.addRecord(.notice, message);
        self.records.items[index].notice_level = level;
        // The following record or composer supplies the one normal separator.
        if (refusal) self.records.items[index].preview = .resume_blocked;
    }

    /// A terminal notice is a separate record, even mid-response. Never close
    /// the live draft or change the foreground task's notice or ownership.
    fn appendBackgroundCompletion(self: *Ui, terminal: background_status.Terminal) !void {
        var buffer: [768]u8 = undefined;
        var detail_buffer: [96]u8 = undefined;
        const status = if (terminal.result == .canceled and terminal.failure != .cleanup) "−" else "✗";
        const detail = if (terminal.result == .success)
            "✓ done"
        else if (terminal.exit_code) |code|
            if (terminal.failure != null and terminal.failure != .exit)
                try std.fmt.bufPrint(&detail_buffer, "{s} ({s}, exit {d})", .{ status, @tagName(terminal.failure.?), code })
            else
                try std.fmt.bufPrint(&detail_buffer, "{s} (exit {d})", .{ status, code })
        else if (terminal.signal) |signal|
            if (terminal.failure != null and terminal.failure != .signal)
                try std.fmt.bufPrint(&detail_buffer, "{s} ({s}, signal {d})", .{ status, @tagName(terminal.failure.?), signal })
            else
                try std.fmt.bufPrint(&detail_buffer, "{s} (signal {d})", .{ status, signal })
        else if (terminal.failure) |failure|
            try std.fmt.bufPrint(&detail_buffer, "{s} ({s})", .{ status, @tagName(failure) })
        else
            status;
        const command = terminal.command.slice();
        const message = try std.fmt.bufPrint(&buffer, "background: {s} {s} {s} · {d}ms", .{ detail, terminal.id.slice(), command, terminal.duration_ms });
        const index = try self.addRecord(.notice, message);
        self.records.items[index].preview = .background_completion;
        self.records.items[index].notice_level = if (terminal.result == .success) .success else if (terminal.result == .canceled and terminal.failure != .cleanup) .warning else .failure;
        self.records.items[index].single_row = true;
    }

    /// Peek is non-consuming: admission must succeed before the exact source
    /// id is retired. Remote completions arrive only through the live stream.
    fn pollBackgroundCompletion(self: *Ui) void {
        if (self.remote() != null or self.connection.take_background_fn == null) return;
        var batch: usize = 0;
        while (batch < 8) : (batch += 1) {
            const terminal = self.connection.peekBackground() orelse return;
            self.appendBackgroundCompletion(terminal) catch return;
            self.connection.takeBackground(terminal.id);
            self.requestDraw();
        }
    }

    /// Local foreground ownership handoff, strictly paired. A remote backend
    /// already owns its task, so this view never announces a second one.
    fn beginTaskOwnership(self: *Ui) !void {
        if (self.task_owned or self.remote() != null) return;
        const begin = self.connection.task_begin_fn orelse return;
        try begin(self.connection.context);
        self.task_owned = true;
    }

    /// Release exactly the ownership a successful begin established. A failed
    /// begin leaves no release to send, and the caller's input stays untouched.
    fn endTaskOwnership(self: *Ui) void {
        if (!self.task_owned) return;
        self.task_owned = false;
        const joined = self.connection.task_joined_fn orelse return;
        joined(self.connection.context);
    }

    /// Owner-published notices are appended only at the host-proxy idle point
    /// (after a task was reaped, before the next dispatch). The body stream and
    /// its delivery order are never interrupted.
    fn appendSafePoint(self: *const Ui) bool {
        return !self.busy and self.future == null and self.draft == null and self.reasoning == null;
    }

    /// Publish foreground terminal details once for this delivered terminal.
    /// A failed task or an error pause stops the current main task, so it is
    /// red; an explicit user cancellation is a warning.
    fn publishTerminalNotice(self: *Ui, notice: *const TerminalNotice) bool {
        const result = notice.result;
        // A successful task has no failure text, but every completed task owns a
        // muted task-summary line. Synthetic terminals without a measurement
        // stay silent so existing event fixtures keep their shape.
        if (result.status == .success and result.duration_ms == null) return true;
        // Ordinary round-limit pauses already have user-facing wording; do not
        // expose their internal error name. Policy and output pauses keep detail.
        if (result.status == .paused and result.model_failure != .output_limit and !r.compactionPause(result.detail)) {
            var concise: std.Io.Writer.Allocating = .init(self.allocator);
            defer concise.deinit();
            concise.writer.writeAll(terminalNotice(result)) catch return false;
            return self.appendTerminalNotice(.failure, concise.written(), notice);
        }
        var formatted: std.Io.Writer.Allocating = .init(self.allocator);
        defer formatted.deinit();
        const writer = &formatted.writer;
        var level: NoticeLevel = .plain;
        if (result.status != .success) {
            const label = switch (result.status) {
                .paused => "Paused",
                .failed => "\u{2717}",
                .canceled => canceled_notice,
                .success => unreachable,
            };
            if (result.status == .canceled and result.detail != null and result.detail.? == error.Canceled)
                writer.writeAll(label) catch return false
            else
                shared.failure.write(writer, label, result.detail, result.http_status, result.failureText()) catch return false;
            if (result.status == .failed and result.retry_available)
                writer.writeAll("\nRequest was not sent. Use /retry to try again.") catch return false;
            level = if (result.status == .canceled) .warning else .failure;
        }
        return self.appendTerminalNotice(level, formatted.written(), notice);
    }

    /// Terminal notices keep their task summary as a separate styled row.
    /// Embedding SGR bytes in the body would make the plain-text sanitizer
    /// render garbage.
    fn appendTerminalNotice(self: *Ui, level: NoticeLevel, message: []const u8, notice: *const TerminalNotice) bool {
        const result = notice.result;
        const owned = if (notice.quota_len != 0) self.allocator.dupe(u8, notice.quota[0..notice.quota_len]) catch return false else null;
        const index = self.addRecord(.notice, message) catch {
            if (owned) |value| self.allocator.free(value);
            return false;
        };
        self.records.items[index].notice_quota = owned;
        self.records.items[index].notice_level = level;
        self.records.items[index].notice_blank_after = result.status == .canceled;
        self.records.items[index].notice_duration_ms = result.duration_ms;
        self.records.items[index].notice_tool_calls = result.tool_calls;
        self.records.items[index].notice_files_edited = result.files_edited;
        return true;
    }

    fn queueTerminalNotice(self: *Ui, result: r.Terminal) void {
        if (self.terminal_notice_pending) |pending| {
            if (!self.publishTerminalNotice(&pending)) return;
            self.terminal_notice_pending = null;
        }
        var notice: TerminalNotice = .{ .result = result };
        if (!self.replayed_terminal and result.duration_ms != null) {
            // Freeze exactly once before any fallible publication. History has no quota sample.
            if (@import("usage.zig").completionBadge(&notice.quota, self.connection.current().quota, self.wallSeconds())) |value|
                notice.quota_len = value.len;
        }
        if (!self.publishTerminalNotice(&notice)) self.terminal_notice_pending = notice;
    }

    fn retryTerminalNotice(self: *Ui) void {
        if (!self.appendSafePoint()) return;
        const pending = self.terminal_notice_pending orelse return;
        if (!self.publishTerminalNotice(&pending)) return;
        self.terminal_notice_pending = null;
    }

    fn publishOccurrence(self: *Ui, kind: NoticeKind, caption: []const u8) bool {
        if (kind == .restored and self.history_notice_shown) return true;
        self.appendNoticeLayout(kind.level(), caption, kind == .resume_blocked) catch return false;
        if (kind == .restored) self.history_notice_shown = true;
        return true;
    }

    fn publishCurrentNotice(self: *Ui) void {
        if (self.deferred_notices.items.len != 0 or self.notice_gap) {
            if (!self.appendSafePoint()) return;
            var published: usize = 0;
            for (self.deferred_notices.items) |item| {
                if (!self.publishOccurrence(item.kind, item.text)) break;
                self.allocator.free(item.text);
                published += 1;
            }
            // Remove only successfully published entries; retry the first failed
            // one before the foreground occurrence on a subsequent idle tick.
            self.deferred_notices.replaceRangeAssumeCapacity(0, published, &.{});
            if (self.deferred_notices.items.len != 0) return;
            if (self.notice_gap) {
                if (!self.tryAppendNotice(.warning, "Out of memory; some display notices could not be retained")) return;
                self.notice_gap = false;
            }
        }
        if (self.notice.kind.surface() != .transcript or self.notice.delivery == .published) return;
        self.notice.delivery = if (self.publishOccurrence(self.notice.kind, self.notice.text)) .published else .retry;
    }

    fn tryAppendNotice(self: *Ui, level: NoticeLevel, message: []const u8) bool {
        self.appendNotice(level, message) catch return false;
        return true;
    }

    fn taskAreaMounted(self: *const Ui) bool {
        return self.composerMounted() and !self.codex_open and !self.codex_opening and !self.codex_quarantine and
            self.resume_picker == null and !self.commandMenuVisible() and self.idle_breaks == 0 and self.size.rows >= 7 and self.size.columns >= 9;
    }

    fn pageTasks(self: *Ui, down: bool) void {
        const band = self.staged_band;
        if (self.batch_page) |page| {
            if (self.frame.len != 0 or self.parser.pasted or self.parser.batch_paste or !self.taskAreaMounted() or
                self.staged_editor_revision != self.editor_revision) return;
            // A task appeared or grew between the ACK and this key. Do not
            // scroll either region based on a layout the user hasn't seen.
            const tasks = TaskWindow.borrow(self.connection.current());
            const current = tasks.fit(self.size.rows -| self.task_reserved, self.task_top);
            if (tasks.total != band.total or current.top != 0 or current.shown != tasks.total) return;
            self.batch_offset = if (down) self.batch_offset -| page.step else @min(page.max, self.batch_offset +| page.step);
            self.batch_page = null;
            return;
        }
        // Modal/command/editor navigation gets first refusal. Only a complete
        // frame at current geometry proves a scrollable task page exists.
        if (!self.task_page_acked or self.frame.len != 0 or self.tail_task_rows == 0 or
            self.parser.pasted or self.parser.batch_paste or !self.taskAreaMounted() or
            self.staged_editor_revision != self.editor_revision or band.top != self.task_top or band.shown >= band.total) return;
        const rows = self.connection.current().tasks.rows;
        if (rows.len != band.total) return;
        // Collection and launch can preserve the count while moving this page.
        const first = band.top - self.observed_tasks.first;
        for (self.observed_tasks.rows[first..][0..band.shown], rows[band.top..][0..band.shown]) |*painted, *now| {
            if (painted.id != now.id) return;
        }
        if (down) {
            if (band.top + band.shown < band.total) self.task_top = band.top + band.shown;
        } else {
            var left = band.capacity;
            while (self.task_top != 0 and left != 0) {
                const height = taskHeight(&rows[self.task_top - 1]);
                if (height > left and self.task_top != band.top) break;
                self.task_top -= 1;
                left -|= height;
            }
        }
    }

    /// A replacement view is a baseline, not a new failure occurrence.
    fn baselineSuggestionNotice(self: *Ui) void {
        const view = self.connection.current().suggestion;
        self.suggestion_notice_floor = if (view.generation == 0 and self.remote() != null) null else suggestionBaselineFloor(view);
    }

    fn suggestionBaselineFloor(view: @import("../core/suggestion.zig").View) u64 {
        return switch (view.status) {
            .idle, .generating => view.generation -| 1,
            .ready, .channel_unavailable, .model_unavailable => view.generation,
        };
    }

    fn observeSuggestionNotice(self: *Ui, state: Connection.State) void {
        const view = state.suggestion;
        if (view.generation <= (self.suggestion_notice_floor orelse 0)) return;
        if (self.remote()) |client| {
            const snapshot = client.snapshot();
            if (!snapshot.attached or !snapshot.available or snapshot.control_epoch != self.remote_epoch or
                state.control_epoch != self.remote_epoch or !std.meta.eql(snapshot.session_id, state.session_id) or
                self.hasAsync(.switch_session) or self.hasAsync(.change_directory)) return;
        }
        if (self.suggestion_notice_floor == null) {
            // The initial attach/switch can withhold its suggestion until retained
            // events drain. A first ordered old failure is still a baseline.
            self.suggestion_notice_floor = suggestionBaselineFloor(view);
            return;
        }
        // Seeing a newer generation retires every older occurrence, including
        // one that was deferred until the main answer finished draining.
        self.suggestion_notice_floor = view.generation - 1;
        const warning: []const u8 = switch (view.status) {
            .channel_unavailable => "Suggestion skipped: selected channel credentials changed, are unavailable, or access was denied.",
            .model_unavailable => "Suggestion skipped: selected model is unavailable.",
            .ready => {
                self.suggestion_notice_floor = view.generation;
                return;
            },
            .idle, .generating => return,
        };
        if (state.busy or !self.appendSafePoint() or self.terminal_notice_pending != null or self.hasAsync(.submit)) return;
        if (self.remote()) |client| if (client.buffered()) return;
        // Only the typed status selects a local caption. Never copy response or credential bytes.
        if (self.tryAppendNotice(.warning, warning)) self.suggestion_notice_floor = view.generation;
    }

    /// Actual-state advisory migrations, independent of draw/poll repetition.
    /// A fault is reported once per real state value; clearing it (including a
    /// session switch) makes a later recurrence report again.
    fn observeAdvisories(self: *Ui) void {
        const mounted = self.taskAreaMounted();
        const state = self.connection.current();
        if (mounted) {
            const budget = self.size.rows -| self.task_reserved;
            const cols = self.size.columns -| 1;
            const current = TaskWindow.borrow(state);
            const unchanged = if (self.resized_task_hash) |hash|
                hash == current.visibleHash(current.fit(budget, self.task_top), cols, self.last_draw_ms)
            else
                self.observed_tasks.unchanged(current, self.task_top, if (self.observed_tasks.total == 0) budget else @min(budget, self.observed_tasks.height), cols, self.last_draw_ms);
            if (!unchanged) self.requestDraw();
        }
        self.observeSuggestionNotice(state);
        const suggestion = self.suggestionFrame(state);
        if (!std.meta.eql(self.observed_suggestion, suggestion)) {
            self.observed_suggestion = suggestion;
            self.displayed_suggestion = null;
            self.requestDraw();
        }
        self.observeStorageError(state.settings_error, &self.settings_error_seen, "Save settings (~/.thin/config.json)");
        self.observeStorageError(state.log_error, &self.log_error_seen, "Record session journal (.thin/sessions)");
        self.observeStorageError(state.checkpoint_error, &self.checkpoint_error_seen, "Save session checkpoint (.thin/sessions)");
        self.observeStorageError(state.title_error, &self.title_error_seen, "Save session title (.thin/sessions)");
        if (self.appendSafePoint()) self.publishCurrentNotice();
        if (state.settings_notice) |n| {
            const receipt = &self.settings_notice_seen[@backingInt(n.event.source)];
            if (receipt.*) |id| if (n.event.id <= id) return;
            switch (n.kind) {
                .capability_pending => return,
                .login_required, .model_unavailable => if (!configured(state)) return,
                .restored => if (self.history_notice_shown) return,
                else => {},
            }
            const level: NoticeLevel = if (n.kind == .plain or n.kind == .restored) .plain else .warning;
            if (self.tryAppendNotice(level, n.text)) {
                receipt.* = n.event.id;
                if (n.kind == .restored) self.history_notice_shown = true;
            }
        }
    }

    fn observeStorageError(self: *Ui, failure: ?anyerror, seen: *?anyerror, comptime operation: []const u8) void {
        if (std.meta.eql(failure, seen.*)) return;
        if (failure) |err| {
            var buffer: [160]u8 = undefined;
            const message = std.fmt.bufPrint(&buffer, operation ++ ": {s}", .{@errorName(err)}) catch operation ++ " failed";
            if (!self.tryAppendNotice(.warning, message)) return;
        }
        seen.* = failure;
    }

    /// 判断是否有任务可以收尾。远端终态由本线程经 Bridge 交付，本地 busy 只是
    /// 视图：两个任务之间它可能已经为 false，所以不能把真实 terminal 留在
    /// Bridge 里等一个永远不会再出现的 busy 周期。本地任务仍需 busy 且
    /// job.done 才 join，保持 acquire/release 配对。
    fn finishReadyTask(self: *Ui) !void {
        if (self.terminal_notice_pending != null) return;
        if (self.remote() != null) {
            // The terminal event is produced and consumed on this thread; no
            // cross-thread race is involved.
            if (self.bridge.terminal != null) try self.complete();
        } else if (self.busy and self.job.done.load(.acquire)) {
            try self.complete();
        }
    }

    /// 收尾已结束的后台任务：等待 worker、排空剩余事件、记录终态并更新状态。
    fn complete(self: *Ui) !void {
        const is_remote = self.remote() != null;
        if (self.future) |*future| {
            future.await(self.io);
            self.future = null;
            if (!is_remote and self.task_owned and !self.cancel.isRequested() and
                !self.exitAuthorized() and self.deferred_submit == null)
            {
                if (self.job.result()) |terminal| {
                    if (terminal.status == .success) {
                        if (self.connection.prompt_succeeded_fn) |notify| {
                            if (self.job.suggestionQuestion()) |question| notify(self.connection.context, question);
                        }
                    }
                } else |_| {}
            }
        }
        // The producer can finish after our per-tick drain limit. Once joined,
        // at most one bounded queue remains; consume it before accepting Submit.
        while (true) {
            if (self.displayBackpressured()) break;
            var item = self.bridge.pop() orelse break;
            defer item.deinit();
            try self.event(item);
        }
        if (!self.bridgeEmpty()) return;
        // A stop can win while the joined task is still draining. Reconcile
        // the local Job result before releasing its owner; the local Bridge
        // terminal below is only a delivery mirror, not separate authority.
        if (!is_remote) if (self.job.terminal) |*terminal| {
            if (terminal.retry_available) self.job.runtime.reconcileJoinedRetry(terminal, self.cancel);
        };
        self.endTaskOwnership();
        self.detachInbox();
        self.clearDisconnect(); // A busy owner snapshot can span this terminal and the next task.
        self.busy = false;
        self.remote_idle_ticks = 0;

        // 取走 bridge 中记录的终止信息，避免残留到下一次运行。
        const bridge_terminal = self.bridge.takeTerminal();
        if (bridge_terminal != null or !is_remote) {
            if (self.permission) |permission| self.settlePermissionDelivery(permission.id, permission.epoch);
        }
        self.clearPermission();
        if (self.prompt) |prompt| self.allocator.free(prompt);
        self.prompt = null;
        // Remote terminal events are injected through the display Bridge; the
        // local path keeps its joined Job result. No terminal means no result.
        self.last_terminal = if (is_remote)
            (bridge_terminal orelse {
                self.settleRemoteIdle();
                return;
            })
        else
            try self.job.result();
        // Shared state applies owner-produced terminal context after join.
        self.display.finish(self.last_terminal.?);
        const result = self.last_terminal.?;
        // A live success can skip generating entirely (route selection failed).
        // Its following ordered warning is not the pre-attach baseline.
        if (self.suggestion_notice_floor == null and !self.replayed_terminal and (self.taskKind() == .prompt or self.taskKind() == .review) and result.status == .success)
            self.suggestion_notice_floor = 0;
        self.finishToolRows(result.status);

        // 清理失败或无法安全继续时进入 poisoned，禁止再次提交。
        self.poisoned = if (result.detail) |detail| detail == error.CleanupFailed or detail == error.UnsafeToContinue else false;
        self.setNotice(.quiet, terminalNotice(result));
        // Foreground terminal detail is delivered once into the conversation;
        // the neutral footer never keeps failed/paused/canceled history.
        self.queueTerminalNotice(result);
        self.replayed_terminal = false;

        // A truncated or canceled stream still has to drain its final window.
        if (self.draft) |i| {
            self.records.items[i].interrupted = true;
            if (self.records.items[i].stream) |stream| stream.finish() catch |err| {
                self.setNotice(.warning, self.describeError(err));
            };
        }
        self.discardReasoning();
        self.draft = null;
        self.clearToolCaptions();
        self.settleInterruptedCompaction();
        self.mode = null;
        // The owner can still report this task busy after delivering its
        // terminal. Keep the composer busy instead of painting an idle prompt
        // that the next stale snapshot would immediately re-busy; ordered owner
        // idle releases it, and an ordered state event adopts the next task.
        const owner_busy = if (self.remote()) |client| client.snapshot().busy else false;
        self.remote_terminal_wait = owner_busy;
        if (owner_busy) {
            self.busy = true;
            self.remote_observed_busy = true;
            self.remote_idle_ticks = 0;
        }
        self.requestDraw();
    }

    fn submitOwner(self: *const Ui) SubmitOwner {
        if (self.remote()) |client| {
            const state = client.snapshot();
            return .{ .runtime = null, .session = state.session_id, .epoch = state.control_epoch };
        }
        const state = self.connection.current();
        return .{ .runtime = state.runtime, .session = state.session_id, .epoch = state.control_epoch };
    }

    fn discardDeferredSubmit(self: *Ui) void {
        if (self.deferred_submit) |*pending| {
            std.crypto.secureZero(u8, pending.editor.bytes.allocatedSlice());
            pending.editor.deinit();
            self.deferred_submit = null;
        }
    }

    fn flushDeferredSubmit(self: *Ui) !void {
        const pending = self.deferred_submit orelse return;
        // A candidate projection is not a committed switch. Settle admission
        // first so a failed/no-op switch doesn't consume the old intention.
        if (self.blocksSubmit()) return;
        if (!std.meta.eql(pending.owner, self.submitOwner()) or (self.remote() != null and pending.owner.epoch != self.remote_epoch)) {
            self.discardDeferredSubmit();
            return;
        }
        if (self.idle_breaks != 0 or self.frame.len != 0 or self.exitAuthorized() or self.busy or
            self.resume_picker != null or self.resume_pending != null) return;
        // The parked Enter already passed input admission. Its editor keeps
        // paste/loss provenance; the live decoder belongs to the next draft,
        // including any split paste marker. Replay outside that input feed.
        const draft_parser = self.parser;
        self.parser = .{ .standalone_enter = true }; // The parked submission already passed this check.
        defer self.parser = draft_parser;
        const draft = self.editor;
        const pasted = self.editor_pasted;
        const command_mode = self.command_mode;
        self.deferred_submit = null;
        self.editor = pending.editor;
        self.editor_pasted = pending.pasted;
        self.command_mode = pending.command_mode;
        defer {
            self.wipeEditor();
            self.editor.deinit();
            self.editor = draft;
            self.editor_pasted = pasted;
            self.command_mode = command_mode;
        }
        try self.submit();
        self.requestDraw();
    }

    fn requestDraw(self: *Ui) void {
        self.display_changed = true;
        self.resize_waiting = false;
        self.dirty = true;
    }

    /// Display progress of already-accepted content. It needs another frame but
    /// is not new input: it must not resurrect a screen whose geometry just
    /// changed, and it must not keep a resize-hold open.
    fn requestProgressDraw(self: *Ui) void {
        self.dirty = true;
    }

    fn registerRecord(self: *Ui, index: usize) !void {
        try self.record_index.ensureUnusedCapacity(self.allocator, 1);
        const id = self.next_record_id;
        self.next_record_id += 1;
        self.records.items[index].id = id;
        self.record_index.putAssumeCapacityNoClobber(id, index);
        // Includes locally/remote-accepted prompts which publish a prepared
        // user record directly rather than traversing addRecord.
        switch (self.records.items[index].kind) {
            .user, .command_input, .notice, .assistant => self.freezeToolStage(),
            else => {},
        }
    }

    fn forgetRecord(self: *Ui, index: usize) void {
        _ = self.record_index.remove(self.records.items[index].id);
        for (self.records.items[index + 1 ..], index..) |record, shifted| {
            self.record_index.getPtr(record.id).?.* = shifted;
        }
    }

    /// Reserve every capacity a future record publication needs, so accepting an
    /// event can never fail after the receipt has already been consumed.
    fn reserveRecord(self: *Ui) !void {
        // Reserve for the caller's own publication plus one nesting level, so an
        // intervening display record can never consume a pending reservation.
        try self.records.ensureUnusedCapacity(self.allocator, 2);
        try self.record_index.ensureUnusedCapacity(self.allocator, 2);
    }

    fn drawReady(self: *const Ui) bool {
        return self.dirty and !self.resize_waiting and self.frame.len == 0 and self.resize_rescue.len == 0;
    }

    /// Advance the draw scan past released output and released reasoning rows.
    /// A live reasoning row stays at the tail head so removing it does not
    /// reset the scan. This is O(records advanced) over a session, not
    /// O(history) per frame.
    fn recordScan(self: *Ui) struct { start: usize, previous_kind: ?Kind } {
        while (self.live_start < self.records.items.len) {
            const index = self.live_start;
            const record = &self.records.items[index];
            if (record.kind == .reasoning) {
                // A released reasoning row is history; a live one stays at the
                // tail head so removing it does not reset the whole scan.
                if (!record.output) break;
                self.live_start += 1;
                continue;
            }
            if ((record.output or record.resume_divider == .printed) and self.draft != index) {
                self.live_previous_kind = record.kind;
                self.live_start += 1;
                continue;
            }
            break;
        }
        return .{ .start = self.live_start, .previous_kind = self.live_previous_kind };
    }

    fn resetRecordScan(self: *Ui) void {
        self.live_start = 0;
        self.live_previous_kind = null;
    }

    /// Pi-style ordinary display cadence: at most one fresh body frame per
    /// interval, counted from the previous draw's start so the draw's own cost is
    /// already used. Urgent input bypasses it; an unproven geometry waits for
    /// real input/content and never enters here by timer.
    fn drawDue(self: *const Ui) bool {
        if (!self.drawReady()) return false;
        if (self.urgent_draw) return true;
        return self.clock_ms -| self.last_draw_ms >= draw_interval_ms;
    }

    /// A quiet UI has no draw, animation, or local completion to poll. Input and
    /// worker wakeups are fd-driven, so only real timer deadlines should shorten
    /// the wait.
    fn idlePolling(self: *const Ui) bool {
        return !self.dirty and !self.busy and self.future == null and !self.presentationWaiting() and
            !self.remoteSynchronizing() and self.mode == null and self.active_tool == null and
            self.deferred_submit == null and !self.resize_waiting;
    }

    /// Base wait before cadence/animation alignment. Idle sleeps are longer but
    /// still capped by parser Escape expiry and the effort-flash deadline.
    fn baseWaitMs(self: *const Ui) u16 {
        if (!self.idlePolling()) return 16;
        var wait: u16 = idle_poll_ms;
        if (self.status_spinner_visible) wait = @min(wait, activity.spinnerWaitMs(self.clock_ms));
        if (self.parser.escape_len != 0) {
            const remaining = (self.last_input_ms +| escape_expiry_ms) -| self.clock_ms;
            if (remaining < @as(u64, wait)) wait = @intCast(@max(1, remaining));
        }
        if (self.effort_flash) |flash| {
            const remaining = flash.until_ms -| self.clock_ms;
            if (remaining < @as(u64, wait)) wait = @intCast(@max(1, remaining));
        }
        return wait;
    }

    /// Remaining wait for a throttled dirty frame: the rest of the interval, not
    /// a fresh full interval after work that already happened.
    fn cadenceWaitMs(self: *const Ui) u16 {
        const elapsed = self.clock_ms -| self.last_draw_ms;
        const remaining = draw_interval_ms -| elapsed;
        return @intCast(@max(1, @min(remaining, draw_interval_ms)));
    }

    fn idleBreaksDrawable(self: *const Ui) bool {
        return self.jobs == null and self.idle_breaks != 0 and self.size.columns >= 9 and self.size.rows >= 7 and
            self.permission == null and !self.stop_open and !self.settings_open and !self.provider_open and
            self.model_picker == null and !self.secret_mode and !self.secret_quarantine and
            !self.busy and !self.presentationWaiting() and !self.remoteSynchronizing() and self.mode == null and self.active_tool == null;
    }

    /// The dedicated animation slot. The running tool band owns it first;
    /// otherwise the streaming model label does. Unlike the wall-time spinner
    /// and tint, both owners step the same frame-counted phase
    /// once per due frame, so a late loop slows the motion instead of skipping.
    fn fastInterval(self: *const Ui) ?u64 {
        if (self.active_tool != null) return if (self.jobs == null or self.jobs_tool_visible) flow_interval_ms else null;
        if (!self.composerMounted() or !self.workingOnTask()) return null;
        const view = self.display.view(self.clock_ms);
        if (!view.streaming) return null;
        return activity.labelInterval(view.live_tps_tenths);
    }

    /// Composer/work states shared by the prompt and the fast animation slot.
    fn workingOnTask(self: *const Ui) bool {
        return self.busy or self.presentationWaiting() or self.remoteSynchronizing() or self.mode != null or self.active_tool != null;
    }

    /// The streaming label lives in the composer. Modal owners hide it, so
    /// animating behind them would only stage frames nobody can see.
    fn composerMounted(self: *const Ui) bool {
        return self.jobs == null and self.permission == null and !self.stop_open and !self.secret_mode and !self.secret_quarantine and
            !self.settings_open and !self.provider_open and self.model_picker == null;
    }

    /// Foreground indicators are independent of the background status row.
    fn animationActive(self: *const Ui) bool {
        return self.workingOnTask() and (self.jobs == null or (self.active_tool != null and self.jobs_tool_visible));
    }

    fn animate(self: *Ui) void {
        if (self.resize_waiting) return;
        // Use the complete visible frame, not a new backend read or watch.
        if (self.task_page_acked and self.task_clock_visible and self.clock_ms -| self.last_draw_ms >= 1000) self.dirty = true;
        const spinner_due = self.clock_ms / activity.spinner_interval_ms != self.last_draw_ms / activity.spinner_interval_ms;
        if (self.status_spinner_visible and spinner_due) self.dirty = true;
        if (!self.animationActive()) return;
        const pulse_due = self.clock_ms / pulse_interval_ms != self.last_draw_ms / pulse_interval_ms;
        // The dedicated slot advances at most one column or shade after a stall.
        const fast_interval = self.fastInterval();
        const fast_due = fast_interval != null and self.clock_ms >= self.fast_next_ms;
        if (!spinner_due and !pulse_due and !fast_due) return;
        if (fast_due) {
            self.fast_step +|= 1;
            self.fast_next_ms = self.clock_ms +| fast_interval.?;
        }
        // An approval owns a full, non-sparse preview. Repainting that unchanged
        // preview for a composer pulse would send its title/body again.
        // Keep polling/cancellation alive, but redraw only for actual events,
        // input until the approval is cleared. Never clear dirty here.
        // A static pending preview needs no spinner-only repaint. Real events,
        // input and tool timing retain their normal independent draw requests.
        const queue = self.queueSnapshot();
        if (self.permission == null and (queue.preview_count == 0 or self.active_tool != null)) self.dirty = true;
    }

    /// 主事件循环：有界消费、处理按键，然后绘制最新状态；仅动画自身限频。
    /// 已开始的帧仍完整写完并 ACK，不丢弃部分帧或清除原生 scrollback。
    fn loop(self: *Ui) !u8 {
        var buffer: [4096]u8 = undefined;
        defer std.crypto.secureZero(u8, &buffer);
        while (true) {
            self.clock_ms = @intCast(@max(0, Io.Clock.awake.now(self.io).toMilliseconds()));
            self.animate();
            // 档位确认到期后自动恢复为上下文百分比，不必等下一次按键。
            // 空闲等待由 baseWaitMs 的档位 deadline 收紧，到期后无需额外唤醒。
            self.expireEffortFlash();
            self.pumpAsync();
            // Both local and remote output share the bounded event budget;
            // buffered remote deltas must not wait one terminal tick apiece.
            try self.pumpDisplay();
            self.pollBackgroundCompletion();

            // acquire 与 worker 的 release 配对，确保读到任务结果。
            try self.finishReadyTask();
            self.observeAdvisories();
            self.retryTerminalNotice();

            // 收到信号（如 SIGINT）：转为退出请求并取消任务。A remote task is
            // owned by the backend, so a frontend signal only detaches.
            if (interrupt.signal() != 0) {
                if (self.remote() == null) self.cancel.cancel();
            }

            // 任务结束后才真正退出；远程前端最后一次 ACK 后即可离开。
            if (self.exitAuthorized() and (!self.busy or self.remote() != null)) {
                try self.drainExit();
                return if (interrupt.signal() != 0) 128 + interrupt.signal() else 0;
            }

            self.refreshStop();
            self.pollMetadata();
            self.observeCodexLogin();
            const dimensions = self.terminal.size();
            self.resize(dimensions);

            // 读取终端输入交给 parser；n == 0 表示本轮无输入。
            self.refreshDisconnect();
            const n = try self.terminal.read(&buffer);
            if (n > 0) {
                defer std.crypto.secureZero(u8, &buffer);
                self.last_input_ms = self.clock_ms;
                try self.feedInput(buffer[0..n]);
            } else if (self.clock_ms -| self.last_input_ms >= escape_expiry_ms) {
                try self.parser.expireEscape(.{ .context = self, .emit_fn = key });
            }

            // Join/drain happens above; current input/exit always wins over
            // dispatch. No await or host emission while holding Inbox locks.
            try self.flushDeferredSubmit();
            if (!self.exitAuthorized() and self.idle_breaks == 0 and self.deferred_submit == null) try self.dispatchNext();
            self.refreshStop();

            // 分段写出待输出的帧：终端可能只接受部分字节，剩余部分在下一轮继续。
            if (!self.initialExitWithoutFrame() and (self.resize_rescue.len != 0 or self.frame_offset < self.frame.len)) {
                try self.writeFrame();
            }
            self.flushDeferredResume();

            // Draw latest state on the ordinary cadence, but preserve the
            // input/geometry turn before its first write. Already-buffered keys
            // must not gain authority from a frame they could not have seen;
            // urgent input waits only for a frame that has already started.
            // Cadence starts when the draw can actually run, not at the loop's
            // earlier clock sample before pumping/input/output work.
            self.clock_ms = @intCast(@max(0, Io.Clock.awake.now(self.io).toMilliseconds()));
            const staged = !self.initialExitWithoutFrame() and self.drawDue();
            if (staged) {
                try self.draw();
                self.dirty = false;
                self.urgent_draw = false;
            }

            // A fresh frame immediately returns through that safety turn. An
            // existing blocked/partial write still waits for output readiness,
            // rather than spinning just because a frame remains outstanding.
            const local_buffered = blk: {
                std.debug.assert(std.c.pthread_mutex_lock(&self.bridge.mutex) == .SUCCESS);
                defer std.debug.assert(std.c.pthread_mutex_unlock(&self.bridge.mutex) == .SUCCESS);
                // Active producers/borrowed storage are ownership, not queued
                // display work; an approval waiter must not make us spin.
                break :blk self.bridge.head != self.bridge.queue.items.len or self.bridge.terminal != null;
            };
            const buffered = local_buffered or (!self.hasAsync(.submit) and !self.hasAsync(.change_directory) and
                (if (self.remote()) |client| client.buffered() else false));
            // Wake at the coalescing deadline rather than a full tick after work
            // that already happened; buffered events are consumed immediately and
            // never spin merely because a throttled dirty frame exists.
            var wait_ms: u16 = if (staged or buffered) 0 else self.baseWaitMs();
            if (!staged and !buffered and self.frame.len == 0 and self.resize_rescue.len == 0 and
                self.drawReady() and !self.urgent_draw)
                wait_ms = self.cadenceWaitMs();
            // Align the last sleep with the next animation boundary instead of
            // a fixed 16ms grid: the fast slot, glyph and tint each have a
            // separate deadline, and should be sampled on that deadline, not
            // up to a grid step late. The 16ms cap bounds active-animation
            // polling; idle waits are interrupted by input/wake fds.
            if (!staged and !buffered and !self.resize_waiting and self.frame.len == 0 and self.resize_rescue.len == 0) {
                if (self.fastInterval()) |interval| {
                    const remaining = self.fast_next_ms -| self.clock_ms;
                    wait_ms = @min(wait_ms, @as(u16, @intCast(@max(1, @min(remaining, interval)))));
                }
                if (self.animationActive()) {
                    wait_ms = @min(wait_ms, activity.spinnerWaitMs(self.clock_ms));
                    wait_ms = @min(wait_ms, pulse_interval_ms - @as(u16, @intCast(self.clock_ms % pulse_interval_ms)));
                }
            }
            try self.terminal.wait(self.frame.len != 0 or self.resize_rescue.len != 0, wait_ms);
        }
    }

    fn resize(self: *Ui, dimensions: terminal_module.Size) void {
        // Same geometry proves nothing new; a repeated size report is not a draw
        // request and must not restart any recovery state.
        if (dimensions.columns == self.size.columns and dimensions.rows == self.size.rows) return;
        // Real content staged in this turn keeps its obligation to be drawn even
        // though the frame carrying it is about to be discarded.
        const changed = self.display_changed or (self.frame.len != 0 and self.frame_changed);
        // A full ACK proves ownership before resize, not after terminal reflow
        // or cursor clamping (even height-only). Never erase guessed old rows:
        // pre-resize pixels belong to terminal-managed screen/scrollback from
        // now on, so they are neither canonical transcript nor completed
        // execution records, and this client no longer owns their coordinates.
        if (self.startup) |*line| {
            if (line.sent != 0) line.adjacent = false else if (self.size.columns != dimensions.columns) line.fit(dimensions.columns);
        }
        self.clearDisconnect();
        self.size = dimensions;
        self.exit_composer_shown = false;
        self.revokeCodexInput();
        self.codex_return_visible = false;
        self.frame_codex_return = false;
        self.entry_origin = null;
        self.vertical_column = null;
        self.tail_cursor_rows_up = 0;
        self.tail_composer_rows = 1;
        self.tail_task_rows = 0;
        self.tail_activity_extra = 0;
        // Reflow may have moved our rows: nothing is proven about the bottom or
        // about the rows we owned before this geometry change.
        self.tail_bottom = false;
        self.frame_bottom = false;
        self.tail_relative = false;
        self.frame_relative = false;
        self.tail_end_floor = 0;
        self.frame_end_floor = 0;
        self.tail_menu_extra = 0;
        self.frame_menu_extra = 0;
        self.displayed_permission = null;
        self.displayed_permission_choice = null;
        self.frame_permission_choice = null;
        self.displayed_model_epoch = null;
        self.displayed_model_generation = null;
        self.displayed_command_generation = null;
        self.displayed_provider_generation = null;
        self.displayed_settings_generation = null;
        self.displayed_picker_fingerprint = null;
        self.frame_picker_fingerprint = null;
        self.displayed_stop = null;
        self.frame_stop = null;
        if (self.stop_open) self.stop_generation +%= 1;
        self.frame_fresh = false;
        if (self.tail_snapshot) |*snapshot| snapshot.deinit();
        self.tail_snapshot = null;
        self.abandon_tail = self.abandon_tail or self.tail_height != 0 or self.frame_offset != 0;
        self.discardResizedFrame();
        // Pending genuine input/content is ordinary work and draws once at the
        // new geometry; it is never dropped just because a resize shared its
        // turn. Otherwise only an animation pulse or repeated resize is pending:
        // stay inhibited until real input/content arrives. No timer, no repair
        // frame, no replay, and no CUD999/clear/fill is scheduled here.
        self.display_changed = changed or self.idleBreaksDrawable();
        self.resize_waiting = !self.display_changed;
        self.dirty = self.display_changed;
        self.resized_task_hash = null;
        if (self.resize_waiting and self.taskAreaMounted() and self.size.rows > self.observed_tasks.height) {
            const window = TaskWindow.borrow(self.connection.current());
            const page = window.fit(self.size.rows -| self.task_reserved, self.task_top);
            self.resized_task_hash = window.visibleHash(page, self.size.columns -| 1, self.last_draw_ms);
        }
    }

    fn discardFrameRecords(self: *Ui, records: []FrameRecord) void {
        for (records) |*entry| {
            if (self.record_index.get(entry.record_id)) |index| {
                const record = &self.records.items[index];
                if (record.stream_generation == entry.generation) {
                    record.pending_output = false;
                    record.pending_stream_rows = 0;
                    record.discardPendingFlow();
                    if (record.stream) |stream| {
                        stream.abort();
                        record.invalidate();
                    }
                }
            }
            if (entry.flow_prefix) |*prefix| prefix.deinit();
            entry.flow_prefix = null;
        }
    }

    fn discardResizedFrame(self: *Ui) void {
        self.revokeResumeChoice();
        self.tool_views.finishPaint(self.allocator, false);
        self.batch_page = null;
        self.task_page_acked = false;
        self.frame_suggestion = null;
        self.displayed_suggestion = null;
        // Physical byte accounting, like the idle LFs below. An interrupted
        // natural frame no longer owns the old coordinates. Do not append a
        // second copy of a switch receipt whose last glyph was already sent.
        // No delivery proof, source retirement or geometry is granted.
        if (self.frame_divider) |cut| if (self.frame_offset >= cut.end) {
            if (self.record_index.get(cut.id)) |i| self.records.items[i].resume_divider = .printed;
        };
        self.frame_divider = null;
        // The abandoned frame may have delivered none, part, or all of its OSC.
        self.title_len = 0;
        if (self.frame_idle_prefix_end != 0) {
            const sent = std.mem.count(u8, self.frame[0..@min(self.frame_offset, self.frame_idle_prefix_end)], "\n");
            self.idle_breaks -= @intCast(@min(sent, self.frame_idle_breaks));
        }
        // Controls only: release an interrupted sync/escape and restore cursor
        // visibility, but never move, erase, scroll or replay old-width content.
        if (self.frame_offset != 0) if (self.startup) |*line| {
            line.adjacent = false;
        };
        if (self.frame_offset != 0 or self.resize_rescue.len != 0)
            self.resize_rescue = terminal_module.neutralize_style ++ terminal_module.sync_end ++ "\x1b[?25h";
        self.discardFrameRecords(self.frame_records);
        self.frame_records = &.{};
        if (self.frame_tail_snapshot) |*snapshot| snapshot.deinit();
        self.frame_tail_snapshot = null;
        if (self.frame_menu_history) |*history| history.deinit();
        self.frame_menu_history = null;
        if (self.frame_arena) |*arena| arena.deinit();
        self.frame_arena = null;
        self.frame = "";
        self.frame_offset = 0;
        self.frame_clear_end = 0;
        self.frame_sparse = false;
        self.frame_changed = false;
        self.frame_idle_breaks = 0;
        self.frame_idle_prefix_end = 0;
        if (self.idle_breaks == 0) self.idle_notice_barrier = false;
        self.frame_bottom = false;
        self.frame_relative = false;
        self.frame_end_floor = 0;
        self.frame_menu_extra = 0;
        self.frame_delivery_shown = false;
        self.frame_delivery_reasoning = false;
    }

    fn writeFrame(self: *Ui) !void {
        // Rendering/input handling can take time after the loop's first size
        // sample. Revalidate before writing any owned interface payload.
        self.resize(self.terminal.size());
        if (self.resize_rescue.len != 0) {
            const n = try self.terminal.write(self.resize_rescue);
            self.resize_rescue = self.resize_rescue[n..];
            if (self.resize_rescue.len != 0) return;
        }
        if (self.frame.len == 0) return;
        // Input and owner updates run between staging and the first write.
        // Replace an unstarted obsolete placeholder; never interrupt a partial frame.
        if (self.frame_offset == 0 and self.frame_suggestion != null and
            !std.meta.eql(self.frame_suggestion, self.suggestionFrame(self.connection.current())))
        {
            self.discardResizedFrame();
            self.requestDraw();
            return;
        }
        if (self.startup) |*line| {
            if (!try line.flush(self.terminal)) return;
            line.releaseWelcome(self.allocator); // Keep only geometry and the completed offset.
        }
        self.didWriteFrame(try self.terminal.write(self.frame[self.frame_offset..]));
    }

    fn didWriteFrame(self: *Ui, written: usize) void {
        if (written != 0) self.entry_origin = null;
        self.frame_offset += written;
        if (written != 0 and self.frame_offset != self.frame.len and self.natural_flow) {
            self.tail_bottom = false;
            self.tail_relative = false;
            self.tail_end_floor = 0;
            self.tail_menu_extra = 0;
            // Keep staged proof for this same frame's eventual full ACK;
            // resize() invalidates it separately, including resize ABA.
        }
        if (self.frame_offset == self.frame.len) self.finishFrame();
    }

    fn finishFrame(self: *Ui) void {
        if (self.frame.len == 0 or self.frame_offset != self.frame.len) return;
        self.entry_origin = null;
        self.tool_views.finishPaint(self.allocator, self.frame_fresh);
        // Resize invalidation is sticky, even if the window returns to its old size.
        self.displayed_suggestion = if (self.frame_fresh) self.frame_suggestion else null;
        if (self.directory_browse_revision == self.staged_editor_revision and self.frame_fresh and
            self.size.rows >= 7 and self.size.columns >= 9 and self.directoryEditing()) self.directory_browse_revision = null;
        self.displayed_codex_generation = if (self.frame_fresh and self.codex_open and !self.codex_submitted) self.pending_codex_generation else null;
        self.codex_return_visible = self.frame_fresh and self.codex_quarantine and self.frame_codex_return;
        if (self.disconnect) |*d| d.shown = self.frame_fresh and d.staged;
        self.displayed_stop = if (self.frame_fresh) self.frame_stop else null;
        self.displayed_permission = if (self.frame_fresh) self.frame_permission else null;
        self.displayed_permission_choice = if (self.frame_fresh) self.frame_permission_choice else null;
        if (self.frame_fresh and self.frame_replaces_jobs) self.jobs_displaced = false;
        self.displayed_model_epoch = if (self.frame_fresh) self.frame_model_epoch else null;
        self.displayed_model_generation = if (self.frame_fresh) self.frame_model_generation else null;
        if (self.model_picker) |*picker| {
            if (self.displayed_model_epoch == self.model_epoch and self.displayed_model_generation == picker.generation)
                picker.acknowledgeChoice()
            else
                picker.drawn_model_len = null;
        }
        self.displayed_resume_generation = if (self.frame_fresh) self.frame_resume_generation else null;
        self.displayed_command_generation = if (self.frame_fresh) self.frame_command_generation else null;
        self.displayed_provider_generation = if (self.frame_fresh) self.frame_provider_generation else null;
        self.displayed_settings_generation = if (self.frame_fresh) self.frame_settings_generation else null;
        self.displayed_picker_fingerprint = if (self.frame_fresh and self.displayed_settings_generation != null) self.frame_picker_fingerprint else null;
        self.displayed_proxy_fingerprint = if (self.frame_fresh and self.displayed_settings_generation != null) self.frame_proxy_fingerprint else null;
        self.tail_height = self.frame_height;
        if (self.startup) |*line| {
            if (!self.frame_fresh or line.frame_leaves_line) line.adjacent = false;
        }
        if (self.frame_fresh) self.tail_hint_hash = self.frame_hint_hash;
        self.tail_effort_hint = self.frame_fresh and self.frame_effort_hint;
        // Only a fresh, complete frame that fills the screen proves that its last
        // row is the physical bottom. Fractional/partial state never promotes.
        self.tail_bottom = self.frame_fresh and self.frame_bottom;
        self.tail_relative = self.frame_fresh and self.frame_relative;
        self.tail_end_floor = if (self.tail_relative) self.frame_end_floor else 0;
        self.tail_menu_extra = if (self.frame_fresh and self.tail_relative) self.frame_menu_extra else 0;
        self.tail_cursor_rows_up = if (self.frame_fresh) self.frame_cursor_rows_up else 0;
        self.tail_composer_rows = if (self.frame_fresh) self.frame_composer_rows else 1;
        self.tail_task_rows = if (self.frame_fresh) self.frame_task_rows else 0;
        self.tail_activity_extra = if (self.frame_fresh) self.frame_activity_extra else 0;
        if (!self.frame_fresh) self.batch_page = null;
        self.task_page_acked = self.frame_fresh and self.frame_task_rows != 0;
        self.tail_size = self.frame_size;
        var delivery_frame_valid = self.frame_fresh and self.frame_offset == self.frame.len;
        self.exit_composer_shown = delivery_frame_valid and self.frame_size.rows >= 7 and self.frame_size.columns >= 9;
        for (self.frame_records) |*entry| {
            defer if (entry.flow_prefix) |*prefix| prefix.deinit();
            const index = self.record_index.get(entry.record_id) orelse {
                delivery_frame_valid = false;
                continue;
            };
            const record = &self.records.items[index];
            if (record.stream_generation != entry.generation) {
                delivery_frame_valid = false;
                continue;
            }
            record.pending_output = false;
            record.pending_stream_rows = 0;
            if (!self.frame_fresh) {
                if (record.stream) |stream| {
                    stream.abort();
                    record.invalidate();
                }
                continue;
            }
            var committed = true;
            if (record.stream) |stream| {
                if (entry.stream_rows != 0 or entry.metadata_staged) {
                    const before_base = stream.base;
                    if (stream.commit(entry.stream_rows)) |done| {
                        const progressed = done != 0 or stream.base > before_base;
                        if (entry.metadata_staged and entry.stream_rows == 0 and stream.base > before_base)
                            record.delivery_visible = @max(record.delivery_visible, stream.base);
                        record.stream_written += done;
                        if (done != entry.stream_rows) {
                            committed = false;
                            self.setNotice(.warning, "Display commit incomplete; output retained");
                            self.requestDraw();
                        }
                        record.invalidate();
                        stream.releaseDrainedRender();
                        if (progressed and (stream.pendingBytes() != 0 or stream.hasMetadataProgress())) self.requestProgressDraw();
                    } else |_| {
                        committed = false;
                        stream.abort();
                        record.invalidate();
                        self.setNotice(.warning, "Display commit failed; output retained");
                        self.requestDraw();
                    }
                } else stream.releasePin();
                if (entry.output_candidate and !stream.isDrained()) {
                    committed = false;
                    // Waiting for more provider bytes is not progress; an append,
                    // EOF or another independent state change requests its own draw.
                }
            }
            if (!committed) delivery_frame_valid = false;
            // Persist what this complete fresh frame actually displayed BEFORE
            // any later commit/frame can change the render. Prior proof stays.
            if (self.frame_fresh) {
                record.delivery_visible = @max(record.delivery_visible, entry.visible_source_end);
                // One preview slot: after its first real ACK give the next
                // queued notice a turn, even if the provider is still silent.
                if (record.preview == .background_completion and entry.visible_complete and !record.delivery_complete and !entry.output_candidate)
                    self.requestProgressDraw();
                record.delivery_complete = record.delivery_complete or entry.visible_complete;
            }
            if (committed and entry.output_candidate) {
                record.output = true;
                // A metadata-only EOF is visible only after its fresh frame has
                // committed the pinned metadata and drained the body.
                record.delivery_complete = true;
                if (record.command_row and record.command_spans.items[0].outcome == .failed) record.invalidate();
            }
            if (committed and entry.flow_change) {
                if (record.flow_prefix) |*prefix| prefix.deinit();
                record.flow_prefix = entry.flow_prefix;
                entry.flow_prefix = null;
                record.flow_match = if (entry.flow_layout_valid and record.cache != null) true else null;
            }
        }
        self.frame_records = &.{};
        if (!self.delivery_fault and self.frame_delivery_epoch == self.delivery_epoch and
            self.frame_delivery_sequence != 0)
        {
            self.promoteDeliveryFences(delivery_frame_valid);
            self.retryDeliveryAck();
        }
        if (self.frame_fresh and self.frame_spilled_stage and self.unenqueuedFenceCount() >= delivery_fence_capacity) self.requestProgressDraw();
        self.frame_delivery_shown = false;
        self.frame_delivery_reasoning = false;
        if (self.frame_fresh and (self.frame_deferred_thinking or self.frame_expand_editor)) self.requestProgressDraw();
        if (self.tail_snapshot) |*snapshot| snapshot.deinit();
        self.tail_snapshot = null;
        self.tail_native = self.frame_fresh and self.frame_native_tail;
        if (self.frame_fresh) {
            self.tail_snapshot = self.frame_tail_snapshot;
        } else if (self.frame_tail_snapshot) |*snapshot| snapshot.deinit();
        self.frame_tail_snapshot = null;
        if (self.menu_history) |*history| history.deinit();
        self.menu_history = null;
        if (self.frame_fresh) {
            self.menu_history = self.frame_menu_history;
        } else if (self.frame_menu_history) |*history| history.deinit();
        self.frame_menu_history = null;
        if (self.frame_arena) |*arena| arena.deinit();
        self.frame_arena = null;
        self.idle_breaks -= self.frame_idle_breaks;
        if (self.frame_idle_breaks != 0) {
            self.compact_composer = self.frame_fresh and self.frame_height == 1 and !self.idle_notice_barrier;
            self.compact_hint_hash = self.frame_hint_hash;
            if (self.idle_breaks == 0) self.idle_notice_barrier = false;
            // Edits/menu state may have arrived after this frame was staged.
            self.requestDraw();
        }
        self.frame_idle_breaks = 0;
        self.frame_idle_prefix_end = 0;
        // Retain accepted line requests while a tiny window/modal cannot
        // advance them, without turning that retained work into a redraw loop.
        if (self.idleBreaksDrawable()) self.requestDraw();
        self.frame_changed = false;
        self.frame_sparse = false;
        self.frame_divider = null;
        self.frame = "";
        self.frame_offset = 0;
        self.resize_rescue = "";
    }

    /// Only an actual Ctrl-D exit with a completed, composer-sized frame has
    /// a prompt to follow. Never draw one or ask the owner to refresh on exit.
    fn exitQuota(self: *const Ui) ?@import("../core/quota.zig").View {
        if (!self.ctrl_d_exit or !self.exit_composer_shown or self.frame_offset != 0 or self.resize_rescue.len != 0) return null;
        return self.connection.current().quota;
    }

    /// A queued startup snapshot is not permission to paint a previously
    /// unseen interface on the way out. Preserve drains for partial frames.
    fn initialExitWithoutFrame(self: *const Ui) bool {
        return self.ctrl_d_exit and self.tail_size.rows == 0 and !self.abandon_tail and
            self.frame_offset == 0 and self.resize_rescue.len == 0;
    }

    /// Exit gets a bounded chance to publish the final canonical reply, never an infinite drain.
    fn drainExit(self: *Ui) !void {
        if (self.initialExitWithoutFrame()) {
            if (self.startup) |*line| try line.drainStarted(self.io, self.terminal);
            return;
        }
        // Exit is a real end of input: finish retained bodies so their last
        // acknowledged rows can be published instead of waiting for more tokens.
        for (self.records.items) |*record| {
            if (record.stream) |stream| stream.finish() catch {};
        }
        const start = Io.Clock.awake.now(self.io);
        for (0..128) |_| {
            self.resize(self.terminal.size());
            if (self.resize_rescue.len != 0) {
                try self.writeFrame();
                if (self.resize_rescue.len != 0) {
                    if (start.untilNow(self.io, .awake).toMilliseconds() >= 200) return;
                    try self.terminal.wait(true, 2);
                    continue;
                }
            }
            if (self.frame.len == 0) {
                if (!self.drawReady()) return;
                try self.draw();
                self.dirty = false;
            }
            try self.writeFrame();
            if (start.untilNow(self.io, .awake).toMilliseconds() >= 200) return;
            if (self.frame.len != 0) try self.terminal.wait(true, 2);
        }
    }

    /// 审批选项必须完整可见才授予确认权限；Allow once 是较宽的一项。
    fn approvalFits(self: *const Ui) bool {
        return self.size.rows >= 7 and self.size.columns -| 1 >= approval_allow_label.len;
    }

    /// 构建一整帧输出到帧 arena（不直接写终端），帧由 loop 分段写出。
    const PreparedComposer = struct {
        decoration: presentation.Prompt,
        layout: composer_layout.Layout,
        editable_text: ?[]const u8 = null, // Folded, before terminal sanitization; absent for masks and modal choices.
    };

    fn wallSeconds(self: *const Ui) i64 {
        return @intCast(@divFloor(Io.Clock.real.now(self.io).toMilliseconds(), 1000));
    }

    fn promptDecoration(self: *const Ui, a: std.mem.Allocator, state: Connection.State, cols: usize, busy: bool) !presentation.Prompt {
        const view = self.display.view(self.clock_ms);
        return presentation.prompt(a, state.model, view.context, cols, .{
            .project_dir = state.project_dir,
            .busy = busy,
            .streaming = busy and view.streaming,
            .now_ms = self.clock_ms,
            .phase = @intCast(self.fast_step),
            .rate_band = view.rate_band,
            .reasoning_effort = view.reasoning_effort,
            .command = self.command_mode,
        });
    }

    fn prepareComposer(self: *Ui, a: std.mem.Allocator, state: Connection.State, cols: usize) !PreparedComposer {
        // Mask only genuinely sensitive or invalid slash arguments. Trailing
        // whitespace alone never hides anything, and ordinary /model
        // arguments stay visible and editable.
        const hidden_hint = hiddenCommandHint(self.editor.bytes.items);
        const visible = hidden_hint orelse try self.editor.displayText(a);
        const cursor = if (hidden_hint != null) visible.len else self.editor.displayOffset(self.editor.cursor);
        const prefix = try editorDisplay(a, visible[0..cursor]);
        const suffix = try editorDisplay(a, visible[cursor..]);
        const display_bytes = try std.mem.concat(a, u8, &.{ prefix, suffix });
        const decoration = try self.promptDecoration(a, state, cols, self.workingOnTask());
        // Modal authorization/secret layouts stay fixed. Idle LF debt first
        // obtains a single-row composer ACK even if a newer long draft arrived.
        const limit: usize = if (self.permission != null or self.stop_open or self.idle_breaks != 0) 1 else @min(composer_layout.max_rows, @max(1, self.size.rows -| 5));
        return .{
            .decoration = decoration,
            .layout = try composer_layout.layoutWithFirst(a, display_bytes, prefix.len, cols, cols -| text.width(decoration.plain), limit),
            .editable_text = if (hidden_hint == null) visible else null,
        };
    }

    // Only rows at a physical margin or touching a wrap need sidecar entries.
    // `index` is first in transcript/active-lines space, then in final wire order.
    const NativeRow = struct {
        index: usize,
        stream: *const body_stream.Body,
        source_row: usize,
        full: bool,
        wraps: bool,

        fn mark(list: *std.ArrayList(NativeRow), a: std.mem.Allocator, stream: *const body_stream.Body, source: usize, index: usize) !void {
            const rows = stream.visibleRows();
            if (source >= rows.len) return; // Synthetic limit diagnostic.
            const row = rows[source];
            const full = row.cells == stream.columnCount();
            // Only a predecessor in this render can participate in a native join.
            const continuation = source != 0 and rows[source - 1].soft_wrap;
            if (!full and !row.soft_wrap and !continuation) return;
            const wraps = if (row.soft_wrap and source + 1 < rows.len) blk: {
                const next = rows[source + 1];
                break :blk next.cells != 0 and (next.preview_continuation or
                    (row.start < row.end and row.end == next.start and next.start < next.end));
            } else false;
            try list.append(a, .{ .index = index, .stream = stream, .source_row = source, .full = full, .wraps = wraps });
        }

        fn joins(left: NativeRow, right: NativeRow) bool {
            return left.wraps and left.index + 1 == right.index and left.stream == right.stream and left.source_row + 1 == right.source_row;
        }
    };

    /// Compact only the structured row section. Anchor controls and the cursor /
    /// contraction suffix can contain their own CRLFs and are opaque here.
    fn nativeWire(out: *Io.Writer.Allocating, begin: usize, end: usize, marks: []const NativeRow) !void {
        const raw = out.written();
        var split = std.mem.splitSequence(u8, raw[begin..end], "\r\n");
        var at = begin;
        var index: usize = 0;
        var pending = marks;
        var join = false;
        while (split.next()) |line| : (index += 1) {
            if (index != 0 and !join) {
                @memcpy(out.writer.buffer[at..][0..2], "\r\n");
                at += 2;
            }
            join = false;
            var count = line.len;
            if (pending.len != 0 and pending[0].index == index) {
                if (pending[0].full) {
                    if (!std.mem.endsWith(u8, line, "\x1b[K")) return error.InvalidTailFrame;
                    count -= "\x1b[K".len;
                }
                join = pending.len > 1 and pending[0].joins(pending[1]);
                pending = pending[1..];
            }
            std.mem.copyForwards(u8, out.writer.buffer[at..][0..count], line[0..count]);
            at += count;
        }
        if (pending.len != 0) return error.InvalidTailFrame;
        std.mem.copyForwards(u8, out.writer.buffer[at..][0 .. raw.len - end], raw[end..]);
        out.shrinkRetainingCapacity(at + raw.len - end);
    }

    /// Restore borrowed ACKed rows at their original owned coordinates, ahead
    /// of any rows this frame appends, and count them as transcript so the tail
    /// advances past them. The rows stay owned restoration data, never replayed
    /// history, and leave `borrowed` empty.
    fn releaseBorrowedPrefix(
        a: std.mem.Allocator,
        out: *std.Io.Writer.Allocating,
        clear_end: usize,
        borrowed: *[]const []const u8,
        transcript_rows: *usize,
        marks: []NativeRow,
    ) !void {
        if (borrowed.*.len == 0) return;
        var rebuilt: std.Io.Writer.Allocating = .init(a);
        try rebuilt.writer.writeAll(out.written()[0..clear_end]);
        for (borrowed.*) |line| {
            try rebuilt.writer.writeAll(line);
            try rebuilt.writer.writeAll("\r\n");
        }
        try rebuilt.writer.writeAll(out.written()[clear_end..]);
        out.* = rebuilt;
        for (marks) |*mark| mark.index += borrowed.*.len;
        transcript_rows.* += borrowed.*.len;
        borrowed.* = &.{};
    }

    const TailBodyLayout = struct {
        a: std.mem.Allocator,
        physical: *std.ArrayList(NativeRow),
        active_marks: []const NativeRow,
        transcript_rows: usize,
        body_rows: usize,
        content_body_rows: usize,
        secret_lines: markdown.Rendered,
        show_thinking: bool,
        thinking_lines: []const []const u8,
        thinking_gap: usize,
        borrowed_count: usize,
        live_gap: usize,
        lines: []const []const u8,
    };

    fn drawTailBody(self: *Ui, writer: *Io.Writer, layout: TailBodyLayout) !usize {
        const body_rows = layout.body_rows;
        const content_body_rows = layout.content_body_rows;
        if (self.secret_mode) {
            const start = body_rows -| layout.secret_lines.lines.len;
            for (0..body_rows) |line| try putStyled(writer, 1 + line, if (line >= start and line - start < layout.secret_lines.lines.len) layout.secret_lines.lines[line - start] else "");
            self.frame_permission = null;
        } else if (layout.show_thinking) {
            // Latest reasoning row, without any title/prefix. This
            // window never borrows rows, so any borrowed ACKed prefix was
            // already restored above the tail before it resumes.
            const visible_rows = @min(reasoning_tail_rows, content_body_rows -| layout.thinking_gap);
            const start = layout.thinking_lines.len -| visible_rows;
            for (0..content_body_rows) |line| {
                const index = line -| layout.thinking_gap;
                try putStyled(writer, 1 + line, if (line >= layout.thinking_gap and index < visible_rows and start + index < layout.thinking_lines.len) layout.thinking_lines[start + index] else "");
            }
            self.frame_permission = null;
            self.frame_delivery_reasoning = visible_rows != 0 and layout.thinking_lines.len != 0;
            self.frame_delivery_shown = true;
        } else {
            // Bounded live draft: only its last rows that fit are written,
            // and new rows grow naturally below the owned footprint. This
            // is not a regenerated history window.
            const leading_gap = if (layout.borrowed_count == 0) layout.live_gap else 0;
            const content = layout.lines[leading_gap..];
            const content_rows = content_body_rows -| leading_gap;
            const start = content.len -| content_rows;
            for (layout.active_marks) |mark| {
                const source = layout.borrowed_count + mark.index;
                if (source < leading_gap + start or source - start >= content_body_rows) continue;
                var mapped = mark;
                mapped.index = layout.transcript_rows + (source - start);
                try layout.physical.append(layout.a, mapped);
            }
            for (0..content_body_rows) |line| {
                const index = line -| leading_gap;
                if (line < leading_gap) {
                    try putStyled(writer, 1 + line, "");
                } else if (start + index < content.len) {
                    if (leading_gap + start + index < layout.borrowed_count) {
                        // Already a complete, painted ACKed row. A second
                        // default-background EL would undo a user card's fill.
                        if (line != 0) try writer.writeAll("\r\n");
                        try writer.writeAll(content[start + index]);
                    } else try putStyled(writer, 1 + line, content[start + index]);
                } else {
                    // Retained footprint, not a content row. Use the existing
                    // padding sentinel so exit can reclaim it after frame ACK.
                    if (line != 0) try writer.writeAll("\r\n");
                    try writer.writeAll("\x1b[0m\x1b[K");
                }
            }
            self.frame_permission = null;
            self.frame_delivery_shown = true;
            return leading_gap + start;
        }
        return std.math.maxInt(usize);
    }

    const ComposerCursor = struct { offset: usize, rows_up: usize, rows: usize };

    fn drawComposer(self: *Ui, tail_out: *Io.Writer.Allocating, a: std.mem.Allocator, cols: usize, rows: usize, composer_rows: usize, prepared: ?PreparedComposer, modal: bool, placeholder: []const u8) !ComposerCursor {
        const writer = &tail_out.writer;
        var cursor_offset: usize = 0;
        var cursor_rows_up: usize = 0;
        var rendered_composer_rows: usize = 1;
        if (!modal and (self.secret_mode or self.secret_quarantine)) {
            // Only a bounded mask is copied to the frame; never format secret bytes.
            const masks: [64]u8 = @splat('*');
            const count = @min(self.secret.len, @min(masks.len, cols - 3));
            try putInputLine(writer, a, rows, "API key> ", masks[0..count], cols);
            cursor_offset = tail_out.written().len;
            try writer.print("\r\x1b[{d}C", .{@min(cols, count + 10) - 1});
        } else if (!modal and self.jobs != null) {
            const keys = " · ↑/↓ scroll · PgUp/PgDn · Esc/Ctrl+D";
            try putToneLine(writer, a, rows, switch (self.jobs.?.kind) {
                .usage => "Usage" ++ keys,
                .jobs => "Background jobs" ++ keys,
            }, cols, theme.accent);
            cursor_offset = tail_out.written().len;
            try writer.writeAll("\r");
        } else if (!modal and self.proxy_address_open) {
            // The endpoint editor owns the composer line while the submenu
            // stays visible; nothing is saved before a fresh full frame.
            const value = try editorDisplay(a, self.editor.bytes.items);
            try putInputLine(writer, a, rows, "Address> ", value, cols);
            cursor_offset = tail_out.written().len;
            const typed = try editorDisplay(a, self.editor.bytes.items[0..self.editor.cursor]);
            const column = @min(cols -| 1, text.width("Address> ") + text.width(typed));
            try writer.print("\r\x1b[{d}C", .{column -| 1});
        } else if (!modal and self.settings_open and !self.settingsQueryOpen()) {
            try putInputLine(writer, a, rows, "Settings> ", "", cols);
            cursor_offset = tail_out.written().len;
            try writer.print("\r\x1b[{d}C", .{@min(cols - 1, 10)});
        } else if (!modal and self.provider_open) {
            try putInputLine(writer, a, rows, "Provider> ", "", cols);
            cursor_offset = tail_out.written().len;
            try writer.print("\r\x1b[{d}C", .{@min(cols - 1, 10)});
        } else if (!modal and (self.settingsQueryOpen() or self.model_picker != null)) {
            const query = if (self.settingsQueryOpen()) &self.editor else &self.model_picker.?.query;
            const decorated: []const u8 = "Search> ";
            const prefix = try editorDisplay(a, query.bytes.items[0..query.cursor]);
            var start: usize = 0;
            var width = text.width(prefix);
            while (width > cols -| (decorated.len + 1) and start < prefix.len) {
                const cluster = text.nextCluster(prefix, start, 0);
                width -|= cluster.width;
                start = cluster.end;
            }
            const suffix = try editorDisplay(a, query.bytes.items[query.cursor..]);
            const end = fittingBytes(suffix, cols -| (decorated.len + width));
            const value = try std.fmt.allocPrint(a, "{s}{s}", .{ prefix[start..], suffix[0..end] });
            try putInputLine(writer, a, rows, decorated, value, cols);
            cursor_offset = tail_out.written().len;
            try writer.print("\r\x1b[{d}C", .{@min(cols, decorated.len + width + 1) - 1});
        } else {
            const composer = prepared.?;
            const decoration_width = text.width(composer.decoration.plain);
            const approval = self.permission != null and !self.stop_open;
            for (composer.layout.lines, 0..) |line, index| {
                const input_line = if (composer.layout.first_row + index == 0)
                    try std.fmt.allocPrint(a, "{s}{s}{s}", .{ composer.decoration.styled, line, placeholder })
                else
                    line;
                const drawn = if (approval)
                    try styledApprovalChoice(a, line, index, composer.layout.lines.len, self.permission.?.choice)
                else
                    input_line;
                try putStyled(writer, rows - composer_rows + 1 + index, drawn);
            }
            rendered_composer_rows = composer_rows;
            cursor_rows_up = composer_rows - 1 - composer.layout.cursor_row;
            cursor_offset = tail_out.written().len;
            try writer.writeAll("\r");
            if (cursor_rows_up != 0) try writer.print("\x1b[{d}A", .{cursor_rows_up});
            const absolute_cursor_row = composer.layout.first_row + composer.layout.cursor_row;
            const cursor_column = @min(cols - 1, (if (absolute_cursor_row == 0) decoration_width else 0) + composer.layout.cursor_column);
            if (cursor_column != 0) try writer.print("\x1b[{d}C", .{cursor_column});
        }
        return .{ .offset = cursor_offset, .rows_up = cursor_rows_up, .rows = rendered_composer_rows };
    }

    fn draw(self: *Ui) !void {
        // Cadence is measured from the start of this draw, so its own work is
        // already counted before the next ordinary frame may be staged.
        self.last_draw_ms = self.clock_ms;
        if (self.disconnect) |*d| d.staged = false;
        self.frame_suggestion = null;
        self.displayed_suggestion = null;
        self.pending_codex_generation = null;
        var painted_codex_generation: ?u64 = null;
        self.frame_codex_return = false;
        self.refreshStop();
        self.displayed_stop = null;
        self.frame_stop = null;
        self.refreshCommandMenu();
        try self.refreshDirectoryMenu();
        self.displayed_command_generation = null;
        self.frame_command_generation = null;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        var frame_records: std.ArrayList(FrameRecord) = .empty;
        errdefer self.discardFrameRecords(frame_records.items);
        const cols = self.size.chromeColumns();
        const native_width = self.natural_flow and self.terminal.exactPhysicalColumns(self.size.columns);
        var physical: std.ArrayList(NativeRow) = .empty;
        var active_marks: std.ArrayList(NativeRow) = .empty;
        const task_height = if (self.taskAreaMounted()) self.size.rows else 0;
        const state = self.connection.current();
        // current() may refresh borrowed projections during layout. Own the
        // visible job prefix before making any other connection call.
        // Preserve the compact, guarded caption for one job; expanded rows
        // use the same protected command previews as the read-only jobs list.
        const bg_jobs: []const background_status.Job = if (state.background.active_count == 1 and state.background.latest != null)
            &.{state.background.latest.?}
        else
            state.background.rows();
        const bg: BackgroundWindow = .{ .jobs = try a.dupe(background_status.Job, bg_jobs[0..@min(bg_jobs.len, task_height)]), .total = if (task_height == 0) 0 else state.background.active_count };
        const task_window = try TaskWindow.capture(self.allocator, state, self.task_top, task_height);
        errdefer self.allocator.free(task_window.rows);
        const window_title = if (state.project_dir) |dir| blk: {
            const base = std.fs.path.basename(dir);
            const name = if (base.len == 0) "/" else base;
            const previous = self.title_buf[0..self.title_len];
            if (std.mem.eql(u8, previous, name)) break :blk null;
            const safe = terminal_module.Terminal.safeTitle(name);
            break :blk if (std.mem.eql(u8, safe, previous)) null else safe;
        } else null;
        self.display.seed(state.initial_context);
        self.display.setEffort(state.reasoning_effort);
        const codex_surface = self.codex_open or self.codex_opening or self.codex_quarantine;
        const codex_return = self.codex_quarantine and !self.codex_open and !self.codex_opening;
        if (self.jobs != null and !self.jobsContextCurrent()) self.closeJobs();
        const jobs_visible = self.jobs != null and self.permission == null and !self.stop_open and !codex_surface;
        const normal_composer = !jobs_visible and !codex_surface and !self.secret_mode and !self.secret_quarantine and !self.settings_open and !self.provider_open and self.model_picker == null;
        const empty_rendered: markdown.Rendered = .{ .lines = &.{}, .total_lines = 0, .truncated = false };
        const approval_lines = if (self.permission) |permission| try markdown.render(a, permission.description, .{ .columns = @max(1, cols), .max_lines = null, .markdown = false }) else empty_rendered;
        if (self.permission) |*permission| {
            permission.clipped = permission.clipped or approval_lines.truncated or approval_lines.total_lines > approval_lines.lines.len;
            if (permission.clipped) permission.choice = .deny;
        }
        const queue_snapshot = self.queueSnapshot();
        const confirmation_visible = !self.secret_mode and !self.secret_quarantine and !codex_surface;
        const modal_text: ?[]const u8 = if (!confirmation_visible) null else if (self.stop_open) blk: {
            const title = try std.fmt.allocPrint(a, "{s} | Steering {d} FollowUp {d}", .{ if (self.busy) "Task running" else "Task ended", queue_snapshot.steering, queue_snapshot.follow_up });
            const safe: []const u8 = if (self.stop_danger) "Continue" else "> Continue";
            const danger: []const u8 = if (self.stop_danger) "> Stop and clear" else "Stop and clear";
            break :blk try std.fmt.allocPrint(a, "{s}: [{s} / {s}]", .{ title, safe, danger });
        } else if (self.permission) |permission| blk: {
            // One line when both choices fit; otherwise one choice per row.
            // Labels carry their own padding so the inverse block never moves
            // the measured text.
            break :blk if (permission.clipped)
                try a.dupe(u8, approval_deny_label)
            else if (approval_allow_label.len + 2 + approval_deny_label.len <= cols)
                try std.fmt.allocPrint(a, "{s}  {s}", .{ approval_allow_label, approval_deny_label })
            else
                try std.fmt.allocPrint(a, "{s}\n{s}", .{ approval_allow_label, approval_deny_label });
        } else null;
        var modal_fits = false;
        var prepared: ?PreparedComposer = if (modal_text) |value| blk: {
            const layout = try composer_layout.layout(a, value, value.len, cols, 3);
            modal_fits = layout.total_rows <= 3 and layout.total_rows <= self.size.rows -| 4;
            if (modal_fits) break :blk .{ .decoration = .{ .plain = "", .styled = "" }, .layout = layout };
            const fallback = "Resize to confirm";
            break :blk .{ .decoration = .{ .plain = "", .styled = "" }, .layout = try composer_layout.layout(a, fallback, fallback.len, cols, 1) };
        } else if (normal_composer) try self.prepareComposer(a, state, cols) else null;
        var composer_rows: usize = if (prepared) |value| value.layout.lines.len else 1;
        self.frame_expand_editor = false;
        var out: std.Io.Writer.Allocating = .init(a);
        var tail_out: std.Io.Writer.Allocating = .init(a);
        var writer: *Io.Writer = &out.writer;
        self.displayed_permission = null;
        self.displayed_permission_choice = null;
        self.frame_permission = null;
        self.frame_permission_choice = null;
        // This frame's delivery proof starts empty; only a written row can
        // promote it, and only `finishFrame` may publish it.
        self.frame_delivery_shown = false;
        self.frame_delivery_reasoning = false;

        const scan = self.recordScan();
        const pending_transcript = for (self.records.items[scan.start..]) |record| {
            if (record.kind != .reasoning and !record.output) break true;
        } else false;
        const release_idle = !codex_surface and !self.tail_effort_hint and self.tail_task_rows == 0 and self.tail_activity_extra == 0 and self.idleBreaksDrawable() and !pending_transcript and !self.abandon_tail and
            self.tail_snapshot != null and (self.tail_bottom or self.tail_relative) and self.tail_height != 0 and self.tail_composer_rows == 1 and self.tail_cursor_rows_up == 0 and
            self.tail_size.columns == self.size.columns and self.tail_size.rows == self.size.rows;
        const break_count: u16 = if (release_idle) @min(256, self.idle_breaks) else 0;

        // Reclaim only our last complete live tail, never the user's earlier rows.
        // Batch visible presentation as well as writes: large canonical commits
        // must scroll, and row-by-row correctness alone still exposes mid-frame
        // footer/body states. Unsupported terminals retain the same safe diffs.
        try writer.writeAll(terminal_module.sync_begin ++ "\x1b[?25l\r");
        if (window_title) |name| try writer.print("\x1b]2;{s}\x07", .{name});
        var idle_prompt: []const u8 = "";
        if (release_idle) {
            // Repair the old composer before releasing it: Ctrl-U/backspace and
            // Enter may share a read batch after a nonempty draft was ACKed.
            // Only the prompt, never that now-deleted draft, becomes history.
            const decoration = try self.promptDecoration(a, state, cols, false);
            idle_prompt = try std.fmt.allocPrint(a, "{s}{s}\x1b[K", .{ decoration.styled, theme.reset });
            try writer.writeAll(idle_prompt);
            // Entry is the ACKed composer's bottom row, not the tail's top.
            // Each LF advances exactly one native row; the final composer uses
            // today's draft, including text received after the empty Enter.
            for (0..break_count) |i| {
                if (i != 0) try writer.writeAll(idle_prompt);
                try writer.writeAll("\r\n");
            }
        } else if (self.abandon_tail or (self.tail_height != 0 and
            (!(self.tail_bottom or self.tail_relative) or self.tail_size.columns != self.size.columns or self.tail_size.rows != self.size.rows)))
        {
            // Unknown geometry owns no old coordinates. The fresh frame below
            // establishes a new anchor without reclaiming the old tail.
        } else if (self.tail_height != 0) {
            const top_distance = (self.tail_height - 1) -| self.tail_cursor_rows_up;
            if (top_distance != 0) try writer.print("\x1b[{d}A", .{top_distance});
            // Replace each owned row once, without exposing a whole-tail blank
            // pass. Transcript rows plus the new tail cover the old footprint;
            // rows the frame no longer needs are contracted after it.
            try writer.writeAll("\r");
        }

        self.frame_clear_end = out.written().len;
        const history_valid = !self.abandon_tail and (self.tail_bottom or self.tail_relative) and self.tail_size.columns == self.size.columns and
            self.tail_size.rows == self.size.rows and self.menu_history != null;
        var above: []const []const u8 = if (history_valid) self.menu_history.?.above else &.{};
        const loans: []const []const u8 = if (history_valid and !release_idle) self.menu_history.?.borrowed else &.{};
        const old_editor_loan = if (loans.len != 0) loans[0..self.menu_history.?.editor_loan] else loans;
        var borrowed = loans[old_editor_loan.len..];
        const old_shown = if (borrowed.len != 0) self.menu_history.?.editor_shown else 0;

        // Native scrollback is an appendable document, not a sliding window.
        // Completed records are released once and never regrouped, re-laid out
        // or replayed here; only the still-mutable tail joins `lines`.
        var lines: std.ArrayList([]const u8) = .empty;
        const flow_allowed = self.size.rows >= 7 and cols >= 8 and
            self.permission == null and !jobs_visible and self.resume_picker == null and self.model_picker == null and !self.provider_open and !self.settings_open and
            !self.commandMenuVisible() and !self.stop_open and !self.secret_mode and !self.secret_quarantine;
        // Editing is a reversible crop, not progress of the response. Keep
        // the same stream retirement budget as the single-row composer.
        const reversible_editor = self.natural_flow and normal_composer and modal_text == null;
        // The exact task page is fitted after status, body and queue layout.
        // Reserve a bounded footprint already when deciding stream retirement.
        const activity_regions = @as(usize, @intFromBool(bg.total != 0)) + @intFromBool(task_height != 0 and task_window.total != 0);
        const task_reserve = @min(task_height -| composer_rows, task_window.footprint(task_height -| composer_rows) + bg.desired() + activity_regions);
        const mutable_rows = @max(1, self.size.rows -| (3 + composer_rows + task_reserve));
        const single_mutable = if (reversible_editor) @max(1, self.size.rows -| (4 + task_window.footprint(task_height -| 1) + bg.desired())) else mutable_rows;
        var flow_continuation = false;
        var open_native_body = false;
        var preview_notice: ?*Record = null;
        var canonical_output = false;
        var divider: ?DividerCut = null; // Offset within the new committed bytes.
        var transcript_rows: usize = 0;
        const startup_adjacent = if (self.startup) |*line| line.adjacent else false;
        var previous_kind: ?Kind = scan.previous_kind orelse if (startup_adjacent) @as(?Kind, .notice) else null;
        const spilled_stage = flow_allowed and self.draft == null and !codex_surface and self.spillStagePage();
        for (self.records.items[scan.start..self.stageStart()], scan.start..) |*record, index| {
            if (@import("builtin").is_test) self.draw_record_visits += 1;
            if (record.kind == .reasoning) continue;
            const drafting = self.draft == index;
            if ((record.output or record.resume_divider == .printed) and !drafting) {
                previous_kind = record.kind;
                continue;
            }
            if (record.preview != .none and (open_native_body or
                (record.preview == .resume_blocked and self.draft != null and self.draft.? < index)))
            {
                // Keep a refusal behind its unfinished body even before the
                // first native prefix; show its first row in the existing slot.
                // A background receipt still gets a turn for its real ACK.
                if (preview_notice == null or preview_notice.?.delivery_complete or
                    (preview_notice.?.preview == .resume_blocked and !record.delivery_complete)) preview_notice = record;
                continue;
            }
            // Only the current draft can receive later text chunks. A static
            // or committed body needs EOF before its final rows can drain.
            if (!drafting) if (record.stream) |stream| {
                if (!stream.finished) {
                    record.invalidate();
                    try stream.finish();
                }
            };
            try frame_records.append(a, .{ .record_id = record.id, .generation = record.stream_generation });
            const frame_record = &frame_records.items[frame_records.items.len - 1];
            const native = native_width and record.stream != null;
            const body_columns = if (native) self.size.columns else @max(1, cols);
            try record.layout(self.allocator, body_columns);
            var drain_table_prefix = false;
            if (drafting and flow_allowed) if (record.stream) |stream| {
                if (stream.waiting_table) |start| {
                    drain_table_prefix = self.tableWaitBlocksAdmission(record, start);
                    if (drain_table_prefix and stream.abandonWaitingTable()) {
                        record.invalidate();
                        try record.layout(self.allocator, body_columns);
                    }
                }
            };
            const heading = if (record.interrupted) "Interrupted response — preview" else if (record.excerpt) "Display excerpt" else "";
            // Body records keep no full-prefix copy: rows below the ACKed
            // written cursor were retired by the Body and no longer exist, so
            // this frame writes only uncommitted rows. Batched/static records
            // keep the existing shared-prefix path.
            const stream_record = record.stream != null;
            var prefix: usize = 0;
            if (!stream_record and record.flow_prefix != null) {
                if (record.flowMatches(@max(1, cols))) {
                    prefix = record.flow_prefix.?.rowCount();
                } else if (self.permission == null and (!drafting or flow_allowed)) {
                    // Do not clear/replay native history as Pi's regular renderer
                    // can do. A revised/reflowed preview is explicitly superseded.
                    try putToneLine(writer, a, 1, "Response revised — earlier stream preview above", cols, theme.muted);
                    try writer.writeAll("\r\n");
                    transcript_rows += 1;
                    _ = try record.stageFlow(self.allocator, 0);
                }
            }
            // An approval is a reversible overlay, not a transcript advance.
            // Defer unseen canonical rows until it closes; otherwise opening a
            // full-height preview can scroll away the context it must restore.
            const finalized = cols >= 8 and !record.output and !drafting and self.permission == null;
            var stop = prefix;
            if (record.stream) |stream| {
                // An already displayed body can be temporarily cropped. Unseen
                // output still needs the real viewport budget: otherwise a new
                // delivery fence could wait forever behind an unchanged editor.
                const keep = if (record.delivery_visible >= stream.visibleSourceEnd()) single_mutable else mutable_rows;
                stop = if (finalized or drain_table_prefix) stream.releaseLimit(stream.visibleRows().len) else if (drafting and flow_allowed) stream.releaseAboveTail(keep) else 0;
                record.pending_stream_rows = stop;
            } else {
                if (drafting and flow_allowed) {
                    const wanted = @max(prefix, record.lines.len -| single_mutable);
                    if (wanted > prefix and try record.stageFlow(self.allocator, wanted)) stop = wanted;
                }
                if (finalized) stop = record.lines.len;
            }
            var gap_wanted = if (stream_record) record.stream_written == 0 else prefix == 0;
            if (stream_record and record.stream_revised and (finalized or stop > prefix)) {
                // A real revision superseded released preview rows. Explain it
                // once, then re-open the transcript with exactly one gap.
                try putToneLine(writer, a, 1, "Response revised — earlier stream preview above", cols, theme.muted);
                try writer.writeAll("\r\n");
                transcript_rows += 1;
                record.stream_revised = false;
                gap_wanted = true;
            }
            if (finalized or stop > prefix) {
                if (gap_wanted) {
                    if (previous_kind) |prior| if (prior != .tool or record.kind != .tool) {
                        try putStyled(writer, 1, "");
                        try writer.writeAll("\r\n");
                        transcript_rows += 1;
                    };
                }
                if (heading.len != 0 and (gap_wanted or finalized)) {
                    try putToneLine(writer, a, 1, heading, cols, theme.muted);
                    try writer.writeAll("\r\n");
                    transcript_rows += 1;
                }
                for (record.lines[prefix..stop], prefix..) |line, source| {
                    if (native) try NativeRow.mark(&physical, a, record.stream.?, source, transcript_rows);
                    if (record.kind.userCard()) {
                        // Clear the old prompt's used length at column zero, but
                        // leave unprinted cells neutral until the glyphs exist.
                        // Only then color the unwritten suffix (BCE, no spaces).
                        try writer.print(theme.reset ++ "\x1b[K{s}" ++ theme.user_background ++ "\x1b[K" ++ theme.reset, .{line});
                    } else {
                        if (record.resume_divider == .pending and self.natural_flow and finalized and physical.items.len == 0 and line.len != 0) {
                            // putStyled emits reset + line + reset/EL. Count the
                            // glyphs, not the later controls or decorative gap.
                            const glyph_end = text.styledGlyphEnd(line);
                            if (glyph_end != 0) divider = .{ .id = record.id, .end = out.written().len - self.frame_clear_end + theme.reset.len + glyph_end };
                        }
                        try putStyled(writer, 1, line);
                    }
                    try writer.writeAll("\r\n");
                    transcript_rows += 1;
                }
                if (finalized) {
                    record.pending_output = true;
                    canonical_output = true;
                    if (!stream_record) _ = try record.stageFlow(self.allocator, 0);
                }
                prefix = stop;
            }
            frame_record.tail_line_start = lines.items.len;
            if (stream_record and record.lines.len == 0 and flow_allowed and record.stream.?.hasMetadataProgress())
                frame_record.metadata_staged = true;
            if (drafting or (finalized and stream_record and record.stream.?.limit != .none)) {
                const begin = prefix;
                if (begin == 0 and !(stream_record and record.stream_written != 0)) {
                    if (previous_kind) |prior| if (prior != .tool or record.kind != .tool) try lines.append(a, "");
                    if (heading.len != 0) {
                        const headings = try markdown.render(a, heading, .{ .columns = @max(1, cols), .max_lines = 32, .markdown = false, .tone = .muted });
                        try lines.appendSlice(a, headings.lines);
                    }
                }
                // The record's own rows start here; the leading gap/heading above
                // are layout decoration and never stand in for source rows.
                frame_record.tail_line_start = lines.items.len;
                if (native) {
                    for (begin..record.lines.len) |source| try NativeRow.mark(&active_marks, a, record.stream.?, source, lines.items.len + (source - begin));
                }
                try lines.appendSlice(a, record.lines[begin..]);
                // A finalized limited stream's tail is only a diagnostic, not
                // proof that its retained source was completely delivered.
                frame_record.tail_rows = if (drafting) lines.items.len - frame_record.tail_line_start else 0;
                if (begin != 0 or (stream_record and record.stream_written != 0)) flow_continuation = true;
            }
            // Display proof candidates, captured while this frame's render is
            // still pinned. Which of them survives is decided by the tail crop
            // below (a modal/crop never counts as visible).
            if (stream_record) {
                const stream = record.stream.?;
                if ((record.stream_written != 0 or stop != 0) and
                    (!finalized or stop < stream.visibleRows().len or stream.pendingBytes() != 0)) open_native_body = true;
                frame_record.stream_full_end = stream.visibleSourceEnd();
                frame_record.stream_prefix_end = bodyShownEnd(stream, stop);
                frame_record.visible_source_end = if (finalized) frame_record.stream_prefix_end else 0;
                frame_record.visible_complete = finalized and stream.limit == .none and
                    stop == stream.visibleRows().len and stream.pendingBytes() == 0 and
                    frame_record.stream_prefix_end == stream.acceptedSourceEnd();
            } else {
                frame_record.visible_complete = finalized;
            }
            frame_record.stream_rows = record.pending_stream_rows;
            frame_record.output_candidate = record.pending_output;
            frame_record.flow_change = record.pending_flow_change;
            frame_record.flow_prefix = record.pending_flow_prefix;
            frame_record.flow_layout_valid = record.pending_flow_layout_valid;
            record.pending_flow_prefix = null;
            record.pending_flow_change = false;
            record.pending_flow_layout_valid = false;
            previous_kind = record.kind;
        }
        // A real transcript advance releases the borrowed prefix at its original
        // document coordinates before committing new rows. A menu-only redraw
        // instead keeps it reversible (no scrollback duplication).
        const committed_rows = transcript_rows;
        const committed_bytes = out.written()[self.frame_clear_end..];
        const prior_visible = borrowed;
        if (committed_rows != 0) try releaseBorrowedPrefix(a, &out, self.frame_clear_end, &borrowed, &transcript_rows, physical.items);
        var active_tool_line: ?usize = null;
        // At most three calls. Measure actual rows so paging through a batch's
        // children selects that call, never an off-page neighbor.
        var waiting_rows: [tool_window]?struct { entry: tool_views_module.Entry, first: usize, end: usize } = @splat(null);
        const ordinary_frames = frame_records.items.len;
        var failure_line: usize = 0;
        var batch_visible = false;
        {
            const detached_active = if (self.active_tool) |active| if (active.display_key) |identity| self.tool_views.get(identity) == null else true else false;
            if (self.stageCount() != 0 or self.tool_views.entries.items.len != 0 or detached_active) {
                if (previous_kind) |prior| if (prior != .tool) try lines.append(a, "");
                failure_line = lines.items.len;
                const pending = self.tool_views.entries.items.len + @intFromBool(detached_active);
                const settled = @min(self.stage_ordinary, tool_window - @intFromBool(pending != 0));
                const views = @min(pending, tool_window - settled);
                for (self.stage_ids[self.stage_ordinary - settled .. self.stage_ordinary]) |id| {
                    const row = &self.records.items[self.record_index.get(id).?];
                    try row.layout(self.allocator, @max(1, cols));
                    batch_visible = batch_visible or row.batch != null;
                    // Same logical tail coordinates as draft rows. Final crop
                    // (including popups) resolves visibility; an ACKed sparse
                    // diff establishes the same physical tail as a full write.
                    try frame_records.append(a, .{
                        .record_id = id,
                        .generation = row.stream_generation,
                        .tail_line_start = lines.items.len,
                        .tail_rows = row.lines.len,
                    });
                    try lines.appendSlice(a, row.lines);
                }
                const view_limit = views - @intFromBool(detached_active);
                var view_start = if (self.tool_views.ready_count != 0) 0 else self.tool_views.entries.items.len -| view_limit;
                if (self.active_tool) |active| if (active.display_key) |identity| {
                    for (self.tool_views.entries.items, 0..) |entry, i| if (identity.eql(entry.key)) {
                        view_start = i;
                        break;
                    };
                };
                const view_end = @min(self.tool_views.entries.items.len, view_start + view_limit);
                for (self.tool_views.entries.items[view_start..view_end], 0..) |entry, slot| {
                    const first = lines.items.len;
                    const batch = self.waitingBatch(entry);
                    const running = if (self.active_tool) |active| if (active.display_key) |identity| identity.eql(entry.key) else false else false;
                    if (running) {
                        active_tool_line = lines.items.len;
                        batch_visible = batch_visible or self.active_tool.?.caption.batch != null;
                        try self.appendActiveCommand(a, &lines, @max(1, cols));
                    } else if (batch) |group| {
                        batch_visible = true;
                        try appendBatchLines(a, &lines, entry.tool_number, group, @max(1, cols), null, 0, .pending, null);
                    } else try lines.append(a, try self.waitingCommand(a, entry, @max(1, cols)));
                    if (self.active_tool == null) {
                        var painted = entry;
                        painted.caption.batch = batch;
                        waiting_rows[slot] = .{ .entry = painted, .first = first, .end = lines.items.len };
                    }
                }
                if (detached_active) {
                    active_tool_line = lines.items.len;
                    batch_visible = batch_visible or self.active_tool.?.caption.batch != null;
                    try self.appendActiveCommand(a, &lines, @max(1, cols));
                }
            }
        }
        const reasoning = if (!self.reasoningReplaced()) self.reasoning else null;
        const thinking = if (self.stageCount() == 0) reasoning else null;
        var thinking_lines: []const []const u8 = &.{};
        var stage_reasoning_frame: ?usize = null;
        if (reasoning) |index| {
            const record = &self.records.items[index];
            if (!record.output) {
                // The thinking window is a real display obligation while it is
                // active: it is replaced by UX rules, never ignored silently.
                try record.layout(self.allocator, @max(1, cols));
                const latest = record.lines[record.lines.len -| reasoning_tail_rows..];
                const start = lines.items.len;
                if (thinking != null) {
                    thinking_lines = latest;
                } else if (latest.len != 0) {
                    // One transient row after the tool window, not another call.
                    // The ordinary stage crop/page also applies to its frame entry.
                    try lines.appendSlice(a, latest);
                    stage_reasoning_frame = frame_records.items.len;
                }
                try frame_records.append(a, .{
                    .record_id = record.id,
                    .generation = record.stream_generation,
                    .reasoning = true,
                    .tail_line_start = start,
                    .tail_rows = lines.items.len - start,
                });
            }
        }
        // Transient reasoning follows the transcript without committing a gap
        // or reasoning text to scrollback. Its gap does not consume the latest row.
        const thinking_gap: usize = @intFromBool(thinking != null and thinking_lines.len != 0 and previous_kind != null);
        // A live draft already has one leading gap in lines. Keep it outside
        // the scrollable slice so a long draft cannot clip it next to the user.
        const live_gap: usize = @intFromBool(!flow_continuation and lines.items.len != 0 and lines.items[0].len == 0);
        const secret_destination = if (self.secret_mode) blk: {
            if (self.secret_provider) |id| break :blk try std.fmt.allocPrint(a, "API key for {s}\nBase URL: {s}\nSaved locally only; /model activates the saved key", .{ id.label(), id.baseUrl() });
            const secret_state = self.connection.current();
            if (secret_state.model.len == 0) break :blk try std.fmt.allocPrint(a, "API key for current endpoint\nBase URL: {s}\nEnter saves locally; no network request is made here", .{secret_state.base_url});
            break :blk try std.fmt.allocPrint(a, "API key for model {s}\nBase URL: {s}\nEnter saves locally; no network request is made here", .{ secret_state.model, secret_state.base_url });
        } else "";
        const secret_lines = if (self.secret_mode) try markdown.render(a, secret_destination, .{ .columns = @max(1, cols), .max_lines = 8, .markdown = false }) else empty_rendered;
        // The question already contains queue counts. Keep unrelated persistent
        // notices, but do not repeat the stop confirmation or queue summary.
        const modal_hint = if (modal_text != null) try self.hint(a, state) else "";
        var hint_line: []const u8 = if (codex_surface) blk: {
            if (self.notice.kind == .quiet or self.notice.kind == .waiting)
                break :blk if (codex_return) "" else "Esc cancels";
            if (codex_return and state.codex_login.status == .failed and self.notice.kind == .codex_failure) break :blk self.notice.text;
            if (self.notice.kind == .callback_hint) break :blk self.notice.text;
            break :blk if (codex_return) "Login closed" else "Esc cancels";
        } else if (modal_text == null) try self.hint(a, state) else if (self.stop_open and self.notice.kind == .confirm_stop) "" else modal_hint;
        const has_activity = activity_regions != 0;
        const suggestion = self.suggestionFrame(state);
        const generating = suggestion != null and suggestion.?.status == .generating;
        var effort_hint = false;
        var hint_tone: []const u8 = theme.muted;
        const suggestion_label = "Suggestion ";
        self.refreshDisconnect();
        const confirming_disconnect = self.disconnect != null;
        if (confirming_disconnect) {
            hint_line = if (cols >= disconnect_hint.len) disconnect_hint else if (cols >= disconnect_short.len) disconnect_short else "^D again";
        } else if (generating) {
            hint_line = try std.fmt.allocPrint(a, suggestion_label ++ "{s}", .{activity.spinner(self.clock_ms)});
        } else if (flow_allowed and !codex_surface and modal_text == null and hint_line.len == 0) {
            const flash = if (self.idle_breaks == 0) self.flashingEffort() else null;
            if (flash) |level| {
                hint_line = try std.fmt.allocPrint(a, "Thinking: {s}", .{level});
                hint_tone = theme.effortColor(self.effort_flash.?.level);
                effort_hint = true;
            }
        }
        self.status_spinner_visible = false;
        const status_rows: usize = @intFromBool(hint_line.len != 0);
        const menu_visible = !codex_surface and !release_idle and self.commandMenuVisible();
        const modal_overlay = jobs_visible or self.codex_open or self.stop_open or self.permission != null or menu_visible or
            self.resume_picker != null or self.model_picker != null or self.provider_open or self.settings_open;
        const ordinary_editor = reversible_editor and !modal_overlay;
        // A loan may cover only previously ACKed rows. When the new batch cannot
        // stay fully visible alongside the expanded draft (or has native wraps
        // which MenuHistory cannot retain), publish it at ordinary geometry first.
        // The next fresh draw can then borrow the actual post-commit suffix.
        const queue_space = @min(3, queue_snapshot.preview_count) + @as(usize, @intFromBool(queue_snapshot.preview_count != 0));
        const occupied = committed_rows + lines.items.len + composer_rows + 1 + status_rows + task_reserve + queue_space;
        const retain_commit = divider == null and physical.items.len == 0 and thinking == null and
            occupied + self.stageFailures().len <= self.size.rows and self.failurePage(self.size.rows - occupied).ids.len == self.stageFailures().len;
        if (ordinary_editor and old_editor_loan.len != 0 and composer_rows > 1 and committed_rows != 0 and !retain_commit) {
            const layout = &prepared.?.layout;
            layout.first_row += layout.cursor_row;
            layout.lines = layout.lines[layout.cursor_row..][0..1];
            layout.cursor_row = 0;
            composer_rows = 1;
            self.frame_expand_editor = true;
        }
        if (old_shown != 0 and committed_rows == 0 and ordinary_editor and composer_rows == 1) {
            var shown = borrowed[0..old_shown];
            try releaseBorrowedPrefix(a, &out, self.frame_clear_end, &shown, &transcript_rows, physical.items);
            borrowed = borrowed[old_shown..];
        }
        // Hide only a previously ACKed idle hint. A newly published diagnostic
        // gets its own row even if an empty Enter arrived in the same batch.
        const hint_hash = std.hash.Wyhash.hash(0, hint_line);
        const compact_single = !generating and !has_activity and ((release_idle and !self.idle_notice_barrier and self.tail_hint_hash == hint_hash) or
            ((self.compact_composer and self.compact_hint_hash == hint_hash) and
                !self.busy and self.permission == null and !self.stop_open and !self.settings_open and
                !jobs_visible and !self.provider_open and !self.codex_open and self.resume_picker == null and self.model_picker == null and !self.commandMenuVisible() and
                !self.secret_mode and !self.secret_quarantine and thinking == null));
        const compact = compact_single and (release_idle or composer_rows == 1);
        // The separator row is footprint, so it exists only while there is
        // something above it to separate: mutable body, an approval/secret
        // panel, pending reasoning, a candidate/menu popup, or canonical rows
        // released above this tail. Initial entry has none of these and writes
        // the composer alone at the terminal's existing row.
        const popup_requested = jobs_visible or self.codex_open or self.stop_open or self.settings_open or self.provider_open or
            self.resume_picker != null or self.model_picker != null or (!release_idle and self.commandMenuVisible()) or
            (self.permission == null and queue_snapshot.preview_count != 0);
        const above_content = for (above) |line| {
            if (!std.mem.eql(u8, line, "\x1b[0m\x1b[K")) break true;
        } else startup_adjacent;
        // Restoring known blank borrowed rows does not create body content.
        const borrowed_content = for (loans) |line| {
            if (!std.mem.eql(u8, line, "\x1b[0m\x1b[K")) break true;
        } else false;
        const body_present = preview_notice != null or lines.items.len != 0 or self.stageFailures().len != 0 or borrowed_content or transcript_rows != 0 or above_content or
            self.permission != null or self.secret_mode or thinking != null or popup_requested;
        // 底部布局（从上到下）：正文/弹窗 → 后台命令 → 子任务 → 主状态 → 输入框。
        // 两个任务区共用输入框上方的边界：有主状态就用状态行，没有就只留一行空白。
        // 任务都收起后恢复普通编辑器间距。完成通知占自己的行，不能借用这行空白。
        const ordinary_gap = !compact and body_present and modal_text == null;
        const separator: usize = @intFromBool(ordinary_gap and (!has_activity or preview_notice != null));
        const activity_gap: usize = @intFromBool(has_activity and hint_line.len == 0);
        const chrome_rows = if (compact) @as(usize, 1) else composer_rows + separator + activity_gap + status_rows;
        // The leading gap is decoration, not the live row it precedes.
        const body_gap = if (thinking != null) thinking_gap else if (borrowed.len == 0 and (lines.items.len > live_gap or self.stageFailures().len != 0)) live_gap else 0;
        var body_reserve = @as(usize, @intFromBool(body_present)) + body_gap + @intFromBool(stage_reasoning_frame != null);
        const pending_failures = self.stageFailures();
        if ((bg.total != 0 or (stage_reasoning_frame != null and self.stage_ordinary == 0)) and pending_failures.len != 0) {
            // failurePage only admits complete calls, after existing foreground
            // rows and the prior-conversation row. Protect just the newest call;
            // if it cannot fit even without jobs, keep the short-screen layout.
            const newest = &self.records.items[self.record_index.get(pending_failures[pending_failures.len - 1]).?];
            const needed = lines.items.len + @intFromBool(previous_kind != null) + newest.commandRowCount();
            if (needed <= task_height -| (chrome_rows + queue_space)) body_reserve = @max(body_reserve, needed);
        }
        const base_reserved = chrome_rows + queue_space + body_reserve;
        const region_budget = task_height -| base_reserved;
        // A running child's detail belongs to the same entry as its name.
        // Prefer one complete entry per region over a decorative blank.
        const child_min = if (task_height != 0 and task_window.total != 0) taskHeight(task_window.row(@min(self.task_top, task_window.total - 1))) else 0;
        const spare = region_budget -| (child_min + @intFromBool(bg.total != 0));
        const body_activity_gap: usize = @intFromBool(has_activity and body_present and spare != 0);
        const between_lists: usize = @intFromBool(activity_regions == 2 and spare > body_activity_gap);
        const region_gaps = body_activity_gap + between_lists;
        const activity_room = region_budget - region_gaps;
        // When both lists overflow, leave each part of the viewport; if one
        // needs less than its share, the other can use the spare rows.
        const child_share = @min(task_window.footprint(activity_room), (activity_room + 1) / 2);
        const bg_rows = @min(bg.desired(), activity_room - child_share);
        const task_reserved = base_reserved + bg_rows + region_gaps;
        const band = task_window.fit(task_height -| task_reserved, self.task_top);
        var task_lines = band.lines(task_window);
        const task_rows = band.count();
        const activity_rows = bg_rows + task_rows + region_gaps;
        const footer_rows = activity_rows + chrome_rows;
        const body_limit = self.size.rows -| footer_rows;
        const candidate_menu = jobs_visible or menu_visible or self.settings_open or self.provider_open or self.model_picker != null or self.resume_picker != null;
        // The popup gap is not a transcript row. When there is no ACKed
        // prefix to restore, leave the last native row in the viewport too:
        // an exit cannot move the cursor backward into terminal scrollback.
        const protect_native = startup_adjacent and candidate_menu and modal_text == null and above.len == 0 and loans.len == 0;
        const candidate_limit = body_limit -| 1 -| @intFromBool(protect_native);
        const model_state = state;
        const job_rows = if (jobs_visible) try self.jobs.?.rows(self.allocator, cols, candidate_limit) else &.{};
        const resume_rows = if (self.resume_picker) |*picker| try resume_picker_module.rows(a, picker, cols, candidate_limit, state.project_dir, self.clock_ms) else resume_picker_module.Rows{};
        const picker_rows = if (self.model_picker) |*picker| try picker.rowsWithProviders(a, model_state.selection_name orelse model_state.model, model_state.context_limit, model_state.models, cols, candidate_limit, .{ .current = model_state.context_official, .models = model_state.model_context_official }, model_state.model_disabled, model_state.model_providers) else picker_module.Rows{ .lines = &.{}, .can_confirm = false };
        if (self.model_picker) |*picker| try picker.captureChoice(a, picker_rows.selected_choice);
        const provider_rows = if (self.provider_open) try provider_picker_module.rows(a, self.provider_picker, self.provider_choices, state.configured_providers, cols, candidate_limit) else provider_picker_module.Rows{ .lines = &.{} };
        self.frame_provider_generation = null;
        const settings_snapshot: settings_menu_module.Snapshot = .{
            .image_enabled = state.image_enabled,
            .image_model = state.image_model,
            .suggestion_model = state.suggestion_model,
            .proxy_configured = state.proxy_configured,
            .proxy_address = state.proxy_address,
            .proxy_port = state.proxy_port,
            .proxy_model_count = state.proxy_models.len,
            .global_settings_available = state.global_settings_available,
            .limits = state.limits,
        };
        var settings_rows = if (self.settings_open and self.settings_value_picker != null) try settings_value_module.rows(a, self.settings_menu, self.settings_value_picker.?, cols, candidate_limit) else if (self.settings_open and self.proxy_open) try proxy_picker_module.rows(a, self.settings_menu, state.models, state.model_providers, state.proxy_models, state.proxy_configured, state.proxy_address, state.proxy_port, self.editor.bytes.items, cols, candidate_limit) else if (self.settings_open and self.proxy_sub_open) try settings_menu_module.proxyRows(a, self.settings_menu, settings_snapshot, cols, candidate_limit) else if (self.settings_open and self.settingsModelOpen()) try settings_model_module.rows(a, self.settings_menu, self.settingsFallback(), self.settingsModels(state), state.model_providers, self.editor.bytes.items, cols, candidate_limit) else if (self.settings_open) try settings_menu_module.rows(a, self.settings_menu, settings_snapshot, cols, candidate_limit) else settings_menu_module.Rows{ .lines = &.{} };
        if (self.settings_value_picker) |picker| {
            settings_rows.can_confirm = settings_rows.can_confirm and text.width(settingsValueTitle(picker.key)) <= cols;
        }
        if (self.settingsPasteField()) |field| if (field.lossy.*) {
            settings_rows.can_confirm = false;
        };
        self.frame_settings_generation = null;
        self.frame_picker_fingerprint = null;
        self.frame_proxy_fingerprint = null;
        const directory_popup = menu_visible and self.directoryEditing() and self.directory_menu != null;
        const menu_rows = if (directory_popup) try self.directory_menu.?.rows(a, self.command_menu.selected, cols, candidate_limit) else if (menu_visible) try command_menu_module.rows(a, self.command_matches, self.command_menu.selected, cols, candidate_limit) else command_menu_module.Rows{ .lines = &.{} };
        if (menu_visible and !directory_popup) self.command_menu.selected = @min(self.command_menu.selected, self.command_matches.len - 1);
        // All candidate menus share one bottom-pinned popup slot. Secondary
        // pickers must not replace the top of the transcript body.
        var queue_lines: std.ArrayList([]const u8) = .empty;
        if (self.permission == null and queue_snapshot.preview_count != 0) {
            const shown = @min(@min(@as(usize, 3), candidate_limit), queue_snapshot.preview_count);
            for (queue_snapshot.previews[queue_snapshot.preview_count - shown .. queue_snapshot.preview_count]) |entry| {
                var preview_bytes = entry.bytes;
                for (preview_bytes[0..entry.len]) |*byte_| {
                    if (byte_.* == '\n' or byte_.* == '\r' or byte_.* == '\t') byte_.* = ' ';
                }
                try queue_lines.append(a, try std.fmt.allocPrint(a, "{s} · {s}", .{
                    if (entry.kind == .steering) "Steering" else "FollowUp", preview_bytes[0..entry.len],
                }));
            }
        }
        // A genuine hint occupies one of the three rows immediately above the
        // question; never let it push the plain preview farther away.
        const preview_limit = @as(usize, 3) -| status_rows;
        const preview_count = if (modal_text != null and self.permission != null and !self.stop_open) @min(@min(preview_limit, candidate_limit), approval_lines.lines.len) else 0;
        const preview_start = @min(self.permission_scroll, approval_lines.lines.len -| preview_count);
        const preview = approval_lines.lines[preview_start .. preview_start + preview_count];
        const codex_view = &state.codex_login;
        const input_open = self.codex_open and !self.codex_opening and !self.codex_quarantine and !self.codex_submitted and
            !self.secret_mode and !self.secret_quarantine and
            !self.codex_cancel_waiting and !self.hasAsync(.codex_login) and self.codex_generation == codex_view.generation and codex_view.status == .pending;
        const url = if (input_open) codexAuthorizationUrl(codex_view) else "";
        const link = presentation.CodexLink.fit(url, cols, native_width, body_limit);
        const codex_prompt: []const u8 = if (codex_return)
            presentation.CodexLink.returnHint(cols)
        else if (link.rows != 0)
            presentation.CodexLink.callbackHint(cols)
        else if (url.len != 0)
            "Resize terminal to show login link"
        else if (self.codex_submitted or self.codex_cancel_waiting or self.codex_open)
            "Waiting for Codex login..."
        else
            "Opening Codex login...";
        const popup_lines: []const []const u8 = if (codex_surface) &.{} else if (modal_text != null and self.stop_open) queue_lines.items else if (modal_text != null and self.permission != null) preview else if (jobs_visible) job_rows else if (self.settings_open) settings_rows.lines else if (self.provider_open) provider_rows.lines else if (self.model_picker != null) picker_rows.lines else if (self.resume_picker != null) resume_rows.lines else if (menu_visible) menu_rows.lines else queue_lines.items;
        const selected_line = if (self.codex_open or self.stop_open or self.permission != null) @as(?usize, null) else if (self.settings_open) settings_rows.selected_line else if (self.provider_open) provider_rows.selected_line else if (self.model_picker != null) picker_rows.selected_line else if (self.resume_picker != null) resume_rows.selected_line else menu_rows.selected_line;
        // Slash candidates tint only the command token; the description stays
        // muted. Other candidate popups keep their existing full-row tone.
        const command_popup = menu_visible and !directory_popup and !self.codex_open and !(modal_text != null and (self.stop_open or self.permission != null));
        const checked_mask: u16 = if (self.stop_open) 0 else if (self.provider_open) provider_rows.checked_mask else if (self.model_picker != null) picker_rows.checked_mask else 0;
        const popup_count = popup_lines.len + link.rows;
        const popup_gap: usize = @intFromBool(popup_count != 0 and modal_text == null);
        const content_body_limit = body_limit -| (popup_count + popup_gap);
        self.batch_page = null;
        const page_height = content_body_limit -| live_gap;
        if (stage_reasoning_frame) |index| {
            // On a crowded screen reasoning may accompany results, but may
            // not replace the last tool row (or split the only pinned failure).
            const fits_result = if (self.stage_ordinary != 0) page_height >= 2 else blk: {
                const newest = &self.records.items[self.record_index.get(pending_failures[pending_failures.len - 1]).?];
                break :blk newest.commandRowCount() <= content_body_limit -| lines.items.len -| @intFromBool(previous_kind != null);
            };
            if (!fits_result) {
                _ = lines.pop();
                frame_records.items[index].tail_rows = 0;
            }
        }
        const stage_rows = lines.items.len - failure_line;
        if (batch_visible and !modal_overlay and band.top == 0 and band.shown == task_window.total and page_height != 0 and stage_rows > page_height) {
            const max = stage_rows - page_height;
            self.batch_offset = @min(self.batch_offset, max);
            self.batch_page = .{ .max = max, .step = page_height };
            // drawTailBody already crops the top. When looking back, also crop
            // the bottom, withholding full-record proof for any omitted child.
            lines.items.len -= self.batch_offset;
            for (frame_records.items[ordinary_frames..]) |*entry| {
                if (entry.tail_line_start + entry.tail_rows > lines.items.len) entry.tail_rows = 0;
            }
            if (active_tool_line) |line| if (line >= lines.items.len) {
                active_tool_line = null;
            };
        } else if (!modal_overlay) self.batch_offset = 0;
        // Only materialize the newest failures that actually fit above the
        // ordinary window. Leave the composer, overlays and a line of prior
        // conversation alone. No record or delivery proof for an off-page row.
        const stage_limit = content_body_limit -| @intFromBool(previous_kind != null);
        const failure_room = if (self.secret_mode or self.size.rows < 7 or cols < 8) 0 else stage_limit -| lines.items.len;
        const failures = self.failurePage(failure_room);
        if (failures.rows != 0) {
            const slots = try lines.addManyAt(a, failure_line, failures.rows);
            for (frame_records.items[ordinary_frames..]) |*entry| entry.tail_line_start += failures.rows;
            if (active_tool_line) |*line| line.* += failures.rows;
            var offset: usize = 0;
            for (failures.ids) |id| {
                const record = &self.records.items[self.record_index.get(id).?];
                const height = record.commandRowCount();
                try record.renderCommandRows(a, @max(1, cols), slots[offset..][0..height]);
                try frame_records.append(a, .{ .record_id = id, .generation = record.stream_generation, .tail_line_start = failure_line + offset, .tail_rows = height });
                offset += height;
            }
        }
        // Separate a visible tool result from fresh thinking. Place the gap
        // after paging so it cannot evict a result or count as reasoning delivery.
        if (stage_reasoning_frame) |index| {
            const entry = &frame_records.items[index];
            if (entry.tail_rows != 0 and entry.tail_line_start > failure_line and lines.items.len < stage_limit) {
                try lines.insert(a, entry.tail_line_start, "");
                entry.tail_line_start += 1;
            }
        }
        self.frame_model_epoch = null;
        self.frame_model_generation = null;
        self.frame_resume_generation = null;
        self.frame_resume_spinning = false;
        // Reasoning resumes into its own downward window. A closed popup,
        // approval or secret prompt may have borrowed ACKed rows above this
        // tail; put them back at their original coordinates before the window
        // can paint over them. They join the tail as an ordinary transcript
        // prefix, so this frame defers (thinking_deferred) and the window
        // appears on the next complete ACK.
        const reasoning_resumes = thinking != null and popup_count == 0 and
            self.permission == null and !self.secret_mode and !self.secret_quarantine;
        if (reasoning_resumes or modal_text != null) try releaseBorrowedPrefix(a, &out, self.frame_clear_end, &borrowed, &transcript_rows, physical.items);
        // Transient reasoning owns a downward-growing window inside the tail. It
        // never borrows ACKed rows, so the committed user row above it is never
        // painted over. A pending canonical row in the same frame would also
        // grow the tail; defer the window to the next fresh frame instead of
        // committing reasoning rows. The initial tail==0 screen and an abandoned
        // tail keep their baseline geometry.
        const thinking_overlay = thinking != null and transcript_rows == 0 and history_valid and
            self.tail_height != 0 and !self.abandon_tail and !release_idle;
        const thinking_deferred = thinking != null and !thinking_overlay and
            self.tail_height != 0 and !self.abandon_tail;
        const show_thinking = thinking != null and !thinking_deferred;
        // When this frame must first commit transcript rows, schedule the real
        // reasoning paint on ACK rather than relying on a hidden composer pulse.
        self.frame_deferred_thinking = jobs_visible and thinking_deferred and self.size.rows >= 7 and cols >= 8 and
            thinking_lines.len != 0 and content_body_limit > thinking_gap;
        const overlay_visible = modal_overlay or popup_lines.len != 0;
        const editing = ordinary_editor and composer_rows > 1;
        const body_prefix = if (!overlay_visible) borrowed.len else if (editing) @min(old_shown, borrowed.len) else 0;
        const wanted_body = if (self.secret_mode) @min(body_limit, secret_lines.lines.len) else if (show_thinking) @min(thinking_gap + @min(reasoning_tail_rows, thinking_lines.len), content_body_limit) else @min(body_prefix + lines.items.len, content_body_limit);
        const wanted_rows = @min(self.size.rows, footer_rows + popup_count + popup_gap + wanted_body);
        // Reuse the ACKed footprint when content contracts. This keeps the
        // composer at its acknowledged row without inventing a full-screen
        // tail or evicting already committed transcript rows.
        const anchored = !release_idle and !self.abandon_tail and (self.tail_bottom or self.tail_relative) and
            self.tail_size.columns == self.size.columns and self.tail_size.rows == self.size.rows;
        const old_normal = (self.tail_height -| self.tail_task_rows -| self.tail_activity_extra) -| if (self.natural_flow and anchored) self.tail_menu_extra else 0;
        const stable = if (anchored) old_normal -| transcript_rows else 0;
        var rows = @min(self.size.rows, @max(wanted_rows, stable));
        // Menus and multiline editing can cover ACKed rows. Never borrow
        // for inline confirmations or from unowned/reflowed history.
        const previous = self.tail_height - old_editor_loan.len; // origin after restoring editor loans
        var reusable = old_editor_loan;
        var shown_count: usize = 0;
        var loan: usize = 0;
        var queue_loan: usize = 0;
        self.frame_menu_extra = 0;
        if (editing) {
            const single_footer = activity_rows + (if (compact_single) @as(usize, 1) else 1 + separator + activity_gap + status_rows);
            const single_body = if (show_thinking) thinking_gap + @min(reasoning_tail_rows, thinking_lines.len) else body_prefix + lines.items.len;
            const normal = @min(self.size.rows, @max(stable, single_footer + popup_count + popup_gap + single_body));
            if (anchored and (transcript_rows == 0 or (committed_rows != 0 and retain_commit))) {
                const available = above.len + reusable.len + (if (committed_rows != 0) prior_visible.len else 0);
                // A newly opened queue would have borrowed these rows even
                // with a one-line draft. Its loan survives editor contraction.
                if (overlay_visible and transcript_rows == 0) queue_loan = @min(normal -| old_normal, available);
                const spill = if (history_valid and self.menu_history.?.end_known)
                    @min(rows -| normal, (self.tail_end_floor + transcript_rows + rows) -| (self.size.rows - 1 + previous + queue_loan))
                else
                    rows -| normal;
                const editor_loan = @min(spill, available - queue_loan);
                loan = queue_loan + editor_loan;
                rows -= @min(spill - editor_loan, rows -| @max(normal, footer_rows + popup_count + popup_gap));
            }
            self.frame_menu_extra = rows -| normal;
            if (loan != 0 and committed_rows != 0) {
                // Logical order: old covered rows, old visible rows, then the
                // new commit. Return the old prefix, cover its contiguous ACKed
                // suffix, and paint EVERY new row once in the visible tail.
                // On the next commit those rows are themselves safe to lend.
                if (prior_visible.len != 0) reusable = try std.mem.concat(a, []const u8, &.{ reusable, prior_visible });
                const fresh = try a.alloc([]const u8, committed_rows);
                var split = std.mem.splitSequence(u8, committed_bytes, "\r\n");
                for (fresh) |*line| line.* = split.next() orelse return error.InvalidTailFrame;
                // Keep committed_bytes pinned; rebuilding out must not overwrite it.
                var rebuilt: Io.Writer.Allocating = .init(a);
                try rebuilt.writer.writeAll(out.written()[0..self.frame_clear_end]);
                out = rebuilt;
                transcript_rows = 0;
                borrowed = fresh;
                shown_count = fresh.len;
                rows += fresh.len;
            } else if (committed_rows == 0 and borrowed.len != 0) shown_count = old_shown;
        } else if (overlay_visible and modal_text == null and transcript_rows == 0) {
            loan = @min(rows -| previous, above.len + reusable.len);
        }
        const borrow_count = loan -| reusable.len;
        self.frame_borrow_rows = borrow_count;
        // Borrowed restoration rows and real content are never menu budget.
        // Keep the prior ordinary footprint even while its canonical prefix
        // advances, and account for newly borrowed rows separately.
        if (self.natural_flow and (candidate_menu or link.rows != 0) and !self.stop_open and self.permission == null and !self.secret_mode and !self.secret_quarantine) {
            // Child pickers share the parent's temporary footprint. Their hints
            // and search fields must not become a new minimum on dismissal.
            const normal_body = lines.items.len != 0 or borrowed_content or transcript_rows != 0 or above_content or thinking != null or queue_snapshot.preview_count != 0;
            const normal_footer = composer_rows + @as(usize, @intFromBool(normal_body and !self.compact_composer)) + bg_rows;
            const normal_content = normal_footer + @min(self.size.rows -| normal_footer, borrowed.len + lines.items.len);
            self.frame_menu_extra = rows -| @max(normal_content, (old_normal -| transcript_rows) +| loan);
        }
        // Reconcile only the difference at the old origin. A repeated editor
        // frame returns no rows; a partial shrink returns the leading rows at
        // their original coordinates, ahead of any genuinely new transcript.
        const returning = reusable.len -| loan;
        var restored = reusable[0..returning];
        try releaseBorrowedPrefix(a, &out, self.frame_clear_end, &restored, &transcript_rows, physical.items);
        var covered = reusable[returning..];
        if (borrow_count != 0) {
            covered = try std.mem.concat(a, []const u8, &.{ above[above.len - borrow_count ..], covered });
            above = above[0 .. above.len - borrow_count];
            var rebuilt: std.Io.Writer.Allocating = .init(a);
            try rebuilt.writer.writeAll(out.written()[0..self.frame_clear_end]);
            try rebuilt.writer.print("\x1b[{d}A\r", .{borrow_count});
            self.frame_clear_end = rebuilt.written().len;
            out = rebuilt;
        }
        const saved_loans = if (covered.len == 0) borrowed else if (borrowed.len == 0) covered else try std.mem.concat(a, []const u8, &.{ covered, borrowed });
        const hidden_rows = if (editing) covered.len - queue_loan else 0;
        borrowed = saved_loans[hidden_rows..];
        const active_lines = lines.items;
        if (editing and !overlay_visible and shown_count == 0) {
            // Restored popup rows (not fresh commits) occupy fixed coordinates above the draft.
            // Cover their bottom edge as the editor grows; treating them like
            // live output would slide the newest prompts over earlier history.
            // Keep the entire loan in saved_loans for the shrinking frame.
            borrowed = borrowed[0..@min(borrowed.len, rows -| footer_rows -| active_lines.len)];
        }
        if (borrowed.len != 0) {
            var combined: std.ArrayList([]const u8) = .empty;
            try combined.appendSlice(a, borrowed);
            try combined.appendSlice(a, active_lines);
            lines = combined;
        }
        // Record tail indices were captured before any borrowed rows were
        // prepended to the mutable tail; keep the coordinate shift explicit.
        const tail_row_shift: usize = if (borrowed.len != 0) borrowed.len else 0;
        const needs_anchor = !release_idle and !anchored;
        const origin = if (needs_anchor and self.frame_offset == 0 and self.tail_height == 0 and !self.abandon_tail) blk: {
            var value = self.entry_origin orelse break :blk null;
            if (value.row >= self.size.rows or value.size.rows != self.size.rows or value.size.columns != self.size.columns) break :blk null;
            // The protected native line advanced the entry cursor, saturating
            // at the physical bottom. Its rows never enter frame/menu ownership.
            if (self.startup) |line| value.row = @intCast(@min(self.size.rows - 1, value.row + line.rows));
            break :blk value;
        } else null;
        const height = transcript_rows + rows;
        const visible_height = @min(self.size.rows, height);
        const scroll = if (origin) |value| visible_height -| (self.size.rows - 1 - value.row) else 0;
        const pad = if (origin) |value| (self.size.rows - visible_height) -| (value.row + 1 - scroll) else 0;
        var next_above: std.ArrayList([]const u8) = .empty;
        // Only explicitly blanked entry padding (or the conservative fallback's
        // blank viewport) can be borrowed, and only after a complete ACK.
        if (needs_anchor and !self.natural_flow) {
            const blank_count = @min(200, if (origin != null) pad else self.size.rows -| visible_height);
            for (0..blank_count) |_| try next_above.append(a, "\x1b[0m\x1b[K");
        } else try next_above.appendSlice(a, above);
        if (release_idle) {
            const old_rows = self.tail_snapshot.?.rows;
            if (self.tail_native) next_above.clearRetainingCapacity() else try next_above.appendSlice(a, old_rows[0 .. old_rows.len - 1]);
            for (0..break_count) |_| try next_above.append(a, idle_prompt);
        }
        if (transcript_rows != 0) {
            var split = std.mem.splitSequence(u8, out.written()[self.frame_clear_end..], "\r\n");
            // MenuHistory has no wrap metadata. Lend only the contiguous suffix
            // below the last protected group, never a subset of that group.
            const safe_from = if (physical.items.len != 0) physical.getLast().index + 1 else 0;
            if (safe_from != 0) next_above.clearRetainingCapacity();
            for (0..transcript_rows) |i| {
                const line = split.next() orelse return error.InvalidTailFrame;
                if (i >= safe_from) try next_above.append(a, line);
            }
        }
        const above_count = @min(@min(next_above.items.len, self.size.rows -| rows), 200 -| saved_loans.len);
        var next_history: ?tail_frame.MenuHistory = try tail_frame.MenuHistory.capture(self.allocator, next_above.items[next_above.items.len - above_count ..], saved_loans);
        if (editing) {
            next_history.?.editor_loan = hidden_rows;
            // On queue expansion the pinned panel now owns the whole visible
            // restoration prefix, just like a standalone queue popup.
            next_history.?.editor_shown = if (queue_loan == 0) shown_count else 0;
        }
        errdefer if (next_history) |*history| history.deinit();

        // Without same-geometry ownership, natural flow starts on the next
        // native row. Legacy layout establishes a bottom anchor instead.
        if (needs_anchor and self.natural_flow) {
            const prefix_len = (terminal_module.sync_begin ++ "\x1b[?25l\r").len;
            var rebuilt: std.Io.Writer.Allocating = .init(a);
            try rebuilt.writer.writeAll(out.written()[0..prefix_len]);
            try rebuilt.writer.writeAll("\r\n");
            try rebuilt.writer.writeAll(out.written()[prefix_len..]);
            out = rebuilt;
            self.frame_clear_end += 2;
        } else if (needs_anchor) {
            const reserve = @min(self.size.rows -| 1, (transcript_rows + rows) -| 1);
            const prefix_len = (terminal_module.sync_begin ++ "\x1b[?25l\r").len;
            var rebuilt: std.Io.Writer.Allocating = .init(a);
            try rebuilt.writer.writeAll(out.written()[0..prefix_len]);
            try rebuilt.writer.print("\x1b[{d}B", .{self.size.rows});
            if (origin != null) {
                for (0..scroll) |_| try rebuilt.writer.writeAll("\r\n");
                if (reserve != 0) try rebuilt.writer.print("\x1b[{d}A", .{reserve});
                if (pad != 0) try rebuilt.writer.print("\x1b[{d}A", .{pad});
                for (0..pad) |_| try rebuilt.writer.writeAll("\x1b[0m\x1b[K\r\n");
            } else {
                for (0..self.size.rows) |_| try rebuilt.writer.writeAll("\r\n");
                if (reserve != 0) try rebuilt.writer.print("\x1b[{d}A", .{reserve});
            }
            try rebuilt.writer.writeAll("\r");
            const inserted = rebuilt.written().len - prefix_len;
            try rebuilt.writer.writeAll(out.written()[prefix_len..]);
            out = rebuilt;
            self.frame_clear_end += inserted;
        }

        // Build the complete candidate tail before choosing full or sparse output.
        // Its bytes also provide recovery if resize interrupts a sparse frame.
        // Rows this frame returns belong to the previous ACKed footprint only:
        // a smaller floating footprint is contracted after the tail, at the same
        // width and geometry. Differential frames never leave rows behind.
        const reclaimable = anchored;
        const vacated = if (reclaimable) (self.tail_height + borrow_count) -| (transcript_rows + rows) else 0;
        writer = &tail_out.writer;
        var cursor_offset: usize = 0;
        var cursor_rows_up: usize = 0;
        var rendered_composer_rows: usize = 1;
        // First mutable-tail row index this frame really painted. Anything before
        // it was cropped (or replaced by a modal) and is never claimed visible.
        var visible_from: usize = std.math.maxInt(usize);
        // 终端太小时只显示提示，避免布局越界。
        // 审批选项之外至少留一行正文；尺寸不足不属于永久的 clipped 状态。
        const hides_approval_choice = if (self.permission != null) !self.approvalFits() else false;
        if (self.size.rows < 7 or cols < 8 or hides_approval_choice) {
            for (0..rows) |row| {
                const message: []const u8 = if (codex_return and row + 1 == rows) codex_prompt else if (row == 0) "Resize terminal" else "";
                try putLine(writer, a, row + 1, message, cols);
                if (codex_return and row + 1 == rows and text.width(codex_prompt) <= cols) self.frame_codex_return = true;
            }
            cursor_offset = tail_out.written().len;
            try writer.writeAll("\r");
            self.frame_permission = null;
        } else {
            const body_rows = rows - footer_rows;
            // Menu rows are pinned to the bottom of the body, directly above the
            // composer, so the transcript above keeps its own scroll window.
            const popup_span = @min(popup_count, body_rows);
            const content_body_rows = body_rows -| (popup_span + popup_gap);
            visible_from = try self.drawTailBody(writer, .{
                .a = a,
                .physical = &physical,
                .active_marks = active_marks.items,
                .transcript_rows = transcript_rows,
                .body_rows = body_rows,
                .content_body_rows = content_body_rows,
                .secret_lines = secret_lines,
                .show_thinking = show_thinking,
                .thinking_lines = thinking_lines,
                .thinking_gap = thinking_gap,
                .borrowed_count = borrowed.len,
                .live_gap = live_gap,
                .lines = lines.items,
            });

            // Explicit empty separator belongs to the tail and is repaired on
            // every frame, including short histories and narrow candidate windows.
            if (popup_gap != 0 and body_rows > popup_span)
                try putStyled(writer, 1 + content_body_rows, "");
            // Shared provider palette for root, provider and model candidates.
            if (link.rows != 0) {
                // One logical terminal line, counted as its full physical footprint.
                std.debug.assert(link.rows == popup_span);
                try link.write(writer, 1 + content_body_rows + @min(popup_gap, body_rows -| popup_span));
            }
            for (0..@min(popup_span, popup_lines.len)) |line| {
                const tone = if (selected_line == line) theme.accent else theme.muted;
                const emphasis: ?usize = if (command_popup)
                    command_menu_module.labelBytes(self.command_matches.commands[menu_rows.start + line])
                else
                    null;
                if (self.permission != null and !self.stop_open) {
                    try putStyled(writer, 1 + content_body_rows + line, popup_lines[line]);
                } else {
                    try putCandidateLine(writer, a, 1 + content_body_rows + @min(popup_gap, body_rows -| popup_span) + line, popup_lines[line], cols, tone, checked_mask & (@as(u16, 1) << @intCast(line)) != 0, emphasis);
                }
            }
            if (!codex_surface and popup_span == popup_lines.len) {
                if (!self.stop_open and self.settings_open and settings_rows.can_confirm and
                    (!self.proxy_address_open or self.addressFits(cols)))
                {
                    self.frame_settings_generation = self.settings_menu.generation;
                    if (self.settingsModelOpen()) self.frame_picker_fingerprint = settings_rows.picker_fingerprint;
                    if (self.proxy_open) self.frame_proxy_fingerprint = settings_rows.picker_fingerprint;
                }
                if (!self.stop_open and self.provider_open and provider_rows.can_confirm) self.frame_provider_generation = self.provider_picker.generation;
                if (self.model_picker) |picker| {
                    if (!self.stop_open and picker_rows.can_confirm) {
                        self.frame_model_epoch = self.model_epoch;
                        self.frame_model_generation = picker.generation;
                    }
                }
                if (!jobs_visible and !self.stop_open and !self.codex_open and self.permission == null and !self.secret_mode and !self.secret_quarantine and !self.settings_open and !self.provider_open and self.model_picker == null) {
                    self.status_spinner_visible = resume_rows.spinner_visible;
                    if (self.resume_picker) |picker| if (resume_rows.can_confirm and !(picker.git != null and self.hasAsync(.submit))) {
                        self.frame_resume_generation = picker.generation;
                        self.frame_resume_spinning = resume_rows.spinner_visible;
                    };
                }
                if (!self.stop_open and menu_visible and menu_rows.can_confirm) self.frame_command_generation = self.command_menu.generation;
            }

            // Paint in the same order as the footer budget above. Task paging
            // counts only its own rows; background overflow belongs to /jobs.
            var footer_row = rows - footer_rows + 1;
            if (!compact and separator != 0) {
                const row = footer_row;
                footer_row += 1;
                if (preview_notice != null and flow_allowed and !codex_surface) {
                    const notice = preview_notice.?;
                    try notice.layout(self.allocator, cols);
                    try putStyled(writer, row, notice.lines[0]);
                    // Only the single-row job notification is completely shown.
                    // A wrapped refusal earns no transcript proof from this slot.
                    if (notice.preview == .background_completion) try frame_records.append(a, .{ .record_id = notice.id, .generation = notice.stream_generation, .visible_complete = true });
                } else try putLine(writer, a, row, "", cols);
            }
            if (body_activity_gap != 0) {
                try putLine(writer, a, footer_row, "", cols);
                footer_row += 1;
            }
            for (0..bg_rows) |i| {
                const line = try bg.line(self, a, i, bg_rows);
                const spinning = bg.jobs.len != 0 and (bg.total == 1 or (i != 0 and (i + 1 < bg_rows or bg_rows - 1 == bg.total)));
                if (spinning) {
                    self.status_spinner_visible = true;
                    const tone = theme.command_pulse[(self.clock_ms / pulse_interval_ms) % theme.command_pulse.len];
                    try putActivityLine(writer, a, footer_row, line, cols, activity.spinner(self.clock_ms), tone);
                } else try putToneLine(writer, a, footer_row, line, cols, theme.muted);
                footer_row += 1;
            }
            if (between_lists != 0) {
                try putLine(writer, a, footer_row, "", cols);
                footer_row += 1;
            }
            var task_buf: TaskLineBuffer = undefined;
            for (0..task_rows) |_| {
                try putToneLine(writer, a, footer_row, task_lines.next(&task_buf, cols, self.clock_ms), cols, theme.muted);
                footer_row += 1;
            }
            if (!compact and hint_line.len != 0) {
                try putToneLine(writer, a, footer_row, hint_line, cols, hint_tone);
                if (confirming_disconnect) self.disconnect.?.staged = hint_line.len <= cols;
                self.status_spinner_visible = self.status_spinner_visible or (generating and cols > suggestion_label.len);
            } else if (activity_gap != 0) try putLine(writer, a, footer_row, "", cols);

            const cursor: ComposerCursor = if (codex_surface) blk: {
                try putToneLine(writer, a, rows, codex_prompt, cols, theme.accent);
                const offset = tail_out.written().len;
                try writer.writeAll("\r");
                if (link.rows != 0) painted_codex_generation = codex_view.generation;
                if (codex_return and text.width(codex_prompt) <= cols) self.frame_codex_return = true;
                break :blk .{ .offset = offset, .rows_up = 0, .rows = 1 };
            } else blk: {
                var placeholder: []const u8 = "";
                if (suggestion) |candidate| {
                    if (candidate.status == .ready) {
                        const room = cols -| text.width(prepared.?.decoration.plain);
                        // The owner supplies validated one-line Text. Clip whole clusters
                        // without wrapping, or granting Tab for an ellipsis-only row.
                        const value = state.suggestion.text.slice();
                        const end = text.fitBytes(value, room);
                        if ((end == value.len or !commandSuggestion(value)) and text.hasVisibleGlyph(value[0..end])) {
                            placeholder = try std.fmt.allocPrint(a, theme.muted ++ "{s}" ++ theme.reset, .{value[0..end]});
                            self.frame_suggestion = candidate;
                        }
                    } else if (generating) self.frame_suggestion = candidate;
                }
                break :blk try self.drawComposer(&tail_out, a, cols, rows, composer_rows, prepared, modal_text != null, placeholder);
            };
            cursor_offset = cursor.offset;
            cursor_rows_up = cursor.rows_up;
            rendered_composer_rows = cursor.rows;
            if (modal_fits and self.stop_open) self.frame_stop = self.stop_generation;
            if (modal_fits and !self.stop_open and self.permission != null and popup_span == preview.len and (approval_lines.lines.len == 0 or preview.len != 0)) {
                self.frame_permission = self.permission.?.id;
                self.frame_permission_choice = self.permission.?.choice;
                self.frame_delivery_shown = true;
            }
        }

        self.jobs_tool_visible = jobs_visible and active_tool_line != null and active_tool_line.? + tail_row_shift >= visible_from;
        // Seeing the replacement (even "Resize terminal") returns input to
        // its new owner; only frame_permission grants approval authority.
        self.frame_replaces_jobs = self.jobs_displaced and !jobs_visible;

        // Resolve the per-record delivery proof now that the real crop is known.
        // A record's mutable rows only count when the layout actually wrote all
        // of them; otherwise only its frozen prefix (native scrollback) is proof.
        if (stage_reasoning_frame) |index| {
            const entry = frame_records.items[index];
            // Paging zeroes tail_rows when it cuts off the bottom; insertions
            // above the stage shift tail_line_start, just as for its tool rows.
            self.frame_delivery_reasoning = entry.tail_rows != 0 and entry.tail_line_start + tail_row_shift >= visible_from;
        }
        resolveDeliveryCoverage(frame_records.items, tail_row_shift, visible_from, self.frame_delivery_reasoning);

        // Contract from the LAST WRITTEN row BEFORE any cursor suffix. A
        // multiline composer suffix already moved the cursor up to its first
        // line; cleaning from there would erase the composer's own lower rows.
        // Save the suffix, truncate the rows, clean the owned vacated footprint,
        // then replay the cursor suffix (and keep it in Snapshot.cursor_suffix).
        if (vacated != 0) {
            const saved_suffix = try a.dupe(u8, tail_out.written()[cursor_offset..]);
            tail_out.shrinkRetainingCapacity(cursor_offset);
            try tail_frame.emitVacatedRows(&tail_out.writer, vacated);
            try tail_out.writer.writeAll(saved_suffix);
        }
        // Include release in the trusted cursor suffix so full/sparse/recovery
        // tails all close synchronization; cursor-show remains the final marker.
        try writer.writeAll(terminal_module.sync_end ++ "\x1b[?25h");
        // A CRLF-indexed sparse snapshot cannot represent a native-wrapped URL.
        const snapshot_allowed = !jobs_visible and !codex_surface and self.permission == null and self.resume_picker == null and self.model_picker == null and !self.provider_open and !self.settings_open and !menu_visible and !self.secret_mode and !self.secret_quarantine;
        var candidate = if (snapshot_allowed) try tail_frame.Snapshot.capture(self.allocator, tail_out.written(), rows, cursor_offset) else null;
        errdefer if (candidate) |*snapshot| snapshot.deinit();
        const can_diff = anchored and borrow_count == 0 and snapshot_allowed and physical.items.len == 0 and !self.tail_native and
            self.tail_size.columns == self.size.columns and self.tail_size.rows == self.size.rows and
            self.tail_snapshot != null and candidate != null;
        const growing = can_diff and !canonical_output and transcript_rows != 0 and
            transcript_rows + rows >= self.tail_height;
        const sparse = can_diff and transcript_rows == 0 and self.tail_height == rows;
        var growth_out: std.Io.Writer.Allocating = .init(a);
        writer = &out.writer;
        if (growing) {
            // Compare at unchanged document indices from the ACKed tail origin.
            // CRLF past the old bottom appends natively (scrolling only once the
            // physical bottom is actually reached). No sliding-window DL.
            const released = try a.alloc([]const u8, transcript_rows);
            var split = std.mem.splitSequence(u8, out.written()[self.frame_clear_end..], "\r\n");
            for (released) |*line| line.* = split.next() orelse return error.InvalidTailFrame;
            try growth_out.writer.writeAll(out.written()[0..self.frame_clear_end]);
            try candidate.?.emitGrowingDiff(&growth_out.writer, &self.tail_snapshot.?, released);
        } else if (sparse) {
            // Delete-line repair shifts only cursor..bottom, so it needs the
            // ACKed tail to be proven at the physical bottom. A floating tail
            // keeps the plain relative row diff; modal/ACK/resize gates stay above.
            if (self.tail_bottom and self.draft == null)
                try candidate.?.emitBottomDiff(writer, &self.tail_snapshot.?)
            else
                try candidate.?.emitDiff(writer, &self.tail_snapshot.?);
        } else {
            const tail_begin = out.written().len;
            // A new switch receipt stays in the transcript, not an editor loan.
            // Anchor and loan restoration prepend to the unchanged batch; native
            // row compaction, if any, begins strictly after the captured cut.
            if (divider) |*cut| cut.end += tail_begin - committed_bytes.len;
            try writer.writeAll(tail_out.written());
            if (physical.items.len != 0) try nativeWire(&out, self.frame_clear_end, tail_begin + cursor_offset, physical.items);
        }

        self.frame_native_tail = physical.items.len != 0 and physical.getLast().index >= transcript_rows;
        // frame 指向 arena 内存，arena 所有权交给 frame_arena，直到这帧写完。
        self.frame_idle_breaks = break_count;
        self.frame_idle_prefix_end = if (release_idle) self.frame_clear_end else 0;
        self.frame_hint_hash = hint_hash;
        self.frame_effort_hint = effort_hint and !compact;
        self.frame_sparse = sparse or growing;
        self.frame_tail_snapshot = candidate;
        self.frame_menu_history = next_history;
        next_history = null;
        self.frame = if (growing) growth_out.written() else out.written();
        self.frame_divider = divider;
        if (window_title) |name| {
            @memcpy(self.title_buf[0..name.len], name);
            self.title_len = name.len;
        }
        self.frame_offset = 0;
        self.frame_records = frame_records.items;
        self.frame_spilled_stage = spilled_stage;
        self.frame_delivery_epoch = self.delivery_epoch;
        self.frame_delivery_sequence = self.delivery_admitted;
        self.frame_arena = arena;
        self.frame_height = rows;
        if (self.startup) |*line| line.frame_leaves_line = release_idle or transcript_rows != 0 or rows >= self.size.rows;
        self.frame_cursor_rows_up = cursor_rows_up;
        self.frame_composer_rows = rendered_composer_rows;
        self.frame_task_rows = task_rows;
        self.frame_activity_extra = bg_rows + region_gaps + @intFromBool(activity_gap != 0 and !ordinary_gap);
        self.allocator.free(self.observed_tasks.rows);
        self.observed_tasks = task_window;
        self.task_clock_visible = task_lines.live_clock;
        self.staged_band = band;
        self.staged_editor_revision = self.editor_revision;
        self.task_page_acked = false;
        self.resized_task_hash = null;
        self.task_reserved = task_reserved;
        if (band.shown != 0 or task_window.total == 0) self.task_top = band.top;
        self.frame_size = self.size;
        if (self.natural_flow) {
            const last_row = self.size.rows -| 1;
            const floor = if (needs_anchor)
                @min(last_row, (if (origin) |value| @as(usize, value.row) else 0) +| height)
            else if (release_idle)
                @min(last_row, self.tail_end_floor +| @as(usize, break_count) +| (rows -| 1))
            else blk: {
                const old_extent = self.tail_height +| borrow_count;
                const endpoint = if (height >= old_extent)
                    self.tail_end_floor +| (height - old_extent)
                else
                    self.tail_end_floor -| (old_extent - height);
                break :blk @min(last_row, endpoint);
            };
            self.frame_end_floor = floor;
            self.frame_relative = true;
            self.frame_bottom = floor == last_row and self.terminal.exactPhysicalRows(self.size.rows);
            self.frame_menu_history.?.end_known = origin != null or (history_valid and self.menu_history.?.end_known) or self.frame_bottom;
        } else {
            self.frame_end_floor = 0;
            self.frame_relative = false;
            self.frame_bottom = true;
        }
        // Failures precede these calls; borrowed rows shift the final crop.
        for (0..waiting_rows.len) |i| {
            const call = waiting_rows[waiting_rows.len - 1 - i] orelse continue;
            const end = @min(call.end + failures.rows, active_lines.len);
            if (call.first + failures.rows >= end or end + tail_row_shift <= visible_from) continue;
            self.tool_views.stagePainted(self.allocator, call.entry);
            break;
        }
        self.pending_codex_generation = painted_codex_generation;
        self.frame_fresh = true;
        self.frame_changed = self.display_changed;
        self.display_changed = false;
        self.resize_waiting = false;
        self.abandon_tail = false;
    }
};

/// Resolve every staged record's display proof once the frame's real tail crop
/// is known. `shift` moves the record coordinates into the final mutable tail
/// (borrowed ACKed rows are prepended); `visible_from` is the first tail row the
/// layout actually painted. Rows above it were cropped or replaced by a modal,
/// and frozen prefix rows are always in native scrollback by construction.
fn resolveDeliveryCoverage(entries: []FrameRecord, shift: usize, visible_from: usize, reasoning_shown: bool) void {
    for (entries) |*entry| {
        if (entry.reasoning) {
            // A rolling thinking window is complete for ACK purposes as soon as
            // its newest rows are the ones on screen.
            entry.visible_complete = reasoning_shown;
            entry.visible_source_end = 0;
            continue;
        }
        if (entry.metadata_staged and entry.tail_line_start + shift < visible_from)
            entry.metadata_staged = false;
        if (entry.visible_complete) continue;
        if (entry.tail_rows != 0 and entry.tail_line_start + shift >= visible_from) {
            entry.visible_complete = true;
            entry.visible_source_end = entry.stream_full_end;
        } else if (entry.stream_full_end != 0) {
            entry.visible_source_end = entry.stream_prefix_end;
        }
    }
}

// A normal user request, not a shell command or a new permission mode.
const review_prompt = "请审查当前项目的未提交改动，包括暂存、未暂存和相关的未跟踪源码。只报告问题，不修改文件、提交或推送。按严重程度列出有依据的缺陷或回归，注明文件、行号、触发条件和影响。未跑测试也可以审查，区分静态判断与实际验证。没有发现问题就直说；没有待审改动时不要改审其他提交。";

fn reviewArguments(command: []const u8) ?[]const u8 {
    const prefix = "/review";
    if (!std.mem.startsWith(u8, command, prefix)) return null;
    const rest = command[prefix.len..];
    if (rest.len != 0 and !std.ascii.isWhitespace(rest[0])) return null;
    return std.mem.trim(u8, rest, " \t");
}

fn gitReviewPrompt(a: std.mem.Allocator, commit: @import("git_review.zig").Commit) ![]u8 {
    const review_rules = "包括暂存、未暂存和相关未跟踪源码，只报告问题，不修改文件、提交或推送。按严重程度说明文件、行号、触发条件和影响，区分静态判断与实际验证。若基线不可用，请说明原因，不要换用其他提交。";
    return if (commit.parent) |parent|
        std.fmt.allocPrint(a, "请审查从所选提交 {s}（包含该提交）到当前工作区的净变化。比较基线为其第一父提交 {s}。" ++ review_rules, .{ commit.id, parent })
    else
        std.fmt.allocPrint(a, "请审查从所选根提交 {s}（包含该提交）到当前工作区的净变化，以空树为基线。" ++ review_rules, .{commit.id});
}

fn slashToken(command: []const u8, comptime token: []const u8) bool {
    return std.mem.eql(u8, command, token) or std.mem.startsWith(u8, command, token ++ " ") or std.mem.startsWith(u8, command, token ++ "\t");
}

fn modelCommand(command: []const u8) bool {
    return slashToken(command, "/model");
}

const directoryTextSafe = directories.textSafe;

/// The caller has recognized /cd. Only its run of ASCII separators is syntax;
/// from the first path byte onward (including after ./), everything is literal.
fn directoryArgument(command: []const u8) []const u8 {
    return std.mem.trimStart(u8, command["/cd".len..], " ");
}

/// Only actual separators count as blank, not arbitrary zero-width marks.
const commandSpace = @import("../util/display_text.zig").isWhitespace;

/// Unicode White_Space is a recognition boundary only, not command syntax.
fn commandStart(raw: []const u8) []const u8 {
    var i: usize = 0;
    while (i < raw.len) {
        const rune = @import("../util/display_text.zig").decode(raw, i);
        if (!commandSpace(rune.cp)) break;
        i = rune.end;
    }
    return raw[i..];
}

fn historyPrompt(raw: []const u8) bool {
    return std.mem.trimStart(u8, raw, " \t\r\n").len != 0 and !std.mem.startsWith(u8, commandStart(raw), "/");
}

fn singleCommandLine(raw: []const u8) bool {
    return std.mem.findAny(u8, raw, "\x00\r\n\x0b\x0c") == null and std.mem.find(u8, raw, "\u{85}") == null and
        std.mem.find(u8, raw, "\u{2028}") == null and std.mem.find(u8, raw, "\u{2029}") == null;
}

// Shared by masking and login argument rejection; a Unicode separator never
// makes an argument-bearing login executable.
fn slashName(draft: []const u8) []const u8 {
    var end: usize = 1;
    while (end < draft.len) {
        const rune = @import("../util/display_text.zig").decode(draft, end);
        if (commandSpace(rune.cp)) break;
        end = rune.end;
    }
    return draft[0..end];
}

fn hiddenCommandHint(raw: []const u8) ?[]const u8 {
    const draft = commandStart(raw);
    if (!std.mem.startsWith(u8, draft, "/")) return null;
    const name = slashName(draft);
    if (std.mem.trimStart(u8, raw, " \t\r\n").len == draft.len and !sensitiveArguments(name, draft[name.len..])) return null;
    if (std.mem.eql(u8, name, "/model")) return "/model [arguments hidden; use one model ID]";
    if (std.mem.eql(u8, name, "/login")) return "/login [arguments hidden; no key argument]";
    if (std.mem.eql(u8, name, "/compact")) return "/compact [arguments hidden; no arguments]";
    if (std.mem.eql(u8, name, "/retry")) return "/retry [arguments hidden; no arguments]";
    return "/ [command arguments hidden]";
}

/// True when the slash arguments must stay masked. /login credentials,
/// arguments of commands that take none, unknown commands and multiline values
/// for single-line commands cannot be told apart from an accidental paste;
/// supported commands keep their single-line arguments visible and editable.
fn sensitiveArguments(name: []const u8, rest: []const u8) bool {
    if (commandStart(rest).len == 0) return false;
    // Non-ASCII separators are display whitespace, not accepted command syntax.
    if (rest[0] >= 0x80 or !singleCommandLine(rest)) return true;
    const args = std.mem.trim(u8, rest, " \t");
    // /model accepts an argument; keep it editable until submission.
    if (std.mem.eql(u8, name, "/model")) return false;
    if (std.mem.eql(u8, name, "/cd")) return !directoryTextSafe(rest);
    if (std.mem.eql(u8, name, "/review")) return !std.mem.startsWith(u8, "git", args);
    // /login credentials, no-argument commands and unknown commands cannot
    // tell an argument from an accidental pasted secret.
    return true;
}

/// 输入行的显示副本：Tab 固定展开为四个空格，测宽、裁剪与输出共用；不修改提交字节。
/// Prefill text for the proxy address editor; empty means no endpoint exists.
fn endpointText(buffer: []u8, state: Connection.State) []const u8 {
    const address = state.proxy_address orelse return "";
    if (state.proxy_port == 0) return address;
    if (std.mem.findScalar(u8, address, ':') != null)
        return std.fmt.bufPrint(buffer, "[{s}]:{d}", .{ address, state.proxy_port }) catch address;
    return std.fmt.bufPrint(buffer, "{s}:{d}", .{ address, state.proxy_port }) catch address;
}

fn editorDisplay(a: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    const safe = try text.sanitize(a, bytes, 256 * 1024);
    defer a.free(safe);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (safe) |byte| {
        if (byte == '\t') try out.appendSlice(a, "    ") else try out.append(a, byte);
    }
    return out.toOwnedSlice(a);
}

fn fittingBytes(bytes: []const u8, columns: usize) usize {
    var at: usize = 0;
    var cells: usize = 0;
    while (at < bytes.len) {
        const cluster = text.nextCluster(bytes, at, cells);
        if (cells + cluster.width > columns) break;
        cells += cluster.width;
        at = cluster.end;
    }
    return at;
}

/// 顺序输出一行；row 只区别首行是否换行，不是绝对坐标。
/// 先写正文再擦除行尾残留：整行清屏会让批量刷新时每行都先空一瞬，造成闪屏。
/// 始终预留一列防止自动换行；空行仍从首列擦除，短行只擦除新内容之后的残留。
fn putStyled(writer: *Io.Writer, row: usize, line: []const u8) !void {
    if (row > 1) try writer.writeAll("\r\n");
    try writer.print("\x1b[0m{s}\x1b[0m\x1b[K", .{line});
}

/// 按终端列宽截断一行后输出：先清理控制字符，再按字素簇累计显示宽度，超出列宽即停止。
/// Menu input prefixes are highlighted; typed text and secret masks stay in
/// the terminal default color. Clip/sanitize before adding trusted styles.
fn putCandidateLine(writer: *Io.Writer, a: std.mem.Allocator, row: usize, value: []const u8, columns: usize, tone: []const u8, checked: bool, emphasis: ?usize) !void {
    // Candidate modules already bound display cells and sanitize identifiers.
    // Do not reapply the generic 512-byte caption cap after adding the prefix:
    // that could hide a previously authorized multi-byte identifier suffix.
    const buffer = try text.sanitize(a, value, 4096);
    defer a.free(buffer);
    const safe = buffer[0..fittingBytes(buffer, columns)];
    const glyph = "✓";
    const styled = if (emphasis) |end| blk: {
        // Slash candidates tint only the command label; descriptions stay muted.
        const boundary = @min(end, safe.len);
        break :blk try std.fmt.allocPrint(a, "{s}{s}{s}{s}{s}", .{ tone, safe[0..boundary], theme.muted, safe[boundary..], theme.reset });
    } else if (checked and safe.len >= 2 + glyph.len and std.mem.eql(u8, safe[2..][0..glyph.len], glyph))
        try std.fmt.allocPrint(a, "{s}{s}{s}{s}{s}{s}{s}", .{ tone, safe[0..2], theme.success, glyph, tone, safe[2 + glyph.len ..], theme.reset })
    else
        try std.fmt.allocPrint(a, "{s}{s}{s}", .{ tone, safe, theme.reset });
    defer a.free(styled);
    try putStyled(writer, row, styled);
}

fn putInputLine(writer: *Io.Writer, a: std.mem.Allocator, row: usize, prefix: []const u8, value: []const u8, columns: usize) !void {
    const label = try presentation.singleLine(a, prefix, columns);
    defer a.free(label);
    const content = try presentation.singleLine(a, value, columns -| text.width(label));
    defer a.free(content);
    const styled = try std.fmt.allocPrint(a, "{s}{s}{s}{s}", .{ theme.accent, label, theme.reset, content });
    defer a.free(styled);
    try putStyled(writer, row, styled);
}

fn putLine(writer: *Io.Writer, a: std.mem.Allocator, row: usize, line: []const u8, columns: usize) !void {
    try putToneLine(writer, a, row, line, columns, "");
}

/// Activity row keeps labels/counts muted and tints only the braille spinner.
/// The plain line is clipped before SGR so styling never changes visible width.
fn putActivityLine(writer: *Io.Writer, a: std.mem.Allocator, row: usize, line: []const u8, columns: usize, spinner: []const u8, spinner_tone: []const u8) !void {
    const safe = try text.sanitize(a, line, 65536);
    var pos: usize = 0;
    var width: usize = 0;
    while (pos < safe.len and safe[pos] != '\n') {
        const cluster = text.nextCluster(safe, pos, width);
        if (width + cluster.width > columns) break;
        width += cluster.width;
        pos = cluster.end;
    }
    var styled: std.ArrayList(u8) = .empty;
    defer styled.deinit(a);
    try styled.appendSlice(a, theme.muted);
    var at: usize = 0;
    while (at < pos) {
        if (std.mem.startsWith(u8, safe[at..pos], spinner)) {
            try styled.appendSlice(a, spinner_tone);
            try styled.appendSlice(a, spinner);
            try styled.appendSlice(a, theme.muted);
            at += spinner.len;
        } else {
            try styled.append(a, safe[at]);
            at += 1;
        }
    }
    try styled.appendSlice(a, theme.reset);
    try putStyled(writer, row, styled.items);
}

/// Apply terminal inverse to the selected approval choice after layout, so the
/// block never changes measured width. The one-row form selects a fixed-width
/// segment; the narrow two-row form blocks the whole selected row.
fn styledApprovalChoice(a: std.mem.Allocator, line: []const u8, index: usize, line_count: usize, choice: ApprovalChoice) ![]const u8 {
    const allow_selected = choice == .allow_once;
    var start: usize = 0;
    var end: usize = line.len;
    if (line_count == 1) {
        if (allow_selected) {
            if (!std.mem.startsWith(u8, line, approval_allow_label)) return line;
            end = @min(line.len, approval_allow_label.len);
        } else {
            if (!std.mem.endsWith(u8, line, approval_deny_label)) return line;
            start = line.len -| approval_deny_label.len;
        }
    } else if (line_count == 2) {
        if ((allow_selected and index != 0) or (!allow_selected and index != 1)) return line;
        if (!std.mem.eql(u8, line, if (allow_selected) approval_allow_label else approval_deny_label)) return line;
    } else return line;
    if (start >= end) return line;
    return std.fmt.allocPrint(a, "{s}{s}{s}{s}{s}", .{ line[0..start], if (allow_selected) theme.approval_allow else theme.reverse, line[start..end], theme.reset, line[end..] });
}

fn putToneLine(writer: *Io.Writer, a: std.mem.Allocator, row: usize, line: []const u8, columns: usize, tone: []const u8) !void {
    const safe = try text.sanitize(a, line, 65536);
    var pos: usize = 0;
    var width: usize = 0;
    // 只显示第一行；按字素簇累计宽度（而非字节），宽字符不会被截成半个。
    while (pos < safe.len and safe[pos] != '\n') {
        const cluster = text.nextCluster(safe, pos, width);
        if (width + cluster.width > columns) break;
        width += cluster.width;
        pos = cluster.end;
    }
    const styled = try std.fmt.allocPrint(a, "{s}{s}", .{ tone, safe[0..pos] });
    try putStyled(writer, row, styled);
}

// 测试用 Ui 构造器：使用 testing allocator，运行时与终端字段为 undefined（测试中不会访问）。

// Ordinary one-shot successes live in the display transcript, not the footer.
// Keep the wording assertions on that record so an actionable footer can
// still own errors, approvals and pending queue state at the same time.

// Prior shell output with the cursor left on the physical bottom row, so the
// floating composer starts where a real terminal prompt stopped. No text
// reflow or native-viewport position is inferred from this fixture.

// Absolute row whose cells start with `prefix`; popup rows are only guaranteed
// to be adjacent and above the composer, not to sit at a fixed screen row.

// Check actual retained rows, including user output pushed into scrollback.

// Shared plain renderer reference: the exact Writer settings the bounded tail
// uses, so a live tail can be compared byte-for-byte at a given width.

// Compare physical glyph bytes while allowing equivalent SGR boundaries at a
// streaming checkpoint. Frame bytes themselves are checked separately below.

// Test fixture: commit real canonical rows through complete frames so the
// ACKed above rows are physically on the replay screen and the live tail is
// reduced to a compact footer. Returns each marker exactly once on screen.

// 验证：任务完成时 complete 会先排空 bridge 中残留的事件，canonical 内容覆盖草稿，最终结果不丢失。

// 验证：即使字节未超过 bridge 预算，超高的审批预览也会被截断，并且只能拒绝。

// 验证：审批必须与屏幕上真正显示的请求一致，且粘贴内容不能批准。

// 验证：粘贴内容中嵌入的结束标记不能伪造一次“允许”。

// 验证：canonical 推理内容保留显式的显示截断标记。

// ---- Remote adapter focused tests -------------------------------------------
// A fake backend proves UI-side ownership rules without sockets, daemon code or
// a real Runtime: the client owns tasks/queues/approvals, and the UI only
// submits, acknowledges and renders.
