//! History persistence, completion notices and owner advisories.
const tui = @import("../tui.zig");
const Ui = tui.Ui;
const ProjectRoot = @import("../../platform/filesystem.zig").Root;
const background_status = @import("../../core/background_status.zig");
const notices = @import("../notice.zig");
const presentation = @import("../presentation.zig");
const r = @import("../../core/runtime.zig");
const shared = @import("../../presentation.zig");
const slash_history = @import("../../app/slash_history.zig");
const std = @import("std");
const subagent_status = @import("../../core/subagent_status.zig");
const task_panel = @import("../task_panel.zig");
const Connection = tui.Connection;
const Io = std.Io;
const NoticeKind = notices.NoticeKind;
const NoticeLevel = notices.NoticeLevel;
const TaskWindow = task_panel.TaskWindow;
const TerminalNotice = tui.TerminalNotice;

pub fn observeRefresh(self: *Ui, refresh: @import("../../core/metadata_refresh.zig").Event) void {
    if (!refresh.newer(self.observed_refresh)) return;
    // Admission supersedes prior command usage, not a newer approval or
    // private-input owner. A failed refresh RPC has no such generation.
    if (refresh.origin == .manual and refresh.generation != self.observed_refresh.generation and self.notice.kind == .login_usage)
        self.setNotice(.quiet, "Ready");
    if (refresh.phase == .finished and refresh.origin != .automatic) {
        // Advance only after the owned record exists. A subsequent local UI
        // tick can retry an allocation failure without requesting a new event.
        appendNotice(self, if (refresh.result.success()) .plain else .warning, refresh.message()) catch return;
    }
    const visible = refresh.origin != .automatic or self.observed_refresh.origin == .manual;
    self.observed_refresh = refresh;
    if (visible) self.requestDraw();
}

pub fn pollMetadata(self: *Ui) void {
    const pending_default = self.connection.current().pending_default_effort;
    const poll = self.connection.poll_models_fn orelse return;
    const changed = poll(self.connection.context, self.settingsIdle());
    const state = self.connection.current();
    observeRefresh(self, state.metadata_refresh);
    if (!changed) return;
    if (pending_default != null and state.pending_default_effort == null and
        state.effort_levels.contains(state.reasoning_effort))
        self.effort_flash = .{ .level = state.reasoning_effort, .until_ms = self.clock_ms +| 5000 };
    if (self.model_picker) |*picker| picker.changed();
    self.displayed_menu.model_generation = null;
    self.requestDraw();
}

/// The only displayed wording for a delivered terminal result. Shared so a
/// late cancel receipt or an ordered idle release can restore it verbatim.
pub fn terminalNotice(result: r.Terminal) []const u8 {
    return switch (result.status) {
        .success => "Ready",
        .canceled => tui.canceled_notice,
        .paused => if (result.model_failure == .output_limit or r.compactionPause(result.detail)) "Paused" else "Paused at round limit; send a message to continue",
        .failed => "Failed",
    };
}

pub const continue_hint = "\n  Progress saved. Use /retry to continue.";
pub const lost_connection = "✗ Connection lost.";

pub fn recordSlash(self: *Ui, command: slash_history.Command) void {
    _ = self.addRecord(.command_input, command.label()) catch self.setNotice(.warning, "Command display unavailable");
    persistSlash(self, command);
    self.requestDraw();
}

pub fn persistSlash(self: *Ui, command: slash_history.Command) void {
    writeCommandHistory(self, command) catch {
        appendNotice(self, .warning, "Command history could not be saved") catch {};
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

pub fn showSavedCommands(self: *Ui) void {
    loadCommandHistory(self) catch {
        appendNotice(self, .warning, "Saved command history unavailable") catch {};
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
    try appendSavedCommands(self, commands);
}

pub fn appendSavedCommands(self: *Ui, commands: []const slash_history.Command) !void {
    if (commands.len == 0) return;
    var list: Io.Writer.Allocating = .init(self.allocator);
    defer list.deinit();
    for (commands, 0..) |command, i| {
        if (i != 0) try list.writer.writeByte('\n');
        try list.writer.writeAll(command.label());
    }
    try appendNotice(self, .plain, "Saved commands:");
    errdefer self.removeRecord(self.records.items.len - 1);
    _ = try self.addRecord(.command_input, list.written());
}

/// Append a severity-typed conversation notice without touching the
/// foreground `notice` field. Publication failure inserts no record and
/// leaves every caller-owned receipt unchanged.
pub fn appendNotice(self: *Ui, level: NoticeLevel, message: []const u8) !void {
    return appendNoticeLayout(self, level, message, false);
}

fn appendNoticeLayout(self: *Ui, level: NoticeLevel, message: []const u8, refusal: bool) !void {
    const index = try self.addRecord(.notice, message);
    self.records.items[index].notice_level = level;
    // The following record or composer supplies the one normal separator.
    if (refusal) self.records.items[index].preview = .resume_blocked;
}

/// A terminal notice is a separate record, even mid-response. Never close
/// the live draft or change the foreground task's notice or ownership.
pub fn appendBackgroundCompletion(self: *Ui, terminal: background_status.Terminal) !void {
    var buffer: [768]u8 = undefined;
    var detail_buffer: [96]u8 = undefined;
    var signal_buf: [40]u8 = undefined;
    const canceled = terminal.result == .canceled and terminal.failure != .cleanup;
    const status = presentation.statusGlyph(if (canceled) .canceled else .failed);
    const detail = if (terminal.result == .success)
        "✓ done"
    else if (terminal.exit_code) |code|
        if (terminal.failure != null and terminal.failure != .exit)
            try std.fmt.bufPrint(&detail_buffer, "{s} ({s}, exit {d})", .{ status, @tagName(terminal.failure.?), code })
        else
            try std.fmt.bufPrint(&detail_buffer, "{s} (exit {d})", .{ status, code })
    else if (terminal.signal) |signal|
        if (terminal.failure != null and terminal.failure != .signal)
            try std.fmt.bufPrint(&detail_buffer, "{s} ({s}) · {s}", .{ status, @tagName(terminal.failure.?), shared.tools.signalText(&signal_buf, signal) })
        else
            try std.fmt.bufPrint(&detail_buffer, "{s} {s}", .{ status, shared.tools.signalText(&signal_buf, signal) })
    else if (terminal.failure) |failure|
        try std.fmt.bufPrint(&detail_buffer, "{s} ({s})", .{ status, @tagName(failure) })
    else
        status;
    const name = background_status.displayName(&terminal.id, &terminal.command);
    var timer_buf: [32]u8 = undefined;
    var timer = std.Io.Writer.fixed(&timer_buf);
    try shared.activity.formatDuration(&timer, terminal.duration_ms);
    const message = try std.fmt.bufPrint(&buffer, "  {s} {s} · {s}", .{ detail, name.slice(), timer.buffered() });
    const index = try self.addRecord(.notice, message);
    self.records.items[index].preview = .background_completion;
    self.records.items[index].notice_level = if (terminal.result == .success) .success else if (canceled) .plain else .failure;
    self.records.items[index].single_row = true;
}

/// Peek is non-consuming: admission must succeed before the exact source
/// id is retired. Remote completions arrive only through the live stream.
pub fn pollBackgroundCompletion(self: *Ui) void {
    if (self.remote() != null or self.connection.take_background_fn == null) return;
    var batch: usize = 0;
    while (batch < 8) : (batch += 1) {
        const terminal = self.connection.peekBackground() orelse return;
        appendBackgroundCompletion(self, terminal) catch return;
        self.connection.takeBackground(terminal.id);
        self.requestDraw();
    }
}

/// Local foreground ownership handoff, strictly paired. A remote backend
/// already owns its task, so this view never announces a second one.
pub fn beginTaskOwnership(self: *Ui) !void {
    if (self.task_owned or self.remote() != null) return;
    const begin = self.connection.task_begin_fn orelse return;
    try begin(self.connection.context);
    self.task_owned = true;
}

/// Release exactly the ownership a successful begin established. A failed
/// begin leaves no release to send, and the caller's input stays untouched.
pub fn endTaskOwnership(self: *Ui) void {
    if (!self.task_owned) return;
    self.task_owned = false;
    const joined = self.connection.task_joined_fn orelse return;
    joined(self.connection.context);
}

/// Owner-published notices are appended only at the host-proxy idle point
/// (after a task was reaped, before the next dispatch). The body stream and
/// its delivery order are never interrupted.
pub fn appendSafePoint(self: *const Ui) bool {
    return !self.busy and self.future == null and self.draft == null and self.reasoning == null;
}

/// Publish foreground terminal details once for this delivered terminal.
/// A failed task or an error pause stops the current main task, so it is
/// red; an explicit user cancellation is a warning.
fn publishTerminalNotice(self: *Ui, notice: *const TerminalNotice) bool {
    const result = notice.result;
    // An interrupted preview belongs above the cancellation notice. Its
    // control receipt can arrive after the terminal and may still reject it.
    if (result.status == .canceled and self.tool_views.cancel_ticket != null) return false;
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
        return appendTerminalNotice(self, .failure, concise.written(), notice);
    }
    var formatted: std.Io.Writer.Allocating = .init(self.allocator);
    defer formatted.deinit();
    const writer = &formatted.writer;
    var level: NoticeLevel = .plain;
    if (result.status != .success) {
        const label = switch (result.status) {
            .paused => "Paused",
            .failed => "\u{2717}",
            .canceled => tui.canceled_notice,
            .success => unreachable,
        };
        if (result.status == .failed and result.connection_lost)
            writer.writeAll(lost_connection) catch return false
        else if (result.status == .canceled and result.detail != null and result.detail.? == error.Canceled)
            writer.writeAll(label) catch return false
        else
            shared.failure.write(writer, label, result.detail, result.http_status, result.failureText()) catch return false;
        if (result.status == .failed and result.retry_available) {
            const hint = if (!result.connection_lost)
                "\nRequest was not sent. Use /retry to try again."
            else if (self.connection.current().checkpoint_error != null)
                "\n  Use /retry to continue in this session."
            else
                continue_hint;
            writer.writeAll(hint) catch return false;
        }
        level = if (result.status == .canceled) .warning else .failure;
    }
    return appendTerminalNotice(self, level, formatted.written(), notice);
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
    self.records.items[index].notice_blank_around = result.status == .canceled;
    self.records.items[index].notice_duration_ms = result.duration_ms;
    self.records.items[index].notice_tool_calls = result.tool_calls;
    self.records.items[index].notice_files_edited = result.files_edited;
    self.records.items[index].notice_metrics = result.metrics;
    self.records.items[index].notice_chinese = self.connection.display.chinese;
    return true;
}

pub fn queueTerminalNotice(self: *Ui, result: r.Terminal) void {
    if (self.terminal_notice_pending) |pending| {
        if (!publishTerminalNotice(self, &pending)) return;
        self.terminal_notice_pending = null;
    }
    var notice: TerminalNotice = .{ .result = result };
    if (!self.replayed_terminal and result.duration_ms != null) {
        // Freeze exactly once before any fallible publication. History has no quota sample.
        if (@import("../usage.zig").completionBadge(&notice.quota, self.connection.current().quota, self.wallSeconds())) |value|
            notice.quota_len = value.len;
    }
    if (!publishTerminalNotice(self, &notice)) self.terminal_notice_pending = notice;
}

pub fn retryTerminalNotice(self: *Ui) void {
    const pending = self.terminal_notice_pending orelse return;
    // A pending notice blocks the next remote event, including the idle
    // update. The previous task has already settled in remote_terminal_wait.
    if (!self.remote_terminal_wait and !appendSafePoint(self)) return;
    if (!publishTerminalNotice(self, &pending)) return;
    self.terminal_notice_pending = null;
}

fn publishOccurrence(self: *Ui, kind: NoticeKind, caption: []const u8) bool {
    if (kind == .restored and self.history_notice_shown) return true;
    appendNoticeLayout(self, kind.level(), caption, kind == .resume_blocked) catch return false;
    if (kind == .restored) self.history_notice_shown = true;
    return true;
}

pub fn publishCurrentNotice(self: *Ui) void {
    if (self.deferred_notices.queue.items.len != 0 or self.deferred_notices.gap) {
        if (!appendSafePoint(self)) return;
        var published: usize = 0;
        for (self.deferred_notices.queue.items) |item| {
            if (!publishOccurrence(self, item.kind, item.text)) break;
            published += 1;
        }
        // Remove only successfully published entries; retry the first failed
        // one before the foreground occurrence on a subsequent idle tick.
        self.deferred_notices.retire(self.allocator, published);
        if (self.deferred_notices.queue.items.len != 0) return;
        if (self.deferred_notices.gap) {
            if (!tryAppendNotice(self, .warning, "Out of memory; some display notices could not be retained")) return;
            self.deferred_notices.gap = false;
        }
    }
    if (self.notice.kind.surface() != .transcript or self.notice.delivery == .published) return;
    self.notice.delivery = if (publishOccurrence(self, self.notice.kind, self.notice.text)) .published else .retry;
}

fn tryAppendNotice(self: *Ui, level: NoticeLevel, message: []const u8) bool {
    appendNotice(self, level, message) catch return false;
    return true;
}

pub fn taskAreaMounted(self: *const Ui) bool {
    return self.composerMounted() and !self.codex_open and !self.codex_opening and !self.codex_quarantine and
        self.resume_picker == null and !self.commandMenuVisible() and self.idle_breaks == 0 and self.size.rows >= 7 and self.size.columns >= 9;
}

pub fn pageTasks(self: *Ui, down: bool) void {
    const band = self.staged_band;
    if (self.batch_page) |page| {
        if (self.frame.len != 0 or self.parser.pasted or self.parser.batch_paste or !taskAreaMounted(self) or
            self.staged_editor_revision != self.editor_revision) return;
        // A task appeared or grew between the ACK and this key. Do not
        // scroll either region based on a layout the user hasn't seen.
        const tasks = TaskWindow.borrow(tui.taskView(self.connection.current()));
        const current = tasks.fit(self.size.rows -| self.task_reserved, self.task_top);
        if (tasks.total != band.total or current.top != 0 or current.shown != tasks.total) return;
        self.batch_offset = if (down) self.batch_offset -| page.step else @min(page.max, self.batch_offset +| page.step);
        self.batch_page = null;
        return;
    }
    // Modal/command/editor navigation gets first refusal. Only a complete
    // frame at current geometry proves a scrollable task page exists.
    if (!self.task_page_acked or self.frame.len != 0 or self.tail_task_rows == 0 or
        self.parser.pasted or self.parser.batch_paste or !taskAreaMounted(self) or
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
            const height = task_panel.taskHeight(&rows[self.task_top - 1]);
            if (height > left and self.task_top != band.top) break;
            self.task_top -= 1;
            left -|= height;
        }
    }
}

/// A replacement view is a baseline, not a new failure occurrence.
pub fn baselineSuggestionNotice(self: *Ui) void {
    self.recall_generation = self.connection.current().recall.generation;
    const view = self.connection.current().suggestion;
    self.suggestion_notice_floor = if (view.generation == 0 and self.remote() != null) null else suggestionBaselineFloor(view);
}

fn suggestionBaselineFloor(view: @import("../../core/suggestion.zig").View) u64 {
    return switch (view.status) {
        .idle, .generating => if (view.diagnostic != null) view.generation else view.generation -| 1,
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
    const message: []const u8 = switch (view.status) {
        .channel_unavailable => "Suggestion skipped: selected channel credentials changed, are unavailable, or access was denied.",
        .model_unavailable => "Suggestion skipped: selected model is unavailable.",
        .ready => {
            self.suggestion_notice_floor = view.generation;
            return;
        },
        .generating => return,
        .idle => if (self.connection.suggestion_debug) switch (view.diagnostic orelse return) {
            .no_follow_up => "Suggestion skipped: no clear follow-up.",
            .empty_response => "Suggestion skipped: empty response.",
            .invalid_format => "Suggestion skipped: invalid or incomplete response.",
            .timeout => "Suggestion skipped: request timed out.",
            .request_failed => "Suggestion skipped: request failed.",
            .filtered => "Suggestion skipped: content filtered.",
        } else return,
    };
    if (state.busy or !appendSafePoint(self) or self.terminal_notice_pending != null or self.hasAsync(.submit)) return;
    if (self.remote()) |client| if (client.buffered()) return;
    // Only the typed status selects a local caption. Never copy response or credential bytes.
    const level: NoticeLevel = if (view.diagnostic != null) .plain else .warning;
    if (tryAppendNotice(self, level, message)) self.suggestion_notice_floor = view.generation;
}

/// Collected reports remain available in /agents. Preserve automatic
/// summaries once at a transcript boundary outside an open Markdown body.
pub fn observeReports(self: *Ui, tasks: subagent_status.View) void {
    if (self.draft != null or self.reasoning != null or self.stageCount() != 0 or self.toolsPending()) return;
    for (tasks.archive) |*row| {
        if (!row.activity.automatic or std.mem.findScalar(u64, &self.shown_reports, row.id) != null) continue;
        const summary = if (row.activity.live.len != 0) row.activity.live.slice() else row.detail.slice();
        var buf: [1200]u8 = undefined;
        const message = std.fmt.bufPrint(&buf, "Subagent #{d} {s} · {s}\n  ↳ {s}", .{ row.id, row.name.slice(), @tagName(row.phase), summary }) catch continue;
        const level: NoticeLevel = switch (row.phase) {
            .completed => .success,
            .failed => .failure,
            else => .warning,
        };
        if (!tryAppendNotice(self, level, message)) return;
        self.shown_reports[self.shown_report_next] = row.id;
        self.shown_report_next = (self.shown_report_next + 1) % self.shown_reports.len;
    }
}

/// Actual-state advisory migrations, independent of draw/poll repetition.
/// A fault is reported once per real state value; clearing it (including a
/// session switch) makes a later recurrence report again.
pub fn observeAdvisories(self: *Ui) void {
    const mounted = taskAreaMounted(self);
    const state = self.connection.current();
    if (self.todo_panel.observe(&state.todos, self.clock_ms, self.busy or state.busy)) {
        if (self.jobs) |*panel| if (panel.kind == .todo) {
            panel.loadTodos(self.allocator, &state.todos) catch |err| return @import("navigation.zig").jobsFailed(self, err);
        };
        self.requestDraw();
    }
    if (mounted) {
        const budget = self.size.rows -| self.task_reserved;
        const cols = self.size.columns -| 1;
        const current = TaskWindow.borrow(tui.taskView(state));
        const unchanged = if (self.resized_task_hash) |hash|
            hash == current.visibleHash(current.fit(budget, self.task_top), cols, self.last_draw_ms, self.show_reasoning)
        else
            self.observed_tasks.unchanged(current, self.task_top, if (self.observed_tasks.total == 0) budget else @min(budget, self.observed_tasks.height), cols, self.last_draw_ms, self.show_reasoning);
        if (!unchanged) self.requestDraw();
    }
    observeReports(self, state.tasks);
    if (self.connection.memory_debug and !state.busy and state.recall.generation > self.recall_generation and appendSafePoint(self) and self.terminal_notice_pending == null) {
        const recall = state.recall;
        var buf: [100]u8 = undefined;
        const summary = if (recall.unavailable) "Memory unavailable" else std.fmt.bufPrint(&buf, "Memory  {d} recalled · ~{d} tokens · {d} ms", .{ recall.count, recall.tokens, recall.elapsed_ms }) catch unreachable;
        if (tryAppendNotice(self, .plain, summary)) self.recall_generation = recall.generation;
    }
    observeSuggestionNotice(self, state);
    const suggestion = self.suggestionFrame(state);
    if (!std.meta.eql(self.observed_suggestion, suggestion)) {
        self.observed_suggestion = suggestion;
        self.displayed_suggestion = null;
        self.requestDraw();
    }
    observeStorageError(self, state.settings_error, &self.settings_error_seen, "Save settings (~/.thin/config.json)");
    observeStorageError(self, state.log_error, &self.log_error_seen, "Record session journal (.thin/sessions)");
    observeStorageError(self, state.checkpoint_error, &self.checkpoint_error_seen, "Save session checkpoint (.thin/sessions)");
    observeStorageError(self, state.title_error, &self.title_error_seen, "Save session title (.thin/sessions)");
    if (appendSafePoint(self)) publishCurrentNotice(self);
    if (state.settings_notice) |n| {
        const receipt = &self.settings_notice_seen[@backingInt(n.event.source)];
        if (receipt.*) |id| if (n.event.id <= id) return;
        switch (n.kind) {
            .capability_pending => return,
            .login_required, .model_unavailable => if (!tui.configured(state)) return,
            .restored => if (self.history_notice_shown) return,
            else => {},
        }
        const level: NoticeLevel = if (n.kind == .plain or n.kind == .restored) .plain else .warning;
        if (tryAppendNotice(self, level, n.text)) {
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
        if (!tryAppendNotice(self, .warning, message)) return;
    }
    seen.* = failure;
}
