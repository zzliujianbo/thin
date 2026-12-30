//! Composer and transcript layout, native scrolling and frame assembly.
const tui = @import("../tui.zig");
const Ui = tui.Ui;
const delivery_module = @import("delivery.zig");
const frames_module = @import("frames.zig");
const login_module = @import("login.zig");
const menus_module = @import("menus.zig");
const navigation_module = @import("navigation.zig");
const notices_module = @import("notices.zig");
const queue_module = @import("queue.zig");
const requests_module = @import("requests.zig");
const settings_module = @import("settings.zig");
const tools_module = @import("tools.zig");
const activity = @import("../activity.zig");
const background_status = @import("../../core/background_status.zig");
const body_stream = @import("../body_stream.zig");
const command_menu_module = @import("../command_menu.zig");
const composer_layout = @import("../composer_layout.zig");
const frame_layout = @import("../frame_layout.zig");
const frame_renderer = @import("../frame_renderer.zig");
const inbox = @import("../../core/inbox.zig");
const jobs_panel = @import("../jobs_panel.zig");
const markdown = @import("../markdown.zig");
const menu_frame = @import("../menu_frame.zig");
const notices = @import("../notice.zig");
const picker_module = @import("../model_picker.zig");
const presentation = @import("../presentation.zig");
const provider_picker_module = @import("../provider_picker.zig");
const records_module = @import("../record.zig");
const resume_picker_module = @import("../resume_picker.zig");
const settings_menu_module = @import("../settings_menu.zig");
const std = @import("std");
const tail_frame = @import("../tail_frame.zig");
const task_panel = @import("../task_panel.zig");
const terminal_module = @import("../terminal.zig");
const text = @import("../text.zig");
const theme = @import("../theme.zig");
const tool_views_module = @import("../tool_views.zig");
const welcome_view = @import("../welcome.zig");
const BackgroundWindow = jobs_panel.BackgroundWindow;
const Connection = tui.Connection;
const Copy = notices.Copy;
const FrameRecord = tui.FrameRecord;
const Io = std.Io;
const Kind = records_module.Kind;
const Record = records_module.Record;
const TaskWindow = task_panel.TaskWindow;
const configured = tui.configured;
const editorDisplay = frame_renderer.editorDisplay;
const putInputLine = frame_renderer.putInputLine;
const putLine = frame_renderer.putLine;
const putStyled = frame_renderer.putStyled;
const putToneLine = frame_renderer.putToneLine;
const tool_window = tui.tool_window;
const BatchRows = @import("../tool_stage.zig").BatchRows;

/// 审批选项必须完整可见才授予确认权限；Allow once 是较宽的一项。
pub fn approvalFits(self: *const Ui) bool {
    return self.size.rows >= 7 and self.size.columns -| 1 >= frame_renderer.approval_allow_label.len;
}

const PreparedComposer = struct {
    decoration: presentation.Prompt,
    layout: composer_layout.Layout,
    editable_text: []const u8 = "", // Folded, before terminal sanitization.
};

pub fn wallSeconds(self: *const Ui) i64 {
    return @intCast(@divFloor(Io.Clock.real.now(self.io).toMilliseconds(), 1000));
}

fn promptDecoration(self: *const Ui, a: std.mem.Allocator, state: Connection.State, cols: usize, busy: bool) !presentation.Prompt {
    const view = self.display.view(self.clock_ms);
    return presentation.prompt(a, state.model, view.context, cols, .{
        .project_dir = state.project_dir,
        .color_mode = self.connection.color_mode,
        .busy = busy and self.connection.display.animations,
        .streaming = busy and view.streaming and self.connection.display.animations,
        .now_ms = self.clock_ms,
        .phase = @intCast(self.fast_step),
        .rate_band = view.rate_band,
        .reasoning_effort = view.reasoning_effort,
        .command = self.command_mode,
    });
}

pub fn prepareComposer(self: *Ui, a: std.mem.Allocator, state: Connection.State, cols: usize) !PreparedComposer {
    const visible = try self.editor.displayText(a);
    const cursor = self.editor.displayOffset(self.editor.cursor);
    const prefix = try editorDisplay(a, visible[0..cursor]);
    const suffix = try editorDisplay(a, visible[cursor..]);
    const display_bytes = try std.mem.concat(a, u8, &.{ prefix, suffix });
    const decoration = try promptDecoration(self, a, state, cols, self.workingOnTask());
    // Modal authorization/secret layouts stay fixed. Idle LF debt first
    // obtains a single-row composer ACK even if a newer long draft arrived.
    const limit: usize = if (self.permission != null or self.stop_open or self.idle_breaks != 0) 1 else @min(composer_layout.max_rows, @max(1, self.size.rows -| 5));
    return .{
        .decoration = decoration,
        .layout = try composer_layout.layoutWithFirst(a, display_bytes, prefix.len, cols, cols -| text.width(decoration.plain), limit),
        .editable_text = visible,
    };
}

// Only rows at a physical margin or touching a wrap need sidecar entries.
// `index` is first in transcript/active-lines space, then in final wire order.
pub const NativeRow = struct {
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
    var split: tail_frame.Rows = .{ .rest = raw[begin..end] };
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
    borrowed_count: usize,
    painted_suffix: usize = 0,
    lines: []const []const u8,
};

pub fn drawTailBody(self: *Ui, writer: *Io.Writer, layout: TailBodyLayout) !usize {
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
        const visible_rows = @min(records_module.reasoning_tail_rows, content_body_rows);
        const start = layout.thinking_lines.len -| visible_rows;
        for (0..content_body_rows) |line| {
            try putStyled(writer, 1 + line, if (line < visible_rows and start + line < layout.thinking_lines.len) layout.thinking_lines[start + line] else "");
        }
        self.frame_permission = null;
        self.frame_delivery_reasoning = visible_rows != 0 and layout.thinking_lines.len != 0;
        self.frame_delivery_shown = true;
    } else {
        // Bounded live draft: only its last rows that fit are written,
        // and new rows grow naturally below the owned footprint. This
        // is not a regenerated history window.
        const content = layout.lines;
        const start = content.len -| content_body_rows;
        for (layout.active_marks) |mark| {
            const source = layout.borrowed_count + mark.index;
            if (source < start or source - start >= content_body_rows) continue;
            var mapped = mark;
            mapped.index = layout.transcript_rows + (source - start);
            try layout.physical.append(layout.a, mapped);
        }
        for (0..content_body_rows) |line| {
            if (start + line < content.len) {
                if (start + line < layout.borrowed_count or start + line >= content.len - layout.painted_suffix) {
                    // Already a complete, painted row. A second
                    // default-background EL would undo a user card's fill.
                    if (line != 0) try writer.writeAll("\r\n");
                    try writer.writeAll(content[start + line]);
                } else try putStyled(writer, 1 + line, content[start + line]);
            } else {
                // Retained footprint, not a content row. Use the existing
                // padding sentinel so exit can reclaim it after frame ACK.
                if (line != 0) try writer.writeAll("\r\n");
                try writer.writeAll("\x1b[0m\x1b[K");
            }
        }
        self.frame_permission = null;
        self.frame_delivery_shown = true;
        return start;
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
        const prompt: []const u8 = if (self.connection.display.chinese) (if (self.enteringWorkspace()) "工作空间 ID> " else "API 密钥> ") else if (self.enteringWorkspace()) "Workspace ID> " else "API key> ";
        try putInputLine(writer, a, rows, prompt, masks[0..count], cols);
        cursor_offset = tail_out.written().len;
        try writer.print("\r\x1b[{d}C", .{@min(cols, count + text.width(prompt) + 1) - 1});
    } else if (!modal and self.jobs != null) {
        const keys = " · ↑/↓ scroll · PgUp/PgDn · Esc/Ctrl+D";
        const zh_keys = " · ↑/↓ 滚动 · PgUp/PgDn · Esc/Ctrl+D";
        try putToneLine(writer, a, rows, if (self.connection.display.chinese) switch (self.jobs.?.kind) {
            .usage => "用量" ++ zh_keys,
            .jobs => "后台作业" ++ zh_keys,
            .agents => "子任务" ++ zh_keys,
            .todo => "任务清单" ++ zh_keys,
            .memory => if (self.jobs.?.memory_choice != null) "记忆 · ↑/↓ 选择 · Enter · Esc" else "记忆 · ← 菜单" ++ zh_keys,
        } else switch (self.jobs.?.kind) {
            .usage => "Usage" ++ keys,
            .jobs => "Background jobs" ++ keys,
            .agents => "Subagents" ++ keys,
            .todo => "Todo" ++ keys,
            .memory => if (self.jobs.?.memory_choice != null) "Memory · ↑/↓ select · Enter · Esc" else "Memory · ← menu" ++ keys,
        }, cols, theme.accent);
        cursor_offset = tail_out.written().len;
        try writer.writeAll("\r");
    } else if (!modal and self.proxy_address_open) {
        // The endpoint editor owns the composer line while the submenu
        // stays visible; nothing is saved before a fresh full frame.
        const value = try editorDisplay(a, self.editor.bytes.items);
        const label: []const u8 = if (self.connection.display.chinese) "地址> " else "Address> ";
        try putInputLine(writer, a, rows, label, value, cols);
        cursor_offset = tail_out.written().len;
        const typed = try editorDisplay(a, self.editor.bytes.items[0..self.editor.cursor]);
        const column = @min(cols -| 1, text.width(label) + text.width(typed));
        try writer.print("\r\x1b[{d}C", .{column -| 1});
    } else if (!modal and self.settings_open and !settings_module.settingsQueryOpen(self)) {
        const zh = self.connection.display.chinese;
        const label: []const u8 = if (self.display_open) (if (zh) "显示偏好> " else "Display> ") else if (zh) "设置> " else "Settings> ";
        try putInputLine(writer, a, rows, label, "", cols);
        cursor_offset = tail_out.written().len;
        try writer.print("\r\x1b[{d}C", .{@min(cols - 1, text.width(label))});
    } else if (!modal and self.resume_picker != null and self.resume_picker.?.git == null) {
        const picker = &self.resume_picker.?;
        const zh = self.connection.display.chinese;
        const label: []const u8 = switch (picker.kind) {
            .sessions => if (zh) "搜索会话" else "Sessions",
            .history => if (zh) "输入历史" else "History",
            .help => if (zh) "帮助" else "Help",
        };
        const n = picker.itemCount();
        const prefix = if (cols < 26) "?> " else try std.fmt.allocPrint(a, "{s} {d}/{d}> ", .{ label, if (n > 0) picker.selected + 1 else 0, n });
        const query = try editorDisplay(a, picker.query[0..picker.len]);
        var start: usize = 0;
        var width = text.width(query);
        while (width > cols -| (text.width(prefix) + 1) and start < query.len) {
            const cluster = text.nextCluster(query, start, 0);
            width -|= cluster.width;
            start = cluster.end;
        }
        try putInputLine(writer, a, rows, prefix, query[start..], cols);
        cursor_offset = tail_out.written().len;
        try writer.print("\r\x1b[{d}C", .{@min(cols - 1, text.width(prefix) + width)});
    } else if (!modal and self.provider_open) {
        const zh = self.connection.display.chinese;
        const label: []const u8 = if (self.provider_choices.aliases.len != 0) (if (zh) "退出登录> " else "Sign out of> ") else if (zh) "服务商> " else "Provider> ";
        try putInputLine(writer, a, rows, label, "", cols);
        cursor_offset = tail_out.written().len;
        try writer.print("\r\x1b[{d}C", .{@min(cols - 1, text.width(label))});
    } else if (!modal and (settings_module.settingsQueryOpen(self) or self.model_picker != null)) {
        const query = if (settings_module.settingsQueryOpen(self)) &self.editor else &self.model_picker.?.query;
        const decorated: []const u8 = if (self.connection.display.chinese) "搜索> " else "Search> ";
        const prefix = try editorDisplay(a, query.bytes.items[0..query.cursor]);
        var start: usize = 0;
        var width = text.width(prefix);
        while (width > cols -| (text.width(decorated) + 1) and start < prefix.len) {
            const cluster = text.nextCluster(prefix, start, 0);
            width -|= cluster.width;
            start = cluster.end;
        }
        const suffix = try editorDisplay(a, query.bytes.items[query.cursor..]);
        const end = frame_renderer.fittingBytes(suffix, cols -| (text.width(decorated) + width));
        const value = try std.fmt.allocPrint(a, "{s}{s}", .{ prefix[start..], suffix[0..end] });
        try putInputLine(writer, a, rows, decorated, value, cols);
        cursor_offset = tail_out.written().len;
        try writer.print("\r\x1b[{d}C", .{@min(cols, text.width(decorated) + width + 1) - 1});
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
                try frame_renderer.styledApprovalChoice(a, line, index, composer.layout.lines.len, self.permission.?.choice)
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

const Rows = []const []const u8;
const empty_rendered: markdown.Rendered = .{ .lines = &.{}, .total_lines = 0, .truncated = false };
const suggestion_label = "Suggestion ";
const frame_prefix = terminal_module.sync_begin ++ "\x1b[?25l\r";

/// All writes are staged in the frame arena. Only finishFrame publishes
/// delivery, cursor ownership and menu choices after the last byte is written.
pub fn draw(self: *Ui) !void {
    try beginFrame(self);
    var arena = try frames_module.takeFrameArena(self);
    errdefer arena.deinit();
    const a = arena.allocator();
    const state = self.connection.current();
    var view = try prepareView(self, a, &state);
    errdefer view.task_window.release(self.allocator);

    var doc: Transcript = .{ .out = .init(a) };
    errdefer self.discardFrameRecords(doc.frame_records.items);
    var history = try beginTranscript(self, &view, &doc);
    const stage = doc.stage_before_draft orelse try appendStage(self, &view, &doc);
    var footer = try planFooter(self, &view, &doc, &history, &stage);
    const popup = try planPopup(self, &view, &doc, &history, &footer);
    if (stage.reasoning_frame) |index| {
        if (popup.content_body_limit < 2) {
            _ = doc.lines.pop();
            doc.frame_records.items[index].tail_rows = 0;
        }
    }

    // If the top edge cuts through a failed call, hide its detached
    // diagnostic. A partial call still cannot prove delivery.
    const crop = doc.lines.items.len -| popup.content_body_limit;
    if (crop != 0 and self.stageCount() != 0) {
        for (doc.frame_records.items) |entry| {
            if (entry.tail_line_start >= crop or entry.tail_line_start + entry.tail_rows <= crop) continue;
            if (!tools_module.isStageRow(self, entry.record_id)) continue;
            @memset(doc.lines.items[crop..][0 .. entry.tail_line_start + entry.tail_rows - crop], "");
        }
    }

    const layout: Layout = .{ .view = &view, .stage = &stage, .footer = &footer, .popup = &popup };
    const viewport = try fitViewport(self, &doc, &history, layout);
    var next_history = try captureHistory(self, &view, &doc, &history, &viewport);
    errdefer next_history.deinit();
    try anchorTranscript(self, &view, &doc, &viewport);
    const tail = try paintTail(self, &doc, layout, &viewport);
    try encodeFrame(self, &doc, layout, &viewport, tail, history.committed_bytes.len);
    // All fallible work is complete. Transfer the snapshots and scratch arena.
    self.frame_arena = arena;
    self.frame_menu_history = next_history;
    stageFrame(self, &doc, &history, layout, &viewport, tail);
}

fn beginFrame(self: *Ui) !void {
    // Cadence is measured from the start of this draw, so its own work is
    // already counted before the next ordinary frame may be staged.
    self.last_draw_ms = self.clock_ms;
    if (self.disconnect) |*d| d.staged = false;
    self.frame_suggestion = null;
    self.displayed_suggestion = null;
    self.pending_codex_generation = null;
    self.frame_codex_return = false;
    queue_module.refreshStop(self);
    self.displayed_stop = null;
    self.frame_stop = null;
    self.refreshCommandMenu();
    try menus_module.refreshDirectoryMenu(self);
    self.displayed_menu.command = null;
    self.frame_menu = .{};
    self.frame_expand_editor = false;
    self.invalidatePermissionFrame();
    // This frame's delivery proof starts empty; only a written row can
    // promote it, and only `finishFrame` may publish it.
    self.frame_delivery_shown = false;
    self.frame_delivery_reasoning = false;
}

/// Snapshot connection-backed data before any other connection call.
const View = struct {
    a: std.mem.Allocator,
    state: *const Connection.State,
    cols: usize,
    native_width: bool,
    task_height: usize,
    bg: BackgroundWindow,
    task_window: TaskWindow,
    window_title: ?WindowTitle,
    codex_surface: bool,
    codex_return: bool,
    jobs_visible: bool,
    approval_lines: markdown.Rendered,
    queue_snapshot: inbox.Snapshot,
    queue_rows: usize,
    queue_space: usize,
    modal: bool,
    modal_fits: bool,
    prepared: ?PreparedComposer,
    composer_rows: usize,
    flow_allowed: bool,
    reversible_editor: bool,
    todo_desired: usize,
    activity_regions: usize,
    task_reserve: usize,
    startup_adjacent: bool,
};

/// Keep the complete OSC so a static panel can advance just the spinner
/// without another connection read, layout pass or screen acknowledgement.
pub const WindowTitle = struct {
    const prefix = "\x1b]2;";
    const limit = 255;
    buf: [prefix.len + limit + 1]u8 = undefined,
    len: usize = 0,
    spinner: ?activity.TitleSpinner = null,

    fn bytes(self: *const WindowTitle) []const u8 {
        return self.buf[0..self.len];
    }

    fn changed(self: *const WindowTitle, dir: ?[]const u8, busy: bool, now_ms: u64) ?WindowTitle {
        const base = std.fs.path.basename(dir orelse return null);
        const name = terminal_module.Terminal.safeTitle(if (base.len == 0) "/" else base);
        var next: WindowTitle = .{};
        if (busy) next.spinner = self.spinner orelse .{};
        const glyph = if (next.spinner) |*spin| spin.frame(now_ms) else "";
        const space: []const u8 = if (busy) " " else "";
        var end = @min(name.len, limit - glyph.len - space.len);
        while (end < name.len and name[end] & 0xc0 == 0x80) end -= 1;
        next.len = (std.fmt.bufPrint(&next.buf, prefix ++ "{s}{s}{s}\x07", .{ glyph, space, name[0..end] }) catch unreachable).len;
        return if ((self.spinner != null) == busy and std.mem.eql(u8, self.bytes(), next.bytes())) null else next;
    }

    pub fn advance(self: *WindowTitle, now_ms: u64) []const u8 {
        const spin = if (self.spinner) |*s| s else return "";
        if (now_ms < spin.next_ms) return "";
        const glyph = spin.frame(now_ms);
        @memcpy(self.buf[prefix.len..][0..glyph.len], glyph);
        return self.bytes();
    }

    /// Backpressure may have delayed the OSC long past its draw time.
    pub fn written(self: *WindowTitle, now_ms: u64) void {
        if (self.spinner) |*spin| spin.next_ms = now_ms +| activity.title_spinner_interval_ms;
    }
};

fn prepareView(self: *Ui, a: std.mem.Allocator, state: *const Connection.State) !View {
    const cols = self.size.chromeColumns();
    const native_width = self.natural_flow and self.terminal.exactPhysicalColumns(self.size.columns);
    const task_height = if (notices_module.taskAreaMounted(self)) self.size.rows else 0;
    // current() may refresh borrowed projections during layout. Own the
    // visible job prefix before making any other connection call.
    // Preserve the compact, guarded caption for one job; expanded rows
    // use the same protected command previews as the read-only jobs list.
    const bg_jobs: []const background_status.Job = if (state.background.active_count == 1 and state.background.latest != null)
        &.{state.background.latest.?}
    else
        state.background.rows();
    const bg: BackgroundWindow = .{ .jobs = try a.dupe(background_status.Job, bg_jobs[0..@min(bg_jobs.len, task_height)]), .total = if (task_height == 0) 0 else state.background.active_count };
    var task_window = try TaskWindow.capture(self.allocator, tui.taskView(state.*), self.task_top, task_height);
    errdefer task_window.release(self.allocator);
    try task_window.trackCompletions(self.allocator, self.observed_tasks, self.clock_ms);
    // The composer also animates for settings requests and session sync.
    // Only an accepted main task owns the title spinner.
    const window_title = self.title.changed(state.project_dir, self.busy and self.connection.display.animations, self.clock_ms);
    self.display.seed(state.initial_context);
    self.display.setEffort(state.reasoning_effort);
    const codex_surface = self.codex_open or self.codex_opening or self.codex_quarantine;
    const codex_return = self.codex_quarantine and !self.codex_open and !self.codex_opening;
    if (self.jobs != null and !navigation_module.jobsContextCurrent(self)) self.closeJobs();
    const jobs_visible = self.jobs != null and self.permission == null and !self.stop_open and !codex_surface;
    const normal_composer = (self.resume_picker == null or self.resume_picker.?.git != null) and !jobs_visible and !codex_surface and !self.secret_mode and !self.secret_quarantine and !self.settings_open and !self.provider_open and self.model_picker == null;
    const approval_lines = if (self.permission) |permission| try markdown.render(a, permission.description, .{ .columns = @max(1, cols), .max_lines = null, .markdown = false }) else empty_rendered;
    if (self.permission) |*permission| {
        permission.clipped = permission.clipped or approval_lines.truncated or approval_lines.total_lines > approval_lines.lines.len;
        if (permission.clipped) permission.choice = .deny;
    }
    const queue_snapshot = self.queueSnapshot();
    // The local inbox can return sixteen previews. Only its newest three
    // participate in layout, just like the remote queue.
    const queue_rows = @min(3, queue_snapshot.preview_count);
    const queue_space = queue_rows + @as(usize, @intFromBool(queue_rows != 0));
    const confirmation_visible = !self.secret_mode and !self.secret_quarantine and !codex_surface;
    const modal_text: ?[]const u8 = if (!confirmation_visible) null else if (self.stop_open) blk: {
        const title = try std.fmt.allocPrint(a, "{s} | " ++ Copy.current_task ++ " {d} " ++ Copy.next_turn ++ " {d}", .{ if (self.busy) "Task running" else "Task ended", queue_snapshot.steering, queue_snapshot.follow_up });
        const safe: []const u8 = if (self.stop_danger) "Continue" else "> Continue";
        const action: []const u8 = if (!self.busy) "Clear queue" else if (queue_snapshot.steering + queue_snapshot.follow_up == 0) "Stop task" else "Stop and clear queue";
        const danger = try std.fmt.allocPrint(a, "{s}{s}", .{ if (self.stop_danger) "> " else "", action });
        break :blk try std.fmt.allocPrint(a, "{s}: [{s} / {s}]", .{ title, safe, danger });
    } else if (self.permission) |permission| blk: {
        // One line when both choices fit; otherwise one choice per row.
        // Labels carry their own padding so the inverse block never moves
        // the measured text.
        break :blk if (permission.clipped)
            try a.dupe(u8, frame_renderer.approval_deny_label)
        else if (frame_renderer.approval_allow_label.len + 2 + frame_renderer.approval_deny_label.len <= cols)
            try std.fmt.allocPrint(a, " {s} {s}", .{ frame_renderer.approval_allow_label, frame_renderer.approval_deny_label })
        else
            try std.fmt.allocPrint(a, "{s}\n{s}", .{ frame_renderer.approval_allow_label, frame_renderer.approval_deny_label });
    } else null;
    var modal_fits = false;
    const prepared: ?PreparedComposer = if (modal_text) |value| blk: {
        const layout = try composer_layout.layout(a, value, value.len, cols, 3);
        modal_fits = layout.total_rows <= 3 and layout.total_rows <= self.size.rows -| 4;
        if (modal_fits) break :blk .{ .decoration = .{ .plain = "", .styled = "" }, .layout = layout };
        const fallback = "Resize to confirm";
        break :blk .{ .decoration = .{ .plain = "", .styled = "" }, .layout = try composer_layout.layout(a, fallback, fallback.len, cols, 1) };
    } else if (normal_composer) try prepareComposer(self, a, state.*, cols) else null;
    const composer_rows: usize = if (prepared) |value| value.layout.lines.len else 1;
    const flow_allowed = self.size.rows >= 7 and cols >= 8 and
        self.permission == null and !jobs_visible and self.resume_picker == null and self.model_picker == null and !self.provider_open and !self.settings_open and
        !self.commandMenuVisible() and !self.stop_open and !self.secret_mode and !self.secret_quarantine;
    // Editing is a reversible crop, not progress of the response. Keep
    // the same stream retirement budget as the single-row composer.
    const reversible_editor = self.natural_flow and normal_composer and modal_text == null;
    // The exact task page is fitted after status, body and queue layout.
    // Reserve a bounded footprint already when deciding stream retirement.
    const todo_desired = if (task_height != 0) self.todo_panel.desired() else 0;
    const activity_regions = frame_layout.activityCount(task_height, task_window, bg) + @as(usize, @intFromBool(todo_desired != 0));
    // Budget the same compact lists the footer will actually paint. On a
    // short screen the five hidden Todo items can otherwise crowd out prose.
    const stage_reserve = if (flow_allowed and self.busy and self.stageCount() != 0) self.stageCount() + 1 else 0;
    const task_reserve = if (stage_reserve != 0 and activity_regions != 0) blk: {
        const chrome = composer_rows + 2;
        break :blk frame_layout.regions(self.size.rows, task_height, chrome + queue_space + stage_reserve, chrome, true, task_window, self.task_top, bg, todo_desired).activity_rows;
    } else @min(task_height -| composer_rows, task_window.footprint(task_height -| composer_rows) + bg.desired() + activity_regions + todo_desired);
    const startup_adjacent = if (self.startup) |*line| line.adjacent else false;
    return .{
        .a = a,
        .state = state,
        .cols = cols,
        .native_width = native_width,
        .task_height = task_height,
        .bg = bg,
        .task_window = task_window,
        .window_title = window_title,
        .codex_surface = codex_surface,
        .codex_return = codex_return,
        .jobs_visible = jobs_visible,
        .approval_lines = approval_lines,
        .queue_snapshot = queue_snapshot,
        .queue_rows = queue_rows,
        .queue_space = queue_space,
        .modal = modal_text != null,
        .modal_fits = modal_fits,
        .prepared = prepared,
        .composer_rows = composer_rows,
        .flow_allowed = flow_allowed,
        .reversible_editor = reversible_editor,
        .todo_desired = todo_desired,
        .activity_regions = activity_regions,
        .task_reserve = task_reserve,
        .startup_adjacent = startup_adjacent,
    };
}

/// Accumulated output before encoding. Physical marks describe the released
/// rows, active marks describe the mutable lines before the viewport crop.
const Transcript = struct {
    out: Io.Writer.Allocating,
    physical: std.ArrayList(NativeRow) = .empty,
    active_marks: std.ArrayList(NativeRow) = .empty,
    frame_records: std.ArrayList(FrameRecord) = .empty,
    lines: std.ArrayList([]const u8) = .empty,
    open_native_body: bool = false,
    welcome_suffix: Rows = &.{},
    releasing_welcome: bool = false,
    quick_tail: std.ArrayList([]const u8) = .empty,
    preview_notice: ?*Record = null,
    stage_before_draft: ?Stage = null,
    report_preview: bool = false,
    canonical_output: bool = false,
    divider: ?Ui.DividerCut = null,
    transcript_rows: usize = 0,
    previous_kind: ?Kind = null,
    previous_gap: bool = false,

    fn endsWithGap(self: *const Transcript) bool {
        return if (self.lines.items.len == 0) self.previous_gap else endsWithBlank(self.lines.items);
    }
};

const History = struct {
    release_idle: bool,
    valid: bool,
    break_count: u16,
    idle_prompt: []const u8,
    committed_bytes: []const u8,
    above: Rows,
    loans: Rows,
    old_editor_loan: Rows,
    borrowed: Rows,
    prior_visible: Rows,
    old_shown: usize,
    committed_rows: usize,
};

/// A popup can temporarily cover the user's question. When the whole
/// covering area survives, put back only those hidden rows that still fit.
/// Never reinstate history above it or the old menu's input authority.
fn coveredAfterResize(self: *const Ui) Rows {
    if (self.resize_rows == 0) return &.{};
    const history = self.menu_history orelse return &.{};
    if (self.resize_rows != self.tail_height or history.editor_loan != 0) return &.{};
    if (self.size.columns < self.tail_size.columns) {
        for (history.borrowed) |line| {
            if (frame_renderer.rowWidth(line) >= self.size.columns) return &.{};
        }
    }
    return history.borrowed;
}

// Committing a picker refusal or login refresh while the welcome is still
// replaceable would put the result above the panel on the next redraw.
fn welcomeSuffix(self: *Ui, view: *const View, records: []Record) !Rows {
    if (records.len == 0 or !requests_module.freshWelcome(self) or !self.natural_flow or self.idle_breaks != 0 or
        self.abandon_tail or self.size.rows < 7 or view.cols < 16) return &.{};
    // Leave space for the composer, its separator, a hint and the leading gap.
    const limit = self.size.rows -| (view.composer_rows + 3);
    var rows: std.ArrayList([]const u8) = .empty;
    for (records) |*record| {
        if (record.welcome_followup == .none) return &.{};
        try record.layout(self.allocator, view.cols);
        const gap = record.welcome_followup != .login_refresh or rows.items.len != 0;
        if (rows.items.len + @intFromBool(gap) + record.lines.len > limit) return &.{};
        if (gap) try rows.append(view.a, theme.reset ++ "\x1b[K");
        for (record.lines) |line| {
            var painted: Io.Writer.Allocating = .init(view.a);
            if (record.kind.userCard()) try putUserCard(&painted.writer, line) else try putStyled(&painted.writer, 1, line);
            try rows.append(view.a, painted.written());
        }
    }
    return rows.items;
}

fn beginTranscript(self: *Ui, view: *const View, doc: *Transcript) !History {
    const writer = &doc.out.writer;
    const scan = self.recordScan();
    const pending_transcript = for (self.records.items[scan.start..]) |record| {
        if (record.kind != .reasoning and !record.output) break true;
    } else false;
    const release_idle = self.tail_welcome_rows == 0 and !view.codex_surface and !self.tail_effort_hint and self.tail_task_rows == 0 and self.tail_activity_extra == 0 and self.idleBreaksDrawable() and !pending_transcript and !self.abandon_tail and
        self.tail_snapshot != null and (self.tail_bottom or self.tail_relative) and self.tail_height != 0 and self.tail_composer_rows == 1 and self.tail_cursor_rows_up == 0 and
        self.tail_size.columns == self.size.columns and self.tail_size.rows == self.size.rows;
    const break_count: u16 = if (release_idle) @min(256, self.idle_breaks) else 0;

    // Reclaim only our last complete live tail, never the user's earlier rows.
    // Batch visible presentation as well as writes: large canonical commits
    // must scroll, and row-by-row correctness alone still exposes mid-frame
    // footer/body states. Unsupported terminals retain the same safe diffs.
    try writer.writeAll(frame_prefix);
    if (view.window_title) |*title| try writer.writeAll(title.bytes());
    var idle_prompt: []const u8 = "";
    if (release_idle) {
        // Repair the old composer before releasing it: Ctrl-U/backspace and
        // Enter may share a read batch after a nonempty draft was ACKed.
        // Only the prompt, never that now-deleted draft, becomes history.
        const decoration = try promptDecoration(self, view.a, view.state.*, view.cols, false);
        idle_prompt = try std.fmt.allocPrint(view.a, "{s}{s}\x1b[K", .{ decoration.styled, theme.reset });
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

    self.frame_clear_end = doc.out.written().len;
    const history_valid = !self.abandon_tail and (self.tail_bottom or self.tail_relative) and self.tail_size.columns == self.size.columns and
        self.tail_size.rows == self.size.rows and self.menu_history != null;
    const above: []const []const u8 = if (history_valid) self.menu_history.?.above else &.{};
    const loans = if (history_valid and !release_idle) self.menu_history.?.borrowed else coveredAfterResize(self);
    const old_editor_loan = if (loans.len != 0) loans[0..self.menu_history.?.editor_loan] else loans;
    var borrowed = loans[old_editor_loan.len..];
    const old_shown = if (borrowed.len != 0) self.menu_history.?.editor_shown else 0;

    // Native scrollback is an appendable document, not a sliding window.
    // Completed records are released once and never regrouped, re-laid out
    // or replayed here; only the still-mutable tail joins `lines`.
    const mutable_rows = @max(1, self.size.rows -| (3 + view.composer_rows + view.task_reserve));
    const single_mutable = if (view.reversible_editor) @max(1, self.size.rows -| (4 + view.task_window.footprint(view.task_height -| 1) + view.bg.desired())) else mutable_rows;
    doc.previous_gap = scan.previous_gap;
    doc.previous_kind = scan.previous_kind orelse if (view.startup_adjacent) @as(?Kind, .notice) else null;
    const records = self.records.items[scan.start..];
    for (records, scan.start..) |*record, index| {
        // The /login command may still need committing in the same frame
        // as its refresh. Only defer the suffix that follows the welcome.
        if (record.welcome_followup != .none and !doc.releasing_welcome) {
            doc.welcome_suffix = try welcomeSuffix(self, view, self.records.items[index..]);
            if (doc.welcome_suffix.len != 0) break;
        }
        // Activity is always reversible. A quick reply or a notice can
        // appear between two live calls and still owns its transcript row.
        if (record.kind == .tool and tools_module.isStageRow(self, record.id)) continue;
        try appendRecord(self, view, doc, record, index, single_mutable, mutable_rows);
        // Finish the answer's pages before writing its one-line summary.
        if (record.pending_output and doc.open_native_body and record.stream != null and record.stream.?.finished) break;
    }
    // A real transcript advance releases the borrowed prefix at its original
    // document coordinates before committing new rows. A menu-only redraw
    // instead keeps it reversible (no scrollback duplication).
    const committed_rows = doc.transcript_rows;
    const committed_bytes = doc.out.written()[self.frame_clear_end..];
    const prior_visible = borrowed;
    if (committed_rows != 0 or self.resize_rows != 0)
        try releaseBorrowedPrefix(view.a, &doc.out, self.frame_clear_end, &borrowed, &doc.transcript_rows, doc.physical.items);
    return .{
        .release_idle = release_idle,
        .valid = history_valid,
        .break_count = break_count,
        .idle_prompt = idle_prompt,
        .committed_bytes = committed_bytes,
        .above = above,
        .loans = loans,
        .old_editor_loan = old_editor_loan,
        .borrowed = borrowed,
        .prior_visible = prior_visible,
        .old_shown = old_shown,
        .committed_rows = committed_rows,
    };
}

// A Markdown paragraph break can already supply the visual separator.
// Use the rendered rows so styles and the source newline count do not matter.
fn endsWithBlank(rows: Rows) bool {
    return rows.len != 0 and text.styledGlyphEnd(rows[rows.len - 1]) == 0;
}

fn firstContentRow(rows: Rows) ?usize {
    for (rows, 0..) |line, i| {
        if (text.styledGlyphEnd(line) != 0) return i;
    }
    return null;
}

fn appendRecord(self: *Ui, view: *const View, doc: *Transcript, record: *Record, index: usize, single_mutable: usize, mutable_rows: usize) !void {
    const writer = &doc.out.writer;
    if (@import("builtin").is_test) self.draw_record_visits += 1;
    if (record.kind == .reasoning) return;
    const drafting = self.draft == index;
    if ((record.output or record.resume_divider == .printed) and !drafting) {
        doc.previous_kind = record.kind;
        doc.previous_gap = record.ends_with_gap;
        return;
    }
    // A finished /q can free the input slot while the main paragraph is
    // still streaming. Keep it below that paragraph until both can commit
    // in order, without splitting a line or table in native scrollback.
    if (record.kind == .quick and (doc.open_native_body or (self.draft != null and self.draft.? < index))) {
        try record.layout(self.allocator, view.cols);
        try doc.quick_tail.appendSlice(view.a, record.lines);
        return;
    }
    if (record.welcome_followup == .resume_blocked and (doc.open_native_body or (self.draft != null and self.draft.? < index))) {
        // Keep the latest refusal behind its unfinished body and preview its first row.
        doc.preview_notice = record;
        return;
    }
    // Only the current draft can receive later text chunks. A static
    // or committed body needs EOF before its final rows can drain.
    if (!drafting) if (record.stream) |stream| {
        if (stream.settlePreview()) {
            record.stream_written = 0;
            record.invalidate();
        }
        if (!stream.finished) {
            record.invalidate();
            try stream.finish();
        }
    };
    const native = view.native_width and record.stream != null;
    const body_columns = if (native) self.size.columns else @max(1, view.cols);
    try record.layout(self.allocator, body_columns);
    var drain_table_prefix = false;
    if (drafting and view.flow_allowed) if (record.stream) |stream| {
        if (stream.waiting_table) |start| {
            drain_table_prefix = delivery_module.tableWaitBlocksAdmission(self, record, start);
            if (drain_table_prefix and stream.abandonWaitingTable()) {
                record.invalidate();
                try record.layout(self.allocator, body_columns);
            }
        }
    };
    const preview = drafting and record.stream != null and record.stream.?.reversible;
    if (preview and !self.toolsPending() and (self.stageCount() != 0 or self.stage_reports.rows.items.len != 0)) {
        // Lay out the same stage as before the first reply byte. Only the
        // preview scrolls as the answer grows in the space left below it.
        doc.stage_before_draft = try appendStage(self, view, doc);
    }
    try doc.frame_records.append(view.a, .{ .record_id = record.id, .generation = record.stream_generation });
    const frame_record = &doc.frame_records.items[doc.frame_records.items.len - 1];
    const heading = if (record.interrupted) "Interrupted response — preview" else if (record.excerpt) "Display excerpt" else "";
    // The parser advances at frame boundaries for previews and final
    // answers. Only the final pass releases source to native history.
    const stream_record = record.stream != null;
    var prefix: usize = 0;
    if (!stream_record and record.flow_prefix != null) {
        if (record.flowMatches(@max(1, view.cols))) {
            prefix = record.flow_prefix.?.rowCount();
        } else if (self.permission == null and (!drafting or view.flow_allowed)) {
            // Do not clear/replay native history as Pi's regular renderer
            // can do. A revised/reflowed preview is explicitly superseded.
            try putToneLine(writer, view.a, 1, "Response revised — earlier stream preview above", view.cols, theme.muted);
            try writer.writeAll("\r\n");
            doc.transcript_rows += 1;
            _ = try record.stageFlow(self.allocator, 0);
        }
    }
    const first_rows = if (stream_record) record.stream_written == 0 else prefix == 0;
    // Keep the same gap for the live preview and its first committed rows.
    const user_card = record.kind.userCard();
    const gap_before = !doc.previous_gap and switch (record.kind) {
        .quick => true,
        // A standalone task summary shares the preceding record's gap.
        .notice => doc.previous_kind != null and (record.notice_duration_ms == null or
            record.body.items.len == 0 or record.notice_blank_around),
        .phase_reports => doc.previous_kind != null,
        .assistant => doc.previous_kind != null and doc.previous_kind != .assistant,
        else => user_card and doc.previous_kind != null,
    };
    // The separator already covers empty opening lines. Keep their source
    // indices for stream delivery and leave internal paragraph breaks alone.
    const leading = if (first_rows and record.kind == .assistant and heading.len == 0 and (gap_before or doc.previous_gap))
        firstContentRow(record.lines) orelse 0
    else
        0;
    // An approval is a reversible overlay, not a transcript advance.
    // Defer unseen canonical rows until it closes; otherwise opening a
    // full-height preview can scroll away the context it must restore.
    const finalized = view.cols >= 8 and !record.output and !drafting and self.permission == null;
    var stop = prefix;
    if (record.stream) |stream| {
        // An already displayed body can be temporarily cropped. Unseen
        // output still needs the real viewport budget: otherwise a new
        // delivery fence could wait forever behind an unchanged editor.
        const keep = if (record.delivery_visible >= stream.visibleSourceEnd()) single_mutable else mutable_rows;
        // Omitted opening rows take no viewport space. Retire them together
        // with the first real text so a redraw cannot revive half the gap.
        stop = if (finalized or drain_table_prefix) stream.releaseLimit(stream.visibleRows().len) else if (drafting and view.flow_allowed) stream.releaseAboveTail(keep + leading) else 0;
        record.pending_stream_rows = stop;
    } else {
        if (drafting and view.flow_allowed) {
            const wanted = @max(prefix, record.lines.len -| single_mutable);
            if (wanted > prefix and try record.stageFlow(self.allocator, wanted)) stop = wanted;
        }
        if (finalized) stop = record.lines.len;
    }
    if (!preview and (finalized or stop > prefix)) {
        if (first_rows and gap_before) {
            try putStyled(writer, 1, "");
            try writer.writeAll("\r\n");
            doc.transcript_rows += 1;
        }
        if (heading.len != 0 and (first_rows or finalized)) {
            try putToneLine(writer, view.a, 1, heading, view.cols, theme.muted);
            try writer.writeAll("\r\n");
            doc.transcript_rows += 1;
        }
        const start = @max(prefix, @min(leading, stop));
        try writeCommittedRows(self, view, doc, record, start, stop, finalized);
        if (finalized) {
            // Once an attempt needs native scrollback, the welcome can no
            // longer be placed before it, even if the editor shrinks later.
            if (record.welcome_followup != .none) doc.releasing_welcome = true;
            record.ends_with_gap = endsWithBlank(record.lines[prefix..stop]);
            // Every input card owns the gap before thinking, prose or tools.
            // Replacing the first response preserves the same blank row.
            if (user_card and !record.ends_with_gap) {
                record.ends_with_gap = true;
                try putStyled(writer, 1, "");
                try writer.writeAll("\r\n");
                doc.transcript_rows += 1;
            }
            record.pending_output = true;
            doc.canonical_output = true;
            if (!stream_record) _ = try record.stageFlow(self.allocator, 0);
        }
        prefix = stop;
    }
    frame_record.tail_line_start = doc.lines.items.len;
    if (stream_record and record.lines.len == 0 and view.flow_allowed and record.stream.?.hasMetadataProgress())
        frame_record.metadata_staged = true;
    if (drafting or (finalized and stream_record and record.stream.?.limit != .none)) {
        // A preview never flows to native scrollback. Even when a parser
        // page drains completely, show its newest row in the live window.
        const draft_rows = if (doc.stage_before_draft != null) @max(1, mutable_rows -| view.queue_space -| doc.lines.items.len) else mutable_rows;
        var end = record.lines.len;
        if (doc.stage_before_draft != null and view.flow_allowed and end -| leading > draft_rows) {
            // A paragraph break can fill a short preview with only empty
            // rows. Keep the last text visible until more prose arrives.
            while (end > leading and endsWithBlank(record.lines[0..end])) end -= 1;
            if (end == leading) end = record.lines.len;
        }
        const begin = if (preview and view.flow_allowed) @max(leading, end -| draft_rows) else @max(prefix, leading);
        if (prefix == 0 and first_rows) {
            // The gap belongs to the preceding transcript record. Once the
            // live stage is in between, an extra gap here can crop its first
            // report when the preview has just one row left.
            if (gap_before and doc.stage_before_draft == null and (record.lines.len != 0 or heading.len != 0))
                try doc.lines.append(view.a, "");
            if (heading.len != 0) {
                const headings = try markdown.render(view.a, heading, .{ .columns = @max(1, view.cols), .max_lines = 32, .markdown = false, .tone = .muted });
                try doc.lines.appendSlice(view.a, headings.lines);
            }
        }
        const report_line = if (preview and record.stage_report and self.toolsPending()) blk: {
            // An in-flight tool call already identifies this prose as the
            // next phase. Place it after earlier reports and before calls.
            const limit = mutable_rows -| (tool_window + 1);
            doc.report_preview = true;
            break :blk try self.stage_reports.preview(view.a, &doc.lines, view.cols, limit, record.body.items, if (record.stage_preview_ms) |ms| self.clock_ms -| ms else null);
        } else null;
        // Neither headings nor earlier reports prove delivery of this draft.
        frame_record.tail_line_start = doc.lines.items.len;
        if (native and report_line == null) {
            for (begin..end) |source| try NativeRow.mark(&doc.active_marks, view.a, record.stream.?, source, doc.lines.items.len + (source - begin));
        }
        const live_text = if (drafting and begin == 0 and !self.toolsPending()) try record.liveText(view.a) else null;
        if (report_line) |line| {
            try doc.lines.append(view.a, line);
        } else if (live_text) |line| {
            try doc.lines.append(view.a, line);
        } else try doc.lines.appendSlice(view.a, record.lines[begin..end]);
        // A finalized limited stream's tail is only a diagnostic, not
        // proof that its retained source was completely delivered.
        frame_record.tail_rows = if (drafting) doc.lines.items.len - frame_record.tail_line_start else 0;
    }
    captureRecord(doc, record, frame_record, stop, finalized);
}

fn putUserCard(writer: *Io.Writer, line: []const u8) !void {
    // Clear the old prompt at column zero, then color the unwritten
    // suffix only after the glyphs exist (BCE, no spaces).
    try writer.print(theme.reset ++ "\x1b[K{s}" ++ theme.user_background ++ "\x1b[K" ++ theme.reset, .{line});
}

fn writeCommittedRows(self: *Ui, view: *const View, doc: *Transcript, record: *const Record, prefix: usize, stop: usize, finalized: bool) !void {
    const writer = &doc.out.writer;
    const native = view.native_width and record.stream != null;
    for (record.lines[prefix..stop], prefix..) |line, source| {
        if (native) try NativeRow.mark(&doc.physical, view.a, record.stream.?, source, doc.transcript_rows);
        if (record.kind.userCard()) {
            try putUserCard(writer, line);
        } else {
            if (record.resume_divider == .pending and self.natural_flow and finalized and doc.physical.items.len == 0 and line.len != 0) {
                // putStyled emits reset + line + reset/EL. Count the
                // glyphs, not the later controls or decorative gap.
                const glyph_end = text.styledGlyphEnd(line);
                if (glyph_end != 0) doc.divider = .{ .id = record.id, .end = doc.out.written().len - self.frame_clear_end + theme.reset.len + glyph_end };
            }
            try putStyled(writer, 1, line);
        }
        try writer.writeAll("\r\n");
        doc.transcript_rows += 1;
    }
}

fn captureRecord(doc: *Transcript, record: *Record, frame_record: *FrameRecord, stop: usize, finalized: bool) void {
    // Display proof candidates, captured while this frame's render is
    // still pinned. Which of them survives is decided by the tail crop
    // below (a modal/crop never counts as visible).
    if (record.stream) |stream| {
        if ((record.stream_written != 0 or stop != 0) and
            (!finalized or stop < stream.visibleRows().len or stream.pendingBytes() != 0)) doc.open_native_body = true;
        frame_record.stream_full_end = stream.visibleSourceEnd();
        frame_record.stream_prefix_end = if (stream.reversible) 0 else delivery_module.bodyShownEnd(stream, stop);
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
    doc.previous_kind = record.kind;
    doc.previous_gap = finalized and record.ends_with_gap;
}

const WaitingRow = struct { entry: tool_views_module.Entry, first: usize, end: usize };

const Stage = struct {
    active_tool_line: ?usize = null,
    // Only a preview actually shown on screen can own a cancellation.
    waiting_rows: [tool_window]?WaitingRow = @splat(null),
    thinking_slot: bool = false,
    thinking: bool = false,
    thinking_lines: Rows = &.{},
    reasoning_frame: ?usize = null,
};

const StageLayout = struct {
    columns: usize,
    indent: bool = false,
    highlight_id: ?u64 = null,
    largest_number: u64 = 0,
    batches: [tool_window]BatchRows = @splat(.{}),
    active_slot: ?usize = null,
    const spaces: [20]u8 = @splat(' ');

    // Right-align ordinals across e.g. #99 and #100. Reserve this space
    // before clipping the label so counts and clocks keep their right edge.
    fn leading(self: StageLayout, number: u64) []const u8 {
        if (self.largest_number < 100 or self.columns < 44 or number == 0) return "";
        const width = records_module.numberWidth(self.largest_number, self.columns);
        return spaces[0..width -| records_module.numberWidth(number, self.columns)];
    }
};

/// Extras only use spare space. Reserve the editor, panels, notices, user
/// context and all live calls (including attached errors) before adding any.
fn stageLayout(self: *Ui, view: *const View, doc: *Transcript, ids: []const u64, visible: []const tool_views_module.Entry, extra_row: usize, detached_active: bool) !StageLayout {
    var layout = StageLayout{ .columns = @max(1, view.cols) };
    const reports = self.stage_reports.rows.items;
    const enabled = self.connection.display.detailed and view.cols >= 44 and !view.modal and
        !view.jobs_visible and self.quick == null and !self.commandMenuVisible();
    var needed = ids.len + visible.len + extra_row;
    for (ids, 0..) |id, slot| {
        const row = &self.records.items[self.record_index.get(id).?];
        layout.largest_number = @max(layout.largest_number, row.tool_number);
        if (row.batch == null) {
            needed += row.commandRowCount() - 1;
        } else if (!row.batch_not_started and row.command_spans.items[0].outcome != .denied) {
            layout.batches[slot].group = row.batch;
        }
    }
    for (visible, ids.len..) |entry, slot| {
        layout.largest_number = @max(layout.largest_number, entry.tool_number);
        if (self.active_tool) |active| if (active.display_key) |key| {
            if (key.eql(entry.key)) layout.active_slot = slot;
        };
        layout.batches[slot].group = tools_module.waitingBatch(self, entry);
    }
    if (self.active_tool) |active| {
        layout.largest_number = @max(layout.largest_number, active.tool_number);
        if (detached_active and !self.tool_views.awaiting_name) layout.active_slot = ids.len + visible.len;
        if (layout.active_slot) |slot| layout.batches[slot].group = active.caption.batch;
    }
    const reserved = view.composer_rows + view.task_reserve + view.queue_space +
        doc.lines.items.len + (if (doc.preview_notice != null) @as(usize, 2) else 0) + 3;
    // Reports belong to this task, not the rolling call window. Only
    // limit the painted suffix; a larger terminal can reveal older phases.
    const room = self.size.rows -| reserved;
    const latest: usize = @intFromBool(!doc.report_preview and reports.len != 0);
    if (view.flow_allowed) needed += BatchRows.select(&layout.batches, room -| needed -| latest);
    const count = if (doc.report_preview) 0 else @min(reports.len, @max(1, room -| needed));
    // Decorative details leave two rows for surrounding conversation.
    const extra = if (enabled) room -| 2 -| @max(needed, tool_window) -| count else 0;
    if (self.stage_highlight) |*highlight| {
        if (highlight.detail.height() <= extra and std.mem.indexOfScalar(u64, ids, highlight.id) != null)
            layout.highlight_id = highlight.id;
    }
    layout.indent = enabled and room >= needed + 2 and (reports.len != 0 or layout.highlight_id != null);
    if (layout.indent) layout.columns -= 2;
    try self.stage_reports.append(view.a, &doc.lines, view.cols, count, self.clock_ms);
    return layout;
}

fn appendStage(self: *Ui, view: *const View, doc: *Transcript) !Stage {
    var stage: Stage = .{};
    {
        const detached_active = if (self.active_tool) |active| if (active.display_key) |identity| self.tool_views.get(identity) == null else true else false;
        if (self.stageCount() != 0 or self.toolsPending()) {
            const extra_row = @as(usize, @intFromBool(detached_active or self.tool_views.awaiting_name));
            // New previews share the window with results. A withdrawal
            // restores the old results without changing their identities.
            const entries = self.tool_views.entries.items;
            const view_limit = @min(entries.len, tool_window - extra_row);
            const last_start = entries.len - view_limit;
            var view_start = if (self.tool_views.ready_count != 0) 0 else last_start;
            if (self.active_tool) |active| if (active.display_key) |identity| {
                for (entries, 0..) |entry, i| if (identity.eql(entry.key)) {
                    view_start = @min(i, last_start);
                    break;
                };
            };
            const visible = entries[view_start..][0..view_limit];
            const views = visible.len + extra_row;
            const settled = @min(self.stage_len, tool_window - views);
            const ids = self.stage_ids[self.stage_len - settled .. self.stage_len];
            const layout = try stageLayout(self, view, doc, ids, visible, extra_row, detached_active);
            const first_call = doc.lines.items.len;
            for (ids, 0..) |id, slot| {
                const row = &self.records.items[self.record_index.get(id).?];
                const pad = layout.leading(row.tool_number);
                try row.layout(self.allocator, layout.columns - pad.len);
                const first = doc.lines.items.len;
                try doc.lines.appendSlice(view.a, row.lines);
                if (pad.len != 0) doc.lines.items[first] = try std.mem.concat(view.a, u8, &.{ pad, row.lines[0] });
                try layout.batches[slot].append(view.a, &doc.lines, layout.columns, null);
                if (layout.highlight_id == id) {
                    try self.stage_highlight.?.detail.append(view.a, &doc.lines, layout.columns, self.connection.display.chinese);
                }
                // Same logical tail coordinates as draft rows. Final crop
                // (including popups) resolves visibility; an ACKed sparse
                // diff establishes the same physical tail as a full write.
                try doc.frame_records.append(view.a, .{
                    .record_id = id,
                    .generation = row.stream_generation,
                    .tail_line_start = first,
                    .tail_rows = doc.lines.items.len - first,
                });
            }
            // Use the existing composer tick. Never animate an approval, an
            // archived result or a queued sibling while another tool executes.
            const waiting_ms: ?u64 = if (self.connection.display.animations and self.busy and self.composerMounted() and !self.applying_history and
                self.tool_views.panel_preview == null and foregroundStatus(self) == null) self.clock_ms else null;
            for (visible, 0..) |entry, slot| {
                const first = doc.lines.items.len;
                const details = &layout.batches[settled + slot];
                const batch = details.group;
                const running = layout.active_slot == settled + slot;
                const current = if (self.tool_views.ready_count != 0) entry.ready and entry.order == 0 else entry.key.index == self.tool_views.preview_index;
                const preview_ms = if (current) waiting_ms else null;
                const pad = layout.leading(if (running) self.active_tool.?.tool_number else entry.tool_number);
                const columns = layout.columns - pad.len;
                if (running) {
                    stage.active_tool_line = doc.lines.items.len;
                    try tools_module.appendActiveCommand(self, view.a, &doc.lines, columns);
                } else if (batch) |group| {
                    try records_module.appendBatchLines(view.a, &doc.lines, entry.tool_number, group, columns, .pending, .{ .waiting_ms = preview_ms });
                } else try doc.lines.append(view.a, try self.waitingCommand(view.a, entry, columns, preview_ms));
                if (pad.len != 0) doc.lines.items[first] = try std.mem.concat(view.a, u8, &.{ pad, doc.lines.items[first] });
                try details.append(view.a, &doc.lines, layout.columns, if (running) tools_module.toolClock(self) else null);
                if (self.active_tool == null) {
                    var painted = entry;
                    painted.caption.batch = batch;
                    stage.waiting_rows[slot] = .{ .entry = painted, .first = first, .end = doc.lines.items.len };
                }
            }
            if (self.tool_views.awaiting_name) {
                const label = try presentation.singleLine(view.a, "Tool…", layout.columns);
                var placeholder: Io.Writer.Allocating = .init(view.a);
                try presentation.writePreviewName(&placeholder.writer, label, waiting_ms);
                try placeholder.writer.writeAll(theme.reset);
                try doc.lines.append(view.a, placeholder.written());
            } else if (detached_active) {
                stage.active_tool_line = doc.lines.items.len;
                const pad = layout.leading(self.active_tool.?.tool_number);
                try tools_module.appendActiveCommand(self, view.a, &doc.lines, layout.columns - pad.len);
                if (pad.len != 0) doc.lines.items[stage.active_tool_line.?] = try std.mem.concat(view.a, u8, &.{ pad, doc.lines.getLast() });
                try layout.batches[settled + visible.len].append(view.a, &doc.lines, layout.columns, tools_module.toolClock(self));
            }
            if (layout.indent) {
                for (doc.lines.items[first_call..]) |*line| {
                    line.* = try std.mem.concat(view.a, u8, &.{ theme.muted ++ "│ " ++ theme.reset, line.* });
                }
            }
        } else if (!doc.report_preview) {
            const room = self.size.rows -| (view.composer_rows + view.task_reserve + 3 + view.queue_space);
            try self.stage_reports.append(view.a, &doc.lines, view.cols, @max(1, room), self.clock_ms);
        }
    }
    const replaced = delivery_module.reasoningReplaced(self);
    const reasoning = if (replaced) null else self.reasoning;
    // Waiting and reasoning share one row above the queue and Todo. Keep the
    // body window for overlays and other views without a live status row.
    stage.thinking_slot = view.flow_allowed and !view.codex_surface and self.busy and
        !replaced and !self.commandKind() and self.mode != .compacting;
    stage.thinking = !stage.thinking_slot and self.stageCount() == 0 and self.stage_reports.rows.items.len == 0 and reasoning != null;
    if (reasoning) |index| {
        const record = &self.records.items[index];
        if (!record.output) {
            // The thinking window is a real display obligation while it is
            // active: it is replaced by UX rules, never ignored silently.
            try record.layout(self.allocator, @max(1, view.cols));
            const latest = record.lines[record.lines.len -| records_module.reasoning_tail_rows..];
            const start = doc.lines.items.len;
            if (stage.thinking_slot or stage.thinking) {
                stage.thinking_lines = latest;
            } else if (latest.len != 0) {
                // The transient row follows the retained tool results.
                // Cropping the stage also limits this entry’s delivery proof.
                try doc.lines.appendSlice(view.a, latest);
                stage.reasoning_frame = doc.frame_records.items.len;
            }
            try doc.frame_records.append(view.a, .{
                .record_id = record.id,
                .generation = record.stream_generation,
                .reasoning = true,
                .tail_line_start = start,
                .tail_rows = doc.lines.items.len - start,
            });
        }
    }
    return stage;
}

const Footer = struct {
    secret_lines: markdown.Rendered,
    picker_rows: picker_module.Rows,
    hint_line: []const u8,
    suggestion: ?Ui.SuggestionFrame,
    generating: bool,
    effort_hint: bool,
    hint_tone: []const u8,
    confirming_disconnect: bool,
    status_rows: usize,
    reasoning_line: ?[]const u8,
    response_gap: bool,
    menu_visible: bool,
    modal_overlay: bool,
    ordinary_editor: bool,
    retain_commit: bool,
    hint_hash: u64,
    compact_single: bool,
    compact: bool,
    above_content: bool,
    borrowed_content: bool,
    ordinary_gap: bool,
    trailing_gap: bool,
    separator: usize,
    quick_rows: Rows,
    activity_gap: usize,
    regions: frame_layout.Regions,
};

fn planFooter(self: *Ui, view: *View, doc: *Transcript, history: *History, stage: *const Stage) !Footer {
    const secret_destination = if (self.secret_mode) blk: {
        if (self.enteringWorkspace()) break :blk "Alibaba Cloud Bailian · Beijing\nOptional workspace ID. Leave blank for the public endpoint.\nEnter to continue to API key.";
        if (self.secret_provider) |id| {
            const base = if (self.login_workspace) |workspace| try workspace.baseUrl(view.a) else id.baseUrl();
            break :blk try std.fmt.allocPrint(view.a, "API key for {s}\nBase URL: {s}\nEnter saves the key locally. Use /model to select a model.", .{ id.label(), base });
        }
        const secret_state = self.connection.current();
        if (secret_state.model.len == 0) break :blk try std.fmt.allocPrint(view.a, "API key for current endpoint\nBase URL: {s}\nEnter saves locally; no network request is made here", .{secret_state.base_url});
        break :blk try std.fmt.allocPrint(view.a, "API key for model {s}\nBase URL: {s}\nEnter saves locally; no network request is made here", .{ secret_state.model, secret_state.base_url });
    } else "";
    const secret_lines = if (self.secret_mode) try markdown.render(view.a, secret_destination, .{ .columns = @max(1, view.cols), .max_lines = 8, .markdown = false }) else empty_rendered;
    // The question already contains queue counts. Keep unrelated persistent
    // notices, but do not repeat the stop confirmation or queue summary.
    const picker_rows = if (self.model_picker) |*picker| try picker.rowsWithProviders(view.a, view.state.selection_name orelse view.state.model, view.state.context_limit, view.state.models, view.cols, 10, .{ .current = view.state.context_official, .models = view.state.model_context_official }, view.state.model_disabled, view.state.model_providers) else picker_module.Rows{ .lines = &.{}, .can_confirm = false };
    const modal_hint = if (view.modal) try self.hint(view.a, view.state.*) else "";
    var hint_line: []const u8 = if (view.codex_surface) blk: {
        if (self.notice.kind == .quiet or self.notice.kind == .waiting)
            break :blk if (view.codex_return) "" else "Esc cancels";
        if (view.codex_return and view.state.codex_login.status == .failed and self.notice.kind == .codex_failure) break :blk self.notice.text;
        if (self.notice.kind == .callback_hint) break :blk self.notice.text;
        break :blk if (view.codex_return) "Login closed" else "Esc cancels";
    } else if (!view.modal) try self.hint(view.a, view.state.*) else if (self.stop_open and self.notice.kind == .confirm_stop) "" else modal_hint;
    if (!view.modal and !view.codex_surface and hint_line.len == 0)
        hint_line = picker_rows.hint orelse "";
    if (!view.modal and !view.codex_surface and !view.jobs_visible) {
        const zh = self.connection.display.chinese;
        if (self.resume_picker) |picker| {
            if (picker.git == null) hint_line = switch (picker.kind) {
                .help => if (picker.len == 0)
                    (if (zh) "Tab 命令或快捷键  输入搜索  ↑↓ 浏览  Esc 关闭" else "Tab Commands/shortcuts  Type to search  ↑↓ Browse  Esc Close")
                else
                    (if (zh) "Ctrl+U 清空  ↑↓ 浏览  Esc 关闭" else "Ctrl+U Clear  ↑↓ Browse  Esc Close"),
                .history => if (zh) "输入关键词搜索  Enter 回填草稿  Esc 取消" else "Type to search  Enter Restore draft  Esc Cancel",
                .sessions => if (zh) "输入标题、目录或 ID  Enter 恢复  Esc 取消" else "Search title, folder or ID  Enter Resume  Esc Cancel",
            };
        } else if (self.commandMenuVisible() and self.directory_menu == null and self.command_menu.selected < self.command_matches.len) {
            const keys: []const u8 = if (zh) "↑↓ 选择  Tab 补全  Enter 确认  Esc 关闭" else "↑↓ Select  Tab Complete  Enter Choose  Esc Close";
            const group = command_menu_module.category(self.command_matches.commands[self.command_menu.selected], zh);
            hint_line = try std.fmt.allocPrint(view.a, "{d}/{d}  {s}  {s}", .{ self.command_menu.selected + 1, self.command_matches.len, group, keys });
        }
    }
    const has_activity = view.activity_regions != 0;
    const suggestion = self.suggestionFrame(view.state.*);
    const generating = suggestion != null and suggestion.?.status == .generating;
    var effort_hint = false;
    var hint_tone: []const u8 = theme.muted;
    self.refreshDisconnect();
    const confirming_disconnect = self.disconnect != null;
    if (confirming_disconnect) {
        hint_line = if (view.cols >= tui.disconnect_hint.len) tui.disconnect_hint else if (view.cols >= tui.disconnect_short.len) tui.disconnect_short else "^D again";
    } else if (generating) {
        hint_line = suggestion_label ++ presentation.running_glyph;
    } else if (view.flow_allowed and !view.codex_surface and !view.modal and hint_line.len == 0) {
        const flash = if (self.idle_breaks == 0) login_module.flashingEffort(self) else null;
        if (flash) |level| {
            hint_line = try std.fmt.allocPrint(view.a, "Thinking: {s}", .{level});
            hint_tone = theme.effortColor(self.effort_flash.?.level);
            effort_hint = true;
        }
    }
    const conversation = view.flow_allowed and !view.codex_surface and
        (self.records.items.len != 0 or self.busy or has_activity or self.quick != null or view.queue_snapshot.preview_count != 0);
    const waiting = conversation and (self.workingOnTask() or self.quick != null) and
        self.active_tool == null and self.draft == null and self.reasoning == null;
    const reasoning_line = if (stage.thinking_slot and stage.thinking_lines.len != 0) stage.thinking_lines[0] else null;
    // Before the first tool or answer, keep the same lower separator that
    // a single line of prose will need when it replaces this row.
    const response_gap = stage.thinking_slot and doc.previous_kind == .user and doc.lines.items.len == 0 and
        !has_activity and view.queue_snapshot.preview_count == 0 and self.quick == null and doc.preview_notice == null;
    const status_rows = @as(usize, @intFromBool(hint_line.len != 0 or waiting or stage.thinking_slot)) + @intFromBool(response_gap);
    const menu_visible = !view.codex_surface and !history.release_idle and self.commandMenuVisible();
    const modal_overlay = view.jobs_visible or self.codex_open or self.stop_open or self.permission != null or menu_visible or
        self.resume_picker != null or self.model_picker != null or self.provider_open or self.settings_open;
    const ordinary_editor = view.reversible_editor and !modal_overlay;
    self.frame_welcome_rows = 0;
    // This is replaceable UI, never a record. The native mode line and
    // SSH connection preface already own the mode and SSH project path.
    if (requests_module.freshWelcome(self) and !doc.releasing_welcome and ordinary_editor and view.flow_allowed and !history.release_idle and
        self.idle_breaks == 0 and !self.abandon_tail and !has_activity and !confirming_disconnect and
        !stage.thinking and doc.lines.items.len == 0 and doc.preview_notice == null and
        self.stageCount() == 0 and !self.toolsPending() and !self.remoteSynchronizing())
    {
        const panel = try welcome_view.rows(view.a, .{
            .project = if (self.ssh_entry) null else view.state.project_dir,
            .home = self.connection.home_dir,
            .model = if (configured(view.state.*)) view.state.model else "",
            .provider = view.state.provider,
            .alias = view.state.selection_name,
            .login = self.welcome_login,
            .chinese = self.connection.display.chinese,
            .can_resume = self.remote() != null,
        }, view.cols, self.size.rows -| (view.composer_rows + status_rows + 2 + history.borrowed.len + doc.welcome_suffix.len));
        if (panel.len != 0) {
            if (!doc.endsWithGap()) try doc.lines.append(view.a, "");
            try doc.lines.appendSlice(view.a, panel);
            self.frame_welcome_rows = doc.lines.items.len;
        }
    }
    try doc.lines.appendSlice(view.a, doc.welcome_suffix);
    // A loan may cover only previously ACKed rows. When the new batch cannot
    // stay fully visible alongside the expanded draft (or has native wraps
    // which MenuHistory cannot retain), publish it at ordinary geometry first.
    // The next fresh draw can then borrow the actual post-commit suffix.
    const queue_space = view.queue_space;
    const occupied = history.committed_rows + doc.lines.items.len + view.composer_rows + 1 + status_rows + view.task_reserve + queue_space;
    const retain_commit = ordinary_editor and view.composer_rows > 1 and history.committed_rows != 0 and
        doc.divider == null and doc.physical.items.len == 0 and !stage.thinking and
        occupied <= self.size.rows;
    if (ordinary_editor and history.old_editor_loan.len != 0 and view.composer_rows > 1 and history.committed_rows != 0 and !retain_commit) {
        const layout = &view.prepared.?.layout;
        layout.first_row += layout.cursor_row;
        layout.lines = layout.lines[layout.cursor_row..][0..1];
        layout.cursor_row = 0;
        view.composer_rows = 1;
        self.frame_expand_editor = true;
    }
    if (history.old_shown != 0 and history.committed_rows == 0 and ordinary_editor and view.composer_rows == 1) {
        var shown = history.borrowed[0..history.old_shown];
        try releaseBorrowedPrefix(view.a, &doc.out, self.frame_clear_end, &shown, &doc.transcript_rows, doc.physical.items);
        history.borrowed = history.borrowed[history.old_shown..];
    }
    // Hide only a previously ACKed idle hint. A newly published diagnostic
    // gets its own row even if an empty Enter arrived in the same batch.
    const hint_hash = std.hash.Wyhash.hash(0, hint_line);
    const compact_single = !generating and !has_activity and ((history.release_idle and !self.idle_notice_barrier and self.tail_hint_hash == hint_hash) or
        ((self.compact_composer and self.compact_hint_hash == hint_hash) and
            !self.busy and self.permission == null and !self.stop_open and !self.settings_open and
            !view.jobs_visible and !self.provider_open and !self.codex_open and self.resume_picker == null and self.model_picker == null and !self.commandMenuVisible() and
            !self.secret_mode and !self.secret_quarantine and !stage.thinking));
    const compact = compact_single and (history.release_idle or view.composer_rows == 1);
    const popup_requested = view.jobs_visible or self.codex_open or self.stop_open or self.settings_open or self.provider_open or
        self.resume_picker != null or self.model_picker != null or (!history.release_idle and self.commandMenuVisible()) or
        (self.permission == null and view.queue_snapshot.preview_count != 0);
    const above_content = for (history.above) |line| {
        if (!std.mem.eql(u8, line, "\x1b[0m\x1b[K")) break true;
    } else view.startup_adjacent;
    // Restoring known blank borrowed rows does not create body content.
    const borrowed_content = for (history.loans) |line| {
        if (!std.mem.eql(u8, line, "\x1b[0m\x1b[K")) break true;
    } else false;
    const body_present = doc.previous_kind != null or doc.preview_notice != null or doc.lines.items.len != 0 or borrowed_content or doc.transcript_rows != 0 or above_content or
        self.permission != null or self.secret_mode or stage.thinking;
    const trailing_gap = !stage.thinking and doc.endsWithGap();
    // Reserve an independent inline tail while the question streams. Never
    // borrow the task's live row, cursor, or an approval/notification slot.
    const quick_rows: Rows = show: {
        if (self.quick == null and doc.quick_tail.items.len == 0) break :show &.{};
        if (!view.flow_allowed or view.modal or doc.preview_notice != null or view.codex_surface) break :show &.{};
        const available = self.size.rows -| (view.composer_rows + status_rows + 2 + view.task_reserve + queue_space);
        if (available < 4) break :show &.{};
        if (self.quick) |*live| {
            try live.record.layout(self.allocator, view.cols);
            try doc.quick_tail.appendSlice(view.a, live.record.lines);
        }
        const lines = doc.quick_tail.items;
        const top: usize = @intFromBool(!trailing_gap);
        const count = @min(lines.len, available - top);
        const rows = try view.a.alloc([]const u8, count + top);
        if (top != 0) rows[0] = "";
        @memcpy(rows[top..], lines[lines.len - count ..]);
        break :show rows;
    };
    // A quick answer or report already supplies its last blank row. A
    // queue, live tool or task list below it needs its own boundary.
    const separate = popup_requested or (quick_rows.len == 0 and body_present and
        (!trailing_gap or doc.preview_notice != null or self.secret_mode));
    // The position hint already separates the command rows from the draft.
    const ordinary_gap = !compact and separate and !view.modal and !(menu_visible and hint_line.len != 0 and self.directory_menu == null);
    // If a notice owns the status line, use the gap above it for the
    // thought. Keep the same gap while waiting for the next chunk.
    const stacked_hint = stage.thinking_slot and hint_line.len != 0;
    const separator: usize = @intFromBool(ordinary_gap and ((!has_activity and !stacked_hint) or doc.preview_notice != null));
    const activity_gap: usize = @intFromBool(stacked_hint or has_activity or (conversation and doc.preview_notice != null));
    const chrome_rows = quick_rows.len + if (compact) @as(usize, 1) else view.composer_rows + separator + activity_gap + status_rows;
    var body_reserve = @as(usize, @intFromBool(body_present)) + @intFromBool(stage.reasoning_frame != null);
    if (view.flow_allowed and self.busy and self.stageCount() != 0)
        body_reserve = @max(body_reserve, @min(doc.lines.items.len, self.stageCount() + 1));
    if (self.stageCount() != 0 and view.bg.total != 0) {
        const last = &self.records.items[self.record_index.get(self.stage_ids[self.stageCount() - 1]).?];
        const needed = last.lines.len + @intFromBool(doc.previous_kind != null) + @as(usize, @intFromBool(stage.reasoning_frame != null));
        if (needed <= view.task_height -| (chrome_rows + queue_space)) body_reserve = @max(body_reserve, needed);
    }
    const base_reserved = chrome_rows + queue_space + body_reserve;
    const regions = frame_layout.regions(self.size.rows, view.task_height, base_reserved, chrome_rows, separate, view.task_window, self.task_top, view.bg, view.todo_desired);
    return .{
        .secret_lines = secret_lines,
        .picker_rows = picker_rows,
        .hint_line = hint_line,
        .suggestion = suggestion,
        .generating = generating,
        .effort_hint = effort_hint,
        .hint_tone = hint_tone,
        .confirming_disconnect = confirming_disconnect,
        .status_rows = status_rows,
        .reasoning_line = reasoning_line,
        .response_gap = response_gap,
        .menu_visible = menu_visible,
        .modal_overlay = modal_overlay,
        .ordinary_editor = ordinary_editor,
        .retain_commit = retain_commit,
        .hint_hash = hint_hash,
        .compact_single = compact_single,
        .compact = compact,
        .above_content = above_content,
        .borrowed_content = borrowed_content,
        .ordinary_gap = ordinary_gap,
        .trailing_gap = trailing_gap,
        .separator = separator,
        .quick_rows = quick_rows,
        .activity_gap = activity_gap,
        .regions = regions,
    };
}

const Popup = struct {
    candidate_menu: bool,
    resume_rows: resume_picker_module.Rows,
    provider_rows: provider_picker_module.Rows,
    settings_rows: settings_menu_module.Rows,
    menu_rows: command_menu_module.Rows,
    preview: Rows,
    queue: []const inbox.Preview,
    link: presentation.CodexLink,
    codex_prompt: []const u8,
    lines: Rows,
    selected_line: ?usize,
    command_popup: bool,
    checked_mask: u16,
    count: usize,
    gap: usize,
    content_body_limit: usize,
};

fn planPopup(self: *Ui, view: *const View, doc: *const Transcript, history: *const History, footer: *Footer) !Popup {
    const candidate_menu = view.jobs_visible or footer.menu_visible or self.settings_open or self.provider_open or self.model_picker != null or self.resume_picker != null;
    // The popup gap is not a transcript row. When there is no ACKed
    // prefix to restore, leave the last native row in the viewport too:
    // an exit cannot move the cursor backward into terminal scrollback.
    const protect_native = view.startup_adjacent and candidate_menu and !view.modal and history.above.len == 0 and history.loans.len == 0;
    const candidate_limit = footer.regions.body_limit -| 1 -| @intFromBool(protect_native);
    const job_rows = if (view.jobs_visible) try self.jobs.?.rows(self.allocator, view.cols, candidate_limit) else &.{};
    if (self.resume_picker) |*picker| picker.chinese = self.connection.display.chinese;
    const resume_rows = if (self.resume_picker) |*picker| try resume_picker_module.rows(view.a, picker, view.cols, candidate_limit, view.state.project_dir) else resume_picker_module.Rows{};
    footer.picker_rows.fit(candidate_limit);
    if (self.model_picker) |*picker| try picker.captureChoice(view.a, footer.picker_rows.selected_choice);
    const provider_rows = if (self.provider_open) try provider_picker_module.rowsWithStatus(view.a, self.provider_picker, self.provider_choices, view.state.configured_providers, view.cols, candidate_limit, view.state.model_providers, self.connection.display.chinese) else provider_picker_module.Rows{ .lines = &.{} };
    const settings_snapshot: settings_menu_module.Snapshot = .{
        .chinese = self.connection.display.chinese,
        .image_enabled = view.state.image_enabled,
        .image_model = view.state.image_model,
        .suggestion_model = view.state.suggestion_model,
        .proxy_configured = view.state.proxy_configured,
        .proxy_address = view.state.proxy_address,
        .proxy_port = view.state.proxy_port,
        .proxy_model_count = view.state.proxy_models.len,
        .global_settings_available = view.state.global_settings_available,
        .limits = view.state.limits,
    };
    const settings_rows = if (self.display_open) try settings_menu_module.displayRows(view.a, self.settings_menu, self.connection.display, view.cols, candidate_limit) else if (self.settings_open) blk: {
        const menu: menu_frame.Settings = if (self.settings_value_picker) |picker|
            .{ .value = picker }
        else if (self.proxy_open)
            .{ .proxy = .{ .models = view.state.models, .selected = view.state.proxy_models } }
        else if (self.proxy_sub_open)
            .proxy_menu
        else if (self.settingsModelOpen())
            .{ .model = .{ .fallback = settings_module.settingsFallback(self), .models = settings_module.settingsModels(self, view.state.*) } }
        else
            .root;
        const lossy = if (settings_module.settingsPasteField(self)) |field| field.lossy.* else false;
        break :blk try menu.rows(view.a, self.settings_menu, settings_snapshot, view.state.model_providers, self.editor.bytes.items, lossy, view.cols, candidate_limit);
    } else settings_menu_module.Rows{ .lines = &.{} };
    const directory_popup = footer.menu_visible and self.directoryEditing() and self.directory_menu != null;
    // At the bottom a longer slash list can push an unowned row into
    // scrollback. Page through choices inside the recoverable footprint.
    const restorable = (self.tail_height + history.above.len) -| (footer.regions.footer_rows + 1 + history.borrowed.len);
    const slash_limit = if (self.natural_flow and self.tail_bottom and history.valid and doc.transcript_rows == 0 and restorable != 0)
        @min(candidate_limit, restorable)
    else
        candidate_limit;
    const menu_rows = if (directory_popup) try self.directory_menu.?.rows(view.a, self.command_menu.selected, view.cols, candidate_limit) else if (footer.menu_visible) try command_menu_module.localizedRows(view.a, self.command_matches, self.command_menu.selected, view.cols, slash_limit, self.connection.display.chinese) else command_menu_module.Rows{ .lines = &.{} };
    if (footer.menu_visible and !directory_popup) self.command_menu.selected = @min(self.command_menu.selected, self.command_matches.len - 1);
    // Menus and the queue share one bottom-pinned slot. Borrow the newest
    // entries from this frame's snapshot only when the queue owns that slot.
    const show_queue = !view.codex_surface and self.permission == null and (!candidate_menu or (view.modal and self.stop_open));
    const end = view.queue_snapshot.preview_count;
    // Keep the last working row visible even on a seven-row terminal.
    const live_body = doc.lines.items.len != 0 or self.reasoning != null;
    const queue_limit = candidate_limit -| @intFromBool(!view.modal and live_body);
    const shown = if (show_queue) @min(queue_limit, view.queue_rows) else 0;
    const queue = view.queue_snapshot.previews[end - shown .. end];
    // A genuine hint occupies one of the three rows immediately above the
    // question; never let it push the plain preview farther away.
    const preview_limit = @as(usize, 3) -| footer.status_rows;
    const preview_count = if (view.modal and self.permission != null and !self.stop_open) @min(@min(preview_limit, candidate_limit), view.approval_lines.lines.len) else 0;
    const preview_start = @min(self.permission_scroll, view.approval_lines.lines.len -| preview_count);
    const preview = view.approval_lines.lines[preview_start .. preview_start + preview_count];
    const codex_view = &view.state.codex_login;
    const input_open = self.codex_open and !self.codex_opening and !self.codex_quarantine and !self.codex_submitted and
        !self.secret_mode and !self.secret_quarantine and
        !self.codex_cancel_waiting and !self.hasAsync(.codex_login) and self.codex_generation == codex_view.generation and codex_view.status == .pending;
    const url = if (input_open) tui.codexAuthorizationUrl(codex_view) else "";
    const link = presentation.CodexLink.fit(url, view.cols, view.native_width, footer.regions.body_limit);
    const codex_prompt: []const u8 = if (view.codex_return)
        presentation.CodexLink.returnHint(view.cols)
    else if (link.rows != 0)
        presentation.CodexLink.callbackHint(view.cols)
    else if (url.len != 0)
        "Resize terminal to show login link"
    else if (self.codex_submitted or self.codex_cancel_waiting or self.codex_open)
        "Waiting for Codex login..."
    else
        "Opening Codex login...";
    const popup_lines: Rows = if (view.codex_surface or (view.modal and self.stop_open)) &.{} else if (view.modal and self.permission != null) preview else if (view.jobs_visible) job_rows else if (self.settings_open) settings_rows.lines else if (self.provider_open) provider_rows.lines else if (self.model_picker != null) footer.picker_rows.lines else if (self.resume_picker != null) resume_rows.lines else if (footer.menu_visible) menu_rows.lines else &.{};
    const selected_line = if (self.codex_open or self.stop_open or self.permission != null) @as(?usize, null) else if (self.settings_open) settings_rows.selected_line else if (self.provider_open) provider_rows.selected_line else if (self.model_picker != null) footer.picker_rows.selected_line else if (self.resume_picker != null) resume_rows.selected_line else menu_rows.selected_line;
    // Slash candidates tint only the command token; the description stays
    // muted. Other candidate popups keep their existing full-row tone.
    const command_popup = footer.menu_visible and !directory_popup and !self.codex_open and !(view.modal and (self.stop_open or self.permission != null));
    const checked_mask: u16 = if (self.stop_open) 0 else if (self.provider_open) provider_rows.checked_mask else if (self.model_picker != null) footer.picker_rows.checked_mask else 0;
    const popup_count = popup_lines.len + queue.len + link.rows;
    const popup_gap: usize = @intFromBool(popup_count != 0 and !view.modal and footer.quick_rows.len == 0 and !footer.trailing_gap);
    const content_body_limit = footer.regions.body_limit -| (popup_count + popup_gap);
    return .{
        .candidate_menu = candidate_menu,
        .resume_rows = resume_rows,
        .provider_rows = provider_rows,
        .settings_rows = settings_rows,
        .menu_rows = menu_rows,
        .preview = preview,
        .queue = queue,
        .link = link,
        .codex_prompt = codex_prompt,
        .lines = popup_lines,
        .selected_line = selected_line,
        .command_popup = command_popup,
        .checked_mask = checked_mask,
        .count = popup_count,
        .gap = popup_gap,
        .content_body_limit = content_body_limit,
    };
}

/// Frozen after sizing. Later passes can adjust the transcript and its
/// borrowed rows without changing the measured footer or popup.
const Layout = struct {
    view: *const View,
    stage: *const Stage,
    footer: *const Footer,
    popup: *const Popup,
};

const Viewport = struct {
    show_thinking: bool,
    anchored: bool,
    editing: bool,
    needs_anchor: bool,
    rows: usize,
    borrow_count: usize,
    hidden_rows: usize,
    shown_count: usize,
    tail_row_shift: usize,
    height: usize,
    scroll: usize,
    pad: usize,
    visible_height: usize,
    saved_loans: Rows,
    origin: ?terminal_module.Entry,
    active_count: usize,
    activity_hold: usize,
};

fn fitViewport(self: *Ui, doc: *Transcript, history: *History, layout: Layout) !Viewport {
    const view = layout.view;
    const stage = layout.stage;
    const footer = layout.footer;
    const popup = layout.popup;
    self.frame_resume_generation = null;
    self.frame_resume_running = false;
    // Reasoning resumes into its own downward window. A closed popup,
    // approval or secret prompt may have borrowed ACKed rows above this
    // tail; put them back at their original coordinates before the window
    // can paint over them. They join the tail as an ordinary transcript
    // prefix, so this frame defers (thinking_deferred) and the window
    // appears on the next complete ACK.
    const reasoning_resumes = stage.thinking and popup.count == 0 and
        self.permission == null and !self.secret_mode and !self.secret_quarantine;
    if (reasoning_resumes or view.modal) try releaseBorrowedPrefix(view.a, &doc.out, self.frame_clear_end, &history.borrowed, &doc.transcript_rows, doc.physical.items);
    // Transient reasoning owns a downward-growing window inside the tail. It
    // never borrows ACKed rows, so the committed user row above it is never
    // painted over. A pending canonical row in the same frame would also
    // grow the tail; defer the window to the next fresh frame instead of
    // committing reasoning rows. The initial tail==0 screen and an abandoned
    // tail keep their baseline geometry.
    const thinking_overlay = stage.thinking and doc.transcript_rows == 0 and history.valid and
        self.tail_height != 0 and !self.abandon_tail and !history.release_idle;
    const thinking_deferred = stage.thinking and !thinking_overlay and
        self.tail_height != 0 and !self.abandon_tail;
    const show_thinking = stage.thinking and !thinking_deferred;
    // When this frame must first commit transcript rows, schedule the real
    // reasoning paint on ACK rather than relying on a hidden composer pulse.
    self.frame_deferred_thinking = view.jobs_visible and thinking_deferred and self.size.rows >= 7 and view.cols >= 8 and
        stage.thinking_lines.len != 0 and popup.content_body_limit != 0;
    // Queued messages grow with the task lists. Covering committed rows
    // here would hide the very progress report the user is responding to.
    const overlay_visible = footer.modal_overlay or popup.lines.len != 0;
    const editing = footer.ordinary_editor and view.composer_rows > 1;
    const body_prefix = if (!overlay_visible) history.borrowed.len else if (editing) @min(history.old_shown, history.borrowed.len) else 0;
    const wanted_body = if (self.secret_mode) @min(footer.regions.body_limit, footer.secret_lines.lines.len) else if (show_thinking) @min(stage.thinking_lines.len, popup.content_body_limit) else @min(body_prefix + doc.lines.items.len, popup.content_body_limit);
    const wanted_rows = @min(self.size.rows, footer.regions.footer_rows + popup.count + popup.gap + wanted_body);
    // Keep the composer anchored across revisions and live row changes.
    const anchored = !history.release_idle and !self.abandon_tail and (self.tail_bottom or self.tail_relative) and
        self.tail_size.columns == self.size.columns and self.tail_size.rows == self.size.rows;
    const old_normal = (self.tail_height -| self.tail_task_rows -| self.tail_activity_extra -| self.tail_welcome_rows) -| if (self.natural_flow and anchored) self.tail_menu_extra else 0;
    const stable = if (anchored) old_normal -| doc.transcript_rows else 0;
    var rows = @min(self.size.rows, @max(wanted_rows, stable));
    // Keep only space already owned by this task. Newly visible prose and
    // calls reuse it immediately. Menus, resizing and completion release it.
    const activity_hold = if (anchored and self.busy and view.flow_allowed and !overlay_visible and !editing and
        self.tail_composer_rows == 1 and self.tail_menu_extra == 0 and self.tail_welcome_rows == 0)
        @min(self.tail_activity_extra + self.tail_task_rows, self.tail_height -| doc.transcript_rows -| rows)
    else
        0;
    rows += activity_hold;
    // Menus and multiline editing can cover ACKed rows. Never borrow
    // for inline confirmations or from unowned/reflowed history.
    const previous = self.tail_height - history.old_editor_loan.len; // origin after restoring editor loans
    var reusable = history.old_editor_loan;
    var shown_count: usize = 0;
    var loan: usize = 0;
    self.frame_menu_extra = 0;
    if (editing) {
        const single_footer = footer.quick_rows.len + footer.regions.activity_rows + (if (footer.compact_single) @as(usize, 1) else 1 + footer.separator + footer.activity_gap + footer.status_rows);
        const single_body = if (show_thinking) stage.thinking_lines.len else body_prefix + doc.lines.items.len;
        const normal = @min(self.size.rows, @max(stable, single_footer + popup.count + popup.gap + single_body));
        if (anchored and (doc.transcript_rows == 0 or (history.committed_rows != 0 and footer.retain_commit))) {
            const available = history.above.len + reusable.len + (if (history.committed_rows != 0) history.prior_visible.len else 0);
            const spill = if (history.valid and self.menu_history.?.end_known)
                @min(rows -| normal, (self.tail_end_floor + doc.transcript_rows + rows) -| (self.size.rows - 1 + previous))
            else
                rows -| normal;
            loan = @min(spill, available);
            rows -= @min(spill - loan, rows -| @max(normal, footer.regions.footer_rows + popup.count + popup.gap));
        }
        self.frame_menu_extra = rows -| normal;
        if (loan != 0 and history.committed_rows != 0) {
            // Logical order: old covered rows, old visible rows, then the
            // new commit. Return the old prefix, cover its contiguous ACKed
            // suffix, and paint EVERY new row once in the visible tail.
            // On the next commit those rows are themselves safe to lend.
            if (history.prior_visible.len != 0) reusable = try std.mem.concat(view.a, []const u8, &.{ reusable, history.prior_visible });
            const fresh = try view.a.alloc([]const u8, history.committed_rows);
            var split: tail_frame.Rows = .{ .rest = history.committed_bytes };
            for (fresh) |*line| line.* = split.next() orelse return error.InvalidTailFrame;
            // Keep committed_bytes pinned; rebuilding out must not overwrite it.
            var rebuilt: Io.Writer.Allocating = .init(view.a);
            try rebuilt.writer.writeAll(doc.out.written()[0..self.frame_clear_end]);
            doc.out = rebuilt;
            doc.transcript_rows = 0;
            history.borrowed = fresh;
            shown_count = fresh.len;
            rows += fresh.len;
        } else if (history.committed_rows == 0 and history.borrowed.len != 0) shown_count = history.old_shown;
    } else if (overlay_visible and !view.modal and doc.transcript_rows == 0) {
        loan = @min(rows -| previous, history.above.len + reusable.len);
    }
    const borrow_count = loan -| reusable.len;
    self.frame_borrow_rows = borrow_count;
    // Borrowed restoration rows and real content are never menu budget.
    // Keep the prior ordinary footprint even while its canonical prefix
    // advances, and account for newly borrowed rows separately.
    if (self.natural_flow and (popup.candidate_menu or popup.link.rows != 0) and !self.stop_open and self.permission == null and !self.secret_mode and !self.secret_quarantine) {
        // Child pickers share the parent's temporary footprint. Their hints
        // and search fields must not become a new minimum on dismissal.
        const normal_body = doc.lines.items.len != 0 or footer.borrowed_content or doc.transcript_rows != 0 or footer.above_content or stage.thinking or view.queue_snapshot.preview_count != 0;
        const normal_footer = view.composer_rows + @as(usize, @intFromBool(normal_body and !self.compact_composer and !footer.trailing_gap)) +
            @intFromBool(self.records.items.len != 0 and !self.compact_composer) + footer.regions.bg_rows;
        const normal_content = normal_footer + @min(self.size.rows -| normal_footer, history.borrowed.len + doc.lines.items.len);
        self.frame_menu_extra = rows -| @max(normal_content, (old_normal -| doc.transcript_rows) +| loan);
    }
    // Reconcile only the difference at the old origin. A repeated editor
    // frame returns no rows; a partial shrink returns the leading rows at
    // their original coordinates, ahead of any genuinely new transcript.
    const returning = reusable.len -| loan;
    var restored = reusable[0..returning];
    try releaseBorrowedPrefix(view.a, &doc.out, self.frame_clear_end, &restored, &doc.transcript_rows, doc.physical.items);
    var covered = reusable[returning..];
    if (borrow_count != 0) {
        covered = try std.mem.concat(view.a, []const u8, &.{ history.above[history.above.len - borrow_count ..], covered });
        history.above = history.above[0 .. history.above.len - borrow_count];
        var rebuilt: std.Io.Writer.Allocating = .init(view.a);
        try rebuilt.writer.writeAll(doc.out.written()[0..self.frame_clear_end]);
        try rebuilt.writer.print("\x1b[{d}A\r", .{borrow_count});
        self.frame_clear_end = rebuilt.written().len;
        doc.out = rebuilt;
    }
    const saved_loans = if (covered.len == 0) history.borrowed else if (history.borrowed.len == 0) covered else try std.mem.concat(view.a, []const u8, &.{ covered, history.borrowed });
    const hidden_rows = if (editing) covered.len else 0;
    history.borrowed = saved_loans[hidden_rows..];
    const active_lines = doc.lines.items;
    if (editing and !overlay_visible and shown_count == 0) {
        // Restored popup rows (not fresh commits) occupy fixed coordinates above the draft.
        // Cover their bottom edge as the editor grows; treating them like
        // live output would slide the newest prompts over earlier history.
        // Keep the entire loan in saved_loans for the shrinking frame.
        history.borrowed = history.borrowed[0..@min(history.borrowed.len, rows -| footer.regions.footer_rows -| active_lines.len)];
    }
    if (history.borrowed.len != 0) {
        var combined: std.ArrayList([]const u8) = .empty;
        try combined.appendSlice(view.a, history.borrowed);
        try combined.appendSlice(view.a, active_lines);
        doc.lines = combined;
    }
    // Record tail indices were captured before any borrowed rows were
    // prepended to the mutable tail; keep the coordinate shift explicit.
    const tail_row_shift: usize = history.borrowed.len;
    const needs_anchor = !history.release_idle and !anchored;
    const origin = if (needs_anchor and self.frame_offset == 0 and self.tail_height == 0 and !self.abandon_tail) blk: {
        var value = self.entry_origin orelse break :blk null;
        if (value.row >= self.size.rows or value.size.rows != self.size.rows or value.size.columns != self.size.columns) break :blk null;
        // The protected native line advanced the entry cursor, saturating
        // at the physical bottom. Its rows never enter frame/menu ownership.
        if (self.startup) |line| value.row = @intCast(@min(self.size.rows - 1, value.row + line.rows));
        break :blk value;
    } else null;
    const height = doc.transcript_rows + rows;
    const visible_height = @min(self.size.rows, height);
    const scroll = if (origin) |value| visible_height -| (self.size.rows - 1 - value.row) else 0;
    const pad = if (origin) |value| (self.size.rows - visible_height) -| (value.row + 1 - scroll) else 0;
    return .{
        .show_thinking = show_thinking,
        .anchored = anchored,
        .editing = editing,
        .needs_anchor = needs_anchor,
        .rows = rows,
        .borrow_count = borrow_count,
        .hidden_rows = hidden_rows,
        .shown_count = shown_count,
        .tail_row_shift = tail_row_shift,
        .height = height,
        .scroll = scroll,
        .pad = pad,
        .visible_height = visible_height,
        .saved_loans = saved_loans,
        .origin = origin,
        .active_count = active_lines.len,
        .activity_hold = activity_hold,
    };
}

fn captureHistory(self: *Ui, view: *const View, doc: *Transcript, history: *const History, viewport: *const Viewport) !tail_frame.MenuHistory {
    // Typing and streaming within the tail leave the acknowledged prefix
    // unchanged. Avoid rebuilding its index and copying up to 4 MiB per draw.
    if (history.valid and !history.release_idle and doc.transcript_rows == 0 and
        history.loans.len == 0 and viewport.saved_loans.len == 0 and
        history.above.len <= self.size.rows -| viewport.rows)
    {
        return self.menu_history.?.stageUnchanged();
    }
    var next_above: std.ArrayList([]const u8) = .empty;
    // Only explicitly blanked entry padding (or the conservative fallback's
    // blank viewport) can be borrowed, and only after a complete ACK.
    if (viewport.needs_anchor and !self.natural_flow) {
        const blank_count = @min(200, if (viewport.origin != null) viewport.pad else self.size.rows -| viewport.visible_height);
        for (0..blank_count) |_| try next_above.append(view.a, "\x1b[0m\x1b[K");
    } else try next_above.appendSlice(view.a, history.above);
    if (history.release_idle) {
        const old_rows = self.tail_snapshot.?.rows;
        if (self.tail_native) next_above.clearRetainingCapacity() else try next_above.appendSlice(view.a, old_rows[0 .. old_rows.len - 1]);
        for (0..history.break_count) |_| try next_above.append(view.a, history.idle_prompt);
    }
    if (doc.transcript_rows != 0) {
        var split: tail_frame.Rows = .{ .rest = doc.out.written()[self.frame_clear_end..] };
        // MenuHistory has no wrap metadata. Lend only the contiguous suffix
        // below the last protected group, never a subset of that group.
        const safe_from = if (doc.physical.items.len != 0) doc.physical.getLast().index + 1 else 0;
        if (safe_from != 0) next_above.clearRetainingCapacity();
        for (0..doc.transcript_rows) |i| {
            const line = split.next() orelse return error.InvalidTailFrame;
            if (i >= safe_from) try next_above.append(view.a, line);
        }
    }
    const above_count = @min(@min(next_above.items.len, self.size.rows -| viewport.rows), 200 -| viewport.saved_loans.len);
    var next_history: tail_frame.MenuHistory = try tail_frame.MenuHistory.capture(self.allocator, next_above.items[next_above.items.len - above_count ..], viewport.saved_loans);
    if (viewport.editing) {
        next_history.editor_loan = viewport.hidden_rows;
        next_history.editor_shown = viewport.shown_count;
    }
    return next_history;
}

fn anchorTranscript(self: *Ui, view: *const View, doc: *Transcript, viewport: *const Viewport) !void {
    // After a resize, overwrite the still-unwrapped suffix in full. If
    // reflow made the cursor line ambiguous, start on the next native row.
    if (!viewport.needs_anchor) return;
    var rebuilt: Io.Writer.Allocating = .init(view.a);
    try rebuilt.writer.writeAll(doc.out.written()[0..frame_prefix.len]);
    if (self.resize_rows != 0) {
        if (self.resize_rows > 1) try rebuilt.writer.print("\x1b[{d}A", .{self.resize_rows - 1});
    } else if (self.natural_flow) {
        try rebuilt.writer.writeAll("\r\n");
    } else {
        const reserve = @min(self.size.rows -| 1, (doc.transcript_rows + viewport.rows) -| 1);
        try rebuilt.writer.print("\x1b[{d}B", .{self.size.rows});
        if (viewport.origin != null) {
            for (0..viewport.scroll) |_| try rebuilt.writer.writeAll("\r\n");
            if (reserve != 0) try rebuilt.writer.print("\x1b[{d}A", .{reserve});
            if (viewport.pad != 0) try rebuilt.writer.print("\x1b[{d}A", .{viewport.pad});
            for (0..viewport.pad) |_| try rebuilt.writer.writeAll("\x1b[0m\x1b[K\r\n");
        } else {
            for (0..self.size.rows) |_| try rebuilt.writer.writeAll("\r\n");
            if (reserve != 0) try rebuilt.writer.print("\x1b[{d}A", .{reserve});
        }
        try rebuilt.writer.writeAll("\r");
    }
    self.frame_clear_end += rebuilt.written().len - frame_prefix.len;
    try rebuilt.writer.writeAll(doc.out.written()[frame_prefix.len..]);
    doc.out = rebuilt;
}

fn paintPopup(self: *Ui, view: *const View, writer: *Io.Writer, footer: *const Footer, popup: *const Popup, body_rows: usize, popup_span: usize, content_body_rows: usize) !void {
    // Explicit empty separator belongs to the tail and is repaired on
    // every frame, including short histories and narrow candidate windows.
    if (popup.gap != 0 and body_rows > popup_span)
        try putStyled(writer, 1 + content_body_rows, "");
    const first_row = 1 + content_body_rows + @min(popup.gap, body_rows -| popup_span);
    if (popup.queue.len != 0) {
        for (popup.queue[0..@min(popup_span, popup.queue.len)], 0..) |*entry, line| {
            try frame_renderer.putQueueLine(writer, view.a, first_row + line, entry, view.cols);
        }
        return;
    }
    // Shared provider palette for root, provider and model candidates.
    if (popup.link.rows != 0) {
        // One logical terminal line, counted as its full physical footprint.
        std.debug.assert(popup.link.rows == popup_span);
        try popup.link.write(writer, first_row);
    }
    for (0..@min(popup_span, popup.lines.len)) |line| {
        const memory_choice = view.jobs_visible and self.jobs.?.memory_choice != null and std.mem.startsWith(u8, popup.lines[line], ">");
        const tone = if (memory_choice or popup.selected_line == line) theme.selection else if (popup.command_popup) theme.command else theme.muted;
        const emphasis: ?usize = if (popup.command_popup)
            command_menu_module.labelBytes(self.command_matches.commands[popup.menu_rows.start + line])
        else
            null;
        if (self.permission != null and !self.stop_open) {
            try putStyled(writer, 1 + content_body_rows + line, popup.lines[line]);
        } else if (popup.lines.ptr == popup.resume_rows.lines.ptr and popup.resume_rows.marker_offsets[line] != 0) {
            try frame_renderer.putRunningLine(writer, view.a, first_row + line, popup.lines[line], view.cols, popup.resume_rows.marker_offsets[line], tone, theme.steady_dot);
        } else {
            try frame_renderer.putCandidateLine(writer, view.a, first_row + line, popup.lines[line], view.cols, tone, popup.checked_mask & (@as(u16, 1) << @intCast(line)) != 0, emphasis);
        }
    }
    if (!view.codex_surface and popup_span == popup.lines.len) {
        if (!self.stop_open and self.settings_open and popup.settings_rows.can_confirm and
            (!self.proxy_address_open or settings_module.addressFits(self, view.cols)))
        {
            self.frame_menu.settings.generation = self.settings_menu.generation;
            if (self.settingsModelOpen()) self.frame_menu.settings.picker = popup.settings_rows.picker_fingerprint;
            if (self.proxy_open) self.frame_menu.settings.proxy = popup.settings_rows.picker_fingerprint;
        }
        if (!self.stop_open and self.provider_open and popup.provider_rows.can_confirm) self.frame_menu.provider = self.provider_picker.generation;
        if (self.model_picker) |picker| {
            if (!self.stop_open and footer.picker_rows.can_confirm) {
                self.frame_menu.model_epoch = self.model_epoch;
                self.frame_menu.model_generation = picker.generation;
            }
        }
        if (!view.jobs_visible and !self.stop_open and !self.codex_open and self.permission == null and !self.secret_mode and !self.secret_quarantine and !self.settings_open and !self.provider_open and self.model_picker == null) {
            if (self.resume_picker) |picker| if (popup.resume_rows.can_confirm and !(picker.git != null and self.hasAsync(.submit))) {
                self.frame_resume_generation = picker.generation;
                self.frame_resume_running = popup.resume_rows.running_visible;
            };
        }
        if (!self.stop_open and footer.menu_visible and popup.menu_rows.can_confirm) self.frame_menu.command = self.command_menu.generation;
    }
}

/// A null status leaves the foreground waiting for the next response.
fn foregroundStatus(self: *const Ui) ?[]const u8 {
    if (self.connection.display.chinese) {
        if (!self.workingOnTask()) return if (self.quick != null) "正在回答快问" else null;
        if (self.mode == .awaiting_permission) return "等待审批";
        if (self.mode == .compacting) return "压缩中";
        if (self.tool_views.collecting_child) return "等待子任务";
        if (self.active_tool != null or self.mode == .executing_tool) return "正在使用工具";
        if (self.draft != null) return "回答中";
        if (self.reasoning != null) return "思考中";
        return null;
    }
    if (!self.workingOnTask()) return if (self.quick != null) "Answering /q" else null;
    if (self.mode == .awaiting_permission) return "Approval required";
    if (self.mode == .compacting) return "Compacting";
    if (self.tool_views.collecting_child) return "Waiting for subtask";
    // A tool start can reach the UI before the corresponding state update.
    if (self.active_tool != null or self.mode == .executing_tool) return "Running tool";
    if (self.draft != null) return "Responding";
    if (self.reasoning != null) return "Thinking";
    return null;
}

fn footerStatus(self: *const Ui, view: *const View, next_change: *?u16) ![]const u8 {
    if (foregroundStatus(self)) |status| return status;
    // Session sync and pending submissions can light the spinner before a task starts.
    const zh = self.connection.display.chinese;
    const response = "Waiting for response";
    const status = if (zh)
        (if (view.cols >= 8) "等待回复" else "等待")
    else if (self.busy and view.cols >= response.len) response else "Waiting";
    const start = self.response_wait_started_ms orelse return status;
    if (!self.busy or !self.display.meter.call_active or !self.connection.display.detailed or view.cols < 44 or
        self.taskKind() != .prompt or self.toolsPending() or self.command_mode or !notices_module.taskAreaMounted(self)) return status;

    const elapsed = self.clock_ms -| start;
    const wait: u16 = @intCast(if (elapsed < 2000) 2000 - elapsed else 1000 - elapsed % 1000);
    next_change.* = @min(next_change.* orelse wait, wait);
    if (elapsed < 2000) return status;

    var timer: [32]u8 = undefined;
    const time = @import("../elapsed.zig").elapsedSeconds(&timer, elapsed);
    const timed = try std.fmt.allocPrint(view.a, "{s} · {s}", .{ status, time });
    if (text.width(timed) > view.cols) return status;
    const hint = if (zh) "    Enter 补充 · Alt+Enter 排到下一轮" else "    Enter steer · Alt+Enter queue";
    if (self.tool_views.last_number != 0 or view.queue_snapshot.preview_count != 0 or
        text.width(timed) + text.width(hint) > view.cols) return timed;
    return std.mem.concat(view.a, u8, &.{ timed, hint });
}

fn paintStatus(self: *Ui, view: *const View, writer: *Io.Writer, footer: *const Footer, row: usize, next_change: *?u16) !void {
    if (footer.reasoning_line) |line| {
        try putStyled(writer, row, line);
        self.frame_delivery_reasoning = true;
    } else {
        const status = if (footer.hint_line.len == 0) try footerStatus(self, view, next_change) else "";
        try putToneLine(writer, view.a, row, status, view.cols, theme.muted);
    }
}

fn paintFooter(self: *Ui, doc: *Transcript, writer: *Io.Writer, layout: Layout, viewport: *const Viewport, popup_span: usize, content_body_rows: usize) !?u16 {
    const view = layout.view;
    const footer = layout.footer;
    const popup = layout.popup;
    var next_change: ?u16 = null;
    // Move the reserved slot as a unit. An empty thought must leave the
    // queue, panels and composer on the same rows as a visible thought.
    const before_panels = layout.stage.thinking_slot and (popup.queue.len != 0 or footer.regions.todo_rows != 0);
    var footer_row = content_body_rows + 1;
    if (before_panels) {
        try paintStatus(self, view, writer, footer, footer_row, &next_change);
        footer_row += 1;
    }
    // Keep a streaming /q with the conversation, above any S/F rows.
    for (footer.quick_rows) |line| {
        try putStyled(writer, footer_row, line);
        footer_row += 1;
    }
    const body_rows = viewport.rows - viewport.activity_hold - footer.regions.footer_rows;
    try paintPopup(self, view, writer, footer, popup, body_rows, popup_span, footer_row - 1);
    footer_row += body_rows - content_body_rows;

    var task_lines = footer.regions.band.lines(view.task_window, self.show_reasoning);
    task_lines.animations = self.connection.display.animations;
    // Paint in the same order as the footer budget above. Task paging
    // counts only its own rows; background overflow belongs to /jobs.
    if (!footer.compact and footer.separator != 0) {
        if (doc.preview_notice != null and view.flow_allowed and !view.codex_surface) {
            const notice = doc.preview_notice.?;
            try notice.layout(self.allocator, view.cols);
            try putStyled(writer, footer_row, notice.lines[0]);
        } else {
            try putLine(writer, view.a, footer_row, "", view.cols);
        }
        footer_row += 1;
    }
    // A running child can shrink from two rows to one. Anchor the task
    // list to its parent status, taking up the slack above the whole group.
    const hold_above = if (footer.regions.task_rows != 0) viewport.activity_hold else 0;
    for (0..hold_above) |_| {
        try putStyled(writer, footer_row, "");
        footer_row += 1;
    }
    if (footer.regions.body_activity_gap != 0) {
        try putLine(writer, view.a, footer_row, "", view.cols);
        footer_row += 1;
    }
    // Share the heading animation and elapsed-clock deadlines with the task panel.
    for (0..footer.regions.bg_rows) |i| {
        const line = try view.bg.line(self.clock_ms, self.size.columns, view.a, i, footer.regions.bg_rows);
        if (self.connection.display.animations and i == 0 and footer.regions.bg_rows > 1 and text.width(line.text) <= view.cols and configured(view.state.*)) {
            const phase = theme.panelPhase(self.clock_ms, 0);
            try frame_renderer.putPanelLine(writer, view.a, footer_row, line.text, view.cols, .{ .heading = phase });
            const wait = theme.headingWaitMs(self.clock_ms);
            next_change = @min(next_change orelse wait, wait);
        } else try putToneLine(writer, view.a, footer_row, line.text, view.cols, theme.muted);
        if (line.next_change_ms) |wait| next_change = @min(next_change orelse wait, wait);
        footer_row += 1;
    }
    if (footer.regions.between_lists != 0) {
        try putLine(writer, view.a, footer_row, "", view.cols);
        footer_row += 1;
    }
    var task_buf: task_panel.TaskLineBuffer = undefined;
    for (0..footer.regions.task_rows) |_| {
        const line = task_lines.next(&task_buf, view.cols, self.clock_ms);
        if (!self.connection.display.animations) task_lines.motion = null;
        if (task_lines.title) |title| {
            const begin = @min(title.begin, line.len);
            const end = @min(title.end, line.len);
            const name = try text.sanitize(view.a, line[begin..end], 65536);
            const styled = try std.mem.concat(view.a, u8, &.{ task_lines.tone, line[0..begin], theme.tool_name, name, theme.muted, line[end..] });
            try putStyled(writer, footer_row, styled);
        } else if (task_lines.motion) |motion| {
            try frame_renderer.putPanelLine(writer, view.a, footer_row, line, view.cols, motion);
        } else try putToneLine(writer, view.a, footer_row, line, view.cols, task_lines.tone);
        footer_row += 1;
    }
    if (footer.regions.todo_gap != 0) {
        try putLine(writer, view.a, footer_row, "", view.cols);
        footer_row += 1;
    }
    for (0..footer.regions.todo_rows) |index| {
        const line = try self.todo_panel.line(view.a, index);
        try putToneLine(writer, view.a, footer_row, line.text, view.cols, line.color);
        footer_row += 1;
    }
    // Otherwise keep Background and Todo adjacent to the latest calls.
    for (hold_above..viewport.activity_hold) |_| {
        try putStyled(writer, footer_row, "");
        footer_row += 1;
    }
    if (footer.activity_gap != 0 and (footer.hint_line.len == 0 or (!before_panels and footer.reasoning_line == null))) {
        try putLine(writer, view.a, footer_row, "", view.cols);
        footer_row += 1;
    }
    if (!footer.compact and !before_panels) {
        if (footer.reasoning_line != null or (footer.hint_line.len == 0 and footer.status_rows != 0)) {
            try paintStatus(self, view, writer, footer, footer_row, &next_change);
            footer_row += 1;
        }
        if (footer.response_gap) {
            try putLine(writer, view.a, footer_row, "", view.cols);
            footer_row += 1;
        }
    }
    if (!footer.compact and footer.hint_line.len != 0) {
        if (footer.generating and !footer.confirming_disconnect) {
            const now = if (self.connection.display.animations) self.clock_ms else 0;
            try frame_renderer.putRunningLine(writer, view.a, footer_row, footer.hint_line, view.cols, suggestion_label.len, footer.hint_tone, .{
                .glyph = activity.spinner(now),
                .tone = presentation.activeIndicatorColor(now),
            });
            if (self.connection.display.animations and view.cols > suggestion_label.len) {
                const wait = activity.spinnerWaitMs(now, activity.spinner_interval_ms);
                next_change = @min(next_change orelse wait, wait);
            }
        } else try putToneLine(writer, view.a, footer_row, footer.hint_line, view.cols, footer.hint_tone);
        if (footer.confirming_disconnect) self.disconnect.?.staged = footer.hint_line.len <= view.cols;
    }
    if (task_lines.next_change_ms != null and !self.connection.display.animations) return @min(next_change orelse 1000, 1000);
    if (task_lines.next_change_ms) |wait| return @min(next_change orelse wait, wait);
    return next_change;
}

const Tail = struct {
    bytes: []const u8,
    cursor: ComposerCursor,
    visible_from: usize,
    activity_wait_ms: ?u16,
    codex_generation: ?u64,
};

fn paintTail(self: *Ui, doc: *Transcript, layout: Layout, viewport: *const Viewport) !Tail {
    const view = layout.view;
    const stage = layout.stage;
    const footer = layout.footer;
    const popup = layout.popup;
    // Build the complete candidate tail before choosing full or sparse output.
    // Its bytes also provide recovery if resize interrupts a sparse frame.
    // Contract only the rows covered by this repaint, never reflowed history.
    const previous_rows = if (viewport.anchored) self.tail_height + viewport.borrow_count else self.resize_rows;
    const vacated = previous_rows -| viewport.height;
    var painted_codex_generation: ?u64 = null;
    var activity_wait_ms: ?u16 = null;
    var tail_out: Io.Writer.Allocating = .init(view.a);
    const writer = &tail_out.writer;
    var cursor_offset: usize = 0;
    var cursor_rows_up: usize = 0;
    var rendered_composer_rows: usize = 1;
    // First mutable-tail row index this frame really painted. Anything before
    // it was cropped (or replaced by a modal) and is never claimed visible.
    var visible_from: usize = std.math.maxInt(usize);
    // 终端太小时只显示提示，避免布局越界。
    // 审批选项之外至少留一行正文；尺寸不足不属于永久的 clipped 状态。
    const hides_approval_choice = if (self.permission != null) !approvalFits(self) else false;
    if (self.size.rows < 7 or view.cols < 8 or hides_approval_choice) {
        for (0..viewport.rows) |row| {
            const message: []const u8 = if (view.codex_return and row + 1 == viewport.rows) popup.codex_prompt else if (row == 0) "Resize terminal" else "";
            try putLine(writer, view.a, row + 1, message, view.cols);
            if (view.codex_return and row + 1 == viewport.rows and text.width(popup.codex_prompt) <= view.cols) self.frame_codex_return = true;
        }
        cursor_offset = tail_out.written().len;
        try writer.writeAll("\r");
        self.frame_permission = null;
    } else {
        const body_rows = viewport.rows - viewport.activity_hold - footer.regions.footer_rows;
        // Menu rows are pinned to the bottom of the body, directly above the
        // composer, so the transcript above keeps its own scroll window.
        const popup_span = @min(popup.count, body_rows);
        const content_body_rows = body_rows -| (popup_span + popup.gap);
        visible_from = try drawTailBody(self, writer, .{
            .a = view.a,
            .physical = &doc.physical,
            .active_marks = doc.active_marks.items,
            .transcript_rows = doc.transcript_rows,
            .body_rows = body_rows,
            .content_body_rows = content_body_rows,
            .secret_lines = footer.secret_lines,
            .show_thinking = viewport.show_thinking,
            .thinking_lines = stage.thinking_lines,
            .borrowed_count = viewport.tail_row_shift,
            .painted_suffix = doc.welcome_suffix.len,
            .lines = doc.lines.items,
        });

        activity_wait_ms = try paintFooter(self, doc, writer, layout, viewport, popup_span, content_body_rows);

        const cursor: ComposerCursor = if (view.codex_surface) blk: {
            try putToneLine(writer, view.a, viewport.rows, popup.codex_prompt, view.cols, theme.accent);
            const offset = tail_out.written().len;
            try writer.writeAll("\r");
            if (popup.link.rows != 0) painted_codex_generation = view.state.codex_login.generation;
            if (view.codex_return and text.width(popup.codex_prompt) <= view.cols) self.frame_codex_return = true;
            break :blk .{ .offset = offset, .rows_up = 0, .rows = 1 };
        } else blk: {
            var placeholder: []const u8 = "";
            if (footer.suggestion) |candidate| {
                if (candidate.status == .ready) {
                    const room = view.cols -| text.width(view.prepared.?.decoration.plain);
                    // The owner supplies validated one-line Text. Clip whole clusters
                    // without wrapping, or granting Tab for an ellipsis-only row.
                    const value = view.state.suggestion.text.slice();
                    const end = text.fitBytes(value, room);
                    if ((end == value.len or !menus_module.commandSuggestion(value)) and text.hasVisibleGlyph(value[0..end])) {
                        placeholder = try std.fmt.allocPrint(view.a, theme.muted ++ "{s}" ++ theme.reset, .{value[0..end]});
                        self.frame_suggestion = candidate;
                    }
                } else if (footer.generating) self.frame_suggestion = candidate;
            }
            break :blk try drawComposer(self, &tail_out, view.a, view.cols, viewport.rows, view.composer_rows, view.prepared, view.modal, placeholder);
        };
        cursor_offset = cursor.offset;
        cursor_rows_up = cursor.rows_up;
        rendered_composer_rows = cursor.rows;
        if (view.modal_fits and self.stop_open) self.frame_stop = self.stop_generation;
        if (view.modal_fits and !self.stop_open and self.permission != null and popup_span == popup.preview.len and (view.approval_lines.lines.len == 0 or popup.preview.len != 0)) {
            self.frame_permission = self.permission.?.id;
            self.frame_permission_choice = self.permission.?.choice;
            self.frame_delivery_shown = true;
        }
    }

    self.jobs_tool_visible = view.jobs_visible and stage.active_tool_line != null and stage.active_tool_line.? + viewport.tail_row_shift >= visible_from;
    // Seeing the replacement (even "Resize terminal") returns input to
    // its new owner; only frame_permission grants approval authority.
    self.frame_replaces_jobs = self.jobs_displaced and !view.jobs_visible;

    // Resolve the per-record delivery proof now that the real crop is known.
    // A record's mutable rows only count when the layout actually wrote all
    // of them; otherwise only its frozen prefix (native scrollback) is proof.
    if (stage.reasoning_frame) |index| {
        const entry = doc.frame_records.items[index];
        // Paging zeroes tail_rows when it cuts off the bottom; insertions
        // above the stage shift tail_line_start, just as for its tool rows.
        self.frame_delivery_reasoning = entry.tail_rows != 0 and entry.tail_line_start + viewport.tail_row_shift >= visible_from;
    }
    tui.resolveDeliveryCoverage(doc.frame_records.items, viewport.tail_row_shift, visible_from, self.frame_delivery_reasoning);

    // Contract from the LAST WRITTEN row BEFORE any cursor suffix. A
    // multiline composer suffix already moved the cursor up to its first
    // line; cleaning from there would erase the composer's own lower rows.
    // Save the suffix, truncate the rows, clean the owned vacated footprint,
    // then replay the cursor suffix (and keep it in Snapshot.cursor_suffix).
    if (vacated != 0) {
        const saved_suffix = try view.a.dupe(u8, tail_out.written()[cursor_offset..]);
        tail_out.shrinkRetainingCapacity(cursor_offset);
        try tail_frame.emitVacatedRows(&tail_out.writer, vacated);
        try tail_out.writer.writeAll(saved_suffix);
    }
    // Include release in the trusted cursor suffix so full/sparse/recovery
    // tails all close synchronization; cursor-show remains the final marker.
    try writer.writeAll(terminal_module.sync_end ++ "\x1b[?25h");
    return .{
        .bytes = tail_out.written(),
        .cursor = .{ .offset = cursor_offset, .rows_up = cursor_rows_up, .rows = rendered_composer_rows },
        .visible_from = visible_from,
        .activity_wait_ms = activity_wait_ms,
        .codex_generation = painted_codex_generation,
    };
}

fn encodeFrame(self: *Ui, doc: *Transcript, layout: Layout, viewport: *const Viewport, tail: Tail, committed_len: usize) !void {
    const view = layout.view;
    const footer = layout.footer;
    // A CRLF-indexed sparse snapshot cannot represent a native-wrapped URL.
    const snapshot_allowed = !view.jobs_visible and !view.codex_surface and self.permission == null and self.resume_picker == null and self.model_picker == null and !self.provider_open and !self.settings_open and !footer.menu_visible and !self.secret_mode and !self.secret_quarantine;
    var candidate = if (snapshot_allowed) try tail_frame.Snapshot.capture(self.allocator, tail.bytes, viewport.rows, tail.cursor.offset) else null;
    errdefer if (candidate) |*snapshot| snapshot.deinit();
    const can_diff = viewport.anchored and viewport.borrow_count == 0 and snapshot_allowed and doc.physical.items.len == 0 and !self.tail_native and
        self.tail_size.columns == self.size.columns and self.tail_size.rows == self.size.rows and
        self.tail_snapshot != null and candidate != null;
    const growing = can_diff and !doc.canonical_output and doc.transcript_rows + viewport.rows >= self.tail_height and
        (doc.transcript_rows != 0 or (self.busy and viewport.rows > self.tail_height and !footer.modal_overlay));
    const sparse = can_diff and doc.transcript_rows == 0 and self.tail_height == viewport.rows;
    var growth_out: std.Io.Writer.Allocating = .init(view.a);
    const writer = &doc.out.writer;
    if (growing) {
        // Compare at unchanged document indices from the ACKed tail origin.
        // CRLF past the old bottom appends natively (scrolling only once the
        // physical bottom is actually reached). No sliding-window DL.
        const released = try view.a.alloc([]const u8, doc.transcript_rows);
        var split: tail_frame.Rows = .{ .rest = doc.out.written()[self.frame_clear_end..] };
        for (released) |*line| line.* = split.next() orelse return error.InvalidTailFrame;
        try growth_out.writer.writeAll(doc.out.written()[0..self.frame_clear_end]);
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
        const tail_begin = doc.out.written().len;
        // A new switch receipt stays in the transcript, not an editor loan.
        // Anchor and loan restoration prepend to the unchanged batch; native
        // row compaction, if any, begins strictly after the captured cut.
        if (doc.divider) |*cut| cut.end += tail_begin - committed_len;
        try writer.writeAll(tail.bytes);
        if (doc.physical.items.len != 0) try nativeWire(&doc.out, self.frame_clear_end, tail_begin + tail.cursor.offset, doc.physical.items);
    }

    const rendered = if (growing) growth_out.written() else doc.out.written();
    if (self.connection.color_mode == .light) theme.applyLight(rendered);
    self.frame = rendered;
    self.frame_tail_snapshot = candidate;
    self.frame_sparse = sparse or growing;
}

fn stageFrame(self: *Ui, doc: *const Transcript, history: *const History, layout: Layout, viewport: *const Viewport, tail: Tail) void {
    const view = layout.view;
    const stage = layout.stage;
    const footer = layout.footer;
    self.frame_native_tail = doc.physical.items.len != 0 and doc.physical.getLast().index >= doc.transcript_rows;
    // frame 指向 arena 内存，arena 所有权交给 frame_arena，直到这帧写完。
    self.frame_idle_breaks = history.break_count;
    self.frame_idle_prefix_end = if (history.release_idle) self.frame_clear_end else 0;
    self.frame_hint_hash = footer.hint_hash;
    self.frame_effort_hint = footer.effort_hint and !footer.compact;
    self.frame_divider = doc.divider;
    self.frame_has_title = view.window_title != null;
    if (view.window_title) |title| self.title = title;
    self.frame_offset = 0;
    self.frame_records = doc.frame_records.items;
    self.frame_delivery_epoch = self.delivery_epoch;
    self.frame_delivery_sequence = self.delivery_admitted;
    self.frame_cacheable = !self.secret_mode and !self.secret_quarantine and !self.codex_open and
        !self.codex_quarantine and !self.proxy_address_open;
    self.frame_height = viewport.rows;
    if (self.startup) |*line| line.frame_leaves_line = history.release_idle or doc.transcript_rows != 0 or viewport.rows >= self.size.rows;
    self.frame_cursor_rows_up = tail.cursor.rows_up;
    self.frame_composer_rows = tail.cursor.rows;
    self.frame_task_rows = footer.regions.task_rows;
    // With no transcript, both the gap and the otherwise absent status
    // slot belong to the live lists. Return both when the lists close.
    const queue_rows = if (layout.popup.queue.len != 0) layout.popup.queue.len + layout.popup.gap else 0;
    self.frame_activity_extra = viewport.activity_hold + queue_rows + footer.regions.bg_rows + footer.regions.todo_rows + footer.regions.region_gaps +
        @intFromBool(footer.activity_gap != 0 and !footer.ordinary_gap) +
        @intFromBool(view.activity_regions != 0 and self.records.items.len == 0 and footer.hint_line.len == 0 and !self.busy and self.quick == null);
    self.observed_tasks.release(self.allocator);
    self.observed_tasks = view.task_window;
    self.activity_wait_ms = tail.activity_wait_ms;
    self.staged_band = footer.regions.band;
    self.staged_editor_revision = self.editor_revision;
    self.task_page_acked = false;
    self.resized_task_hash = null;
    self.task_reserved = footer.regions.task_reserved;
    if (footer.regions.band.shown != 0 or view.task_window.total == 0) self.task_top = footer.regions.band.top;
    self.frame_size = self.size;
    if (self.natural_flow) {
        const last_row = self.size.rows -| 1;
        const floor = if (self.resize_rows != 0)
            @min(last_row, viewport.height -| 1)
        else if (viewport.needs_anchor)
            @min(last_row, (if (viewport.origin) |value| @as(usize, value.row) else 0) +| viewport.height)
        else if (history.release_idle)
            @min(last_row, self.tail_end_floor +| @as(usize, history.break_count) +| (viewport.rows -| 1))
        else blk: {
            const old_extent = self.tail_height +| viewport.borrow_count;
            const endpoint = if (viewport.height >= old_extent)
                self.tail_end_floor +| (viewport.height - old_extent)
            else
                self.tail_end_floor -| (old_extent - viewport.height);
            break :blk @min(last_row, endpoint);
        };
        self.frame_end_floor = floor;
        self.frame_relative = true;
        self.frame_bottom = floor == last_row and self.terminal.exactPhysicalRows(self.size.rows);
        self.frame_menu_history.?.end_known = viewport.origin != null or (history.valid and self.menu_history.?.end_known) or self.frame_bottom;
    } else {
        self.frame_end_floor = 0;
        self.frame_relative = false;
        self.frame_bottom = true;
    }
    // Failures precede these calls; borrowed rows shift the final crop.
    for (0..stage.waiting_rows.len) |i| {
        const call = stage.waiting_rows[stage.waiting_rows.len - 1 - i] orelse continue;
        const end = @min(call.end, viewport.active_count);
        if (call.first >= end or end + viewport.tail_row_shift <= tail.visible_from) continue;
        self.tool_views.stagePainted(self.allocator, call.entry);
        break;
    }
    self.pending_codex_generation = tail.codex_generation;
    // Input can change the suggestion after the advisory poll. Record
    // what this draw observed so the next poll won't redraw the same
    // placeholder and clear its delivery proof before Tab is handled.
    // Only finishFrame can grant acceptance of the displayed suggestion.
    self.observed_suggestion = footer.suggestion;
    self.frame_fresh = true;
    self.frame_changed = self.display_changed;
    self.display_changed = false;
    self.body_updates = 0;
    self.resize_waiting = false;
    self.abandon_tail = false;
}
