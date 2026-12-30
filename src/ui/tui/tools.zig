//! Tool captions, bounded stages, command output and completion.
const tui = @import("../tui.zig");
const Ui = tui.Ui;
const local_command_output = @import("../local_command_output.zig");
const p = @import("../../core/protocol.zig");
const presentation = @import("../presentation.zig");
const r = @import("../../core/runtime.zig");
const records_module = @import("../record.zig");
const shared = @import("../../presentation.zig");
const std = @import("std");
const tool_views_module = @import("../tool_views.zig");
const stage = @import("../tool_stage.zig");
const Record = records_module.Record;
const tool_window = tui.tool_window;

pub fn clearActiveTool(self: *Ui) void {
    if (self.active_tool) |active| active.caption.deinit(self.allocator);
    self.active_tool = null;
}

pub fn clearToolCaptions(self: *Ui) void {
    self.tool_calls.clear(self.allocator);
}

pub fn captureToolCaptions(self: *Ui, blocks: []const p.Block) !void {
    try self.tool_calls.capture(self.allocator, blocks);
}

/// Consume the canonical FIFO even when a pre-Bridge typed ready summary
/// supplies the caption. A provisional row never supplies execution text.
pub fn executionCaption(self: *Ui, name: []const u8, identity: ?p.ToolDisplayKey) !presentation.Caption {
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
    var caption = try presentation.fromCall(self.allocator, call);
    caption.retry_key = call.retry_key;
    return caption;
}

/// File rows use the strict file diagnostic; automatic bash rows never
/// use the verbose failure formatter (which can include stderr/stdout).
fn stageFailureReason(a: std.mem.Allocator, caption: presentation.Caption, result: r.Execution) !?[]const u8 {
    if (result.cleanup_failed) return try a.dupe(u8, "cleanup failed");
    if (result.canceled or std.mem.trim(u8, result.text, " \t\r\n").len == 0) return null;
    const kind = caption.kind;
    const reason = switch (kind) {
        .read, .image, .edit, .write => return shared.tools.fileReason(a, result.text),
        .memory => return shared.tools.memoryReason(a, result.text),
        .bash => blk: {
            if (try shared.tools.bashHostReason(a, result.text)) |host| return host;
            if (try shared.tools.BashStatus.parse(a, result.text)) |status| {
                if (status.timed_out) return try a.dupe(u8, "timed out");
                if (status.signal) |signal| return try shared.tools.signalReason(a, signal);
                if (status.exit_code) |code| if (code != 0) return try std.fmt.allocPrint(a, "exit {d}", .{code});
            }
            break :blk try shared.tools.managementFailure(a, .startup, result);
        },
        .background => try shared.tools.managementFailure(a, .background, result),
        .other => if (shared.tools.isAgent(caption.name orelse "")) try shared.tools.managementFailure(a, .subtask, result) else null,
    };
    if (reason) |label| return try a.dupe(u8, label);
    const Facts = struct { @"error": ?[]const u8 = null };
    const facts = std.json.parseFromSlice(Facts, a, result.text, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    defer if (facts) |value| value.deinit();
    const name = if (facts) |parsed| parsed.value.@"error" orelse "" else result.text;
    for ([_][]const u8{ "AccessDenied", "FileNotFound", "PermissionDenied", "IsDir", "NotDir", "InvalidUtf8", "OutsideRoot", "ProtectedSessionFile", "AmbiguousMatch", "NoMatch", "Timeout" }) |known| {
        if (std.mem.eql(u8, name, known)) return try a.dupe(u8, known);
    }
    return try a.dupe(u8, if (kind == .bash) "command failed" else "tool failed");
}

/// Automatic calls belong only to the editable tail. Removing their actual
/// records also transfers outstanding delivery obligations to a fresh frame.
pub fn clearToolStage(self: *Ui) void {
    discardStageExcept(self, null);
}

fn discardStageExcept(self: *Ui, keep: ?u64) void {
    self.stage_reports.clear(self.allocator);
    removeCalls(self, keep);
}

/// A new prose segment retires the call window, but reports and retry
/// outcomes still belong to the entire turn.
pub fn nextPhase(self: *Ui) void {
    if (self.stage_len == 0 or self.toolsPending()) return;
    removeCalls(self, null);
    self.tool_views.phase_base = self.tool_views.last_number;
}

fn removeCalls(self: *Ui, keep: ?u64) void {
    self.stage_highlight = null;
    while (self.stage_len != 0) {
        self.stage_len -= 1;
        const id = self.stage_ids[self.stage_len];
        if (id != keep) self.removeRecord(self.record_index.get(id).?);
    }
}

pub fn stageCount(self: *const Ui) usize {
    return self.stage_len;
}

pub fn isStageRow(self: *const Ui, id: u64) bool {
    return std.mem.indexOfScalar(u64, self.stage_ids[0..self.stage_len], id) != null;
}

fn trackStageResult(self: *Ui, id: u64, success: bool, key: ?u64, detail: ?stage.Highlight) void {
    if (self.stage_len == tool_window) {
        const displaced = self.stage_ids[0];
        const replacement = &self.records.items[self.record_index.get(id).?];
        for (self.delivery_fences.items) |*fence| {
            if (fence.proven or fence.enqueued or fence.record_id != displaced) continue;
            fence.record_id = id;
            fence.generation = replacement.stream_generation;
        }
        self.removeRecord(self.record_index.get(displaced).?);
        if (self.stage_highlight) |highlight| {
            if (highlight.id == displaced) self.stage_highlight = null;
        }
        self.stage_ids[0 .. tool_window - 1].* = self.stage_ids[1..].*;
        self.stage_len -= 1;
    }
    self.stage_ids[self.stage_len] = id;
    self.stage_reports.observeResult(self.allocator, key, success);
    if (!success) self.stage_highlight = null;
    if (detail) |value| self.stage_highlight = .{ .id = id, .detail = value };
    self.stage_len += 1;
}

pub fn finishToolRows(self: *Ui, status: r.Status) void {
    @import("events.zig").resolveAnswer(self, if (status == .success) .final else .keep_tools);
    settleStage(self, status);
    settleActiveTool(self, status);
}

pub fn settleStage(self: *Ui, status: r.Status) void {
    if (status == .success) return clearToolStage(self);
    // Later calls may succeed or never start. Prefer the latest failure
    // or uncertain result, falling back to the latest interruption.
    var fallback: ?u64 = null;
    var i = self.stage_len;
    while (i != 0) {
        i -= 1;
        const id = self.stage_ids[i];
        const record = &self.records.items[self.record_index.get(id).?];
        const outcome = record.command_spans.items[0].outcome;
        if (outcome.needsAttention()) return discardStageExcept(self, id);
        if (fallback == null and outcome != .success) fallback = id;
    }
    discardStageExcept(self, fallback);
}

fn settleActiveTool(self: *Ui, status: r.Status) void {
    // Decoration is best effort. The authoritative terminal, interrupted
    // draft, permission release and stage cleanup must always settle.
    var waiting_ticket: ?u64 = null;
    if (status == .canceled) {
        if (self.active_tool) |active| {
            interruptedToolRow(self, active.tool_number, active.caption, .running) catch {};
        } else if (self.tool_views.interrupted) |entry| {
            if (self.tool_views.cancel_ticket) |ticket| {
                for (self.async_pending.items()) |*pending| {
                    if (pending.ticket != ticket) continue;
                    pending.canceled_preview = entry;
                    self.tool_views.interrupted = null;
                    waiting_ticket = ticket;
                    break;
                }
            } else interruptedPendingRow(self, entry);
        }
    }
    clearActiveTool(self);
    self.tool_views.clear(self.allocator);
    self.tool_views.cancel_ticket = waiting_ticket;
}

pub fn interruptedPendingRow(self: *Ui, entry: tool_views_module.Entry) void {
    interruptedToolRow(self, entry.tool_number, entry.caption, if (entry.ready) .ready else .preview) catch {};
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

/// Successful launches and collections live in the task panel and /agents.
/// Surface failures even when no child was admitted or its row was collected.
pub fn childOutcome(self: *Ui, panel: r.PanelTool, result: r.Execution) !void {
    const outcome = shared.tools.Completion.fromExecution(result).outcome;
    if (outcome == .success) return;
    const action = if (panel == .launch) "Subtask launch" else "Subtask collection";
    const reason = outcome.interruptionLabel() orelse switch (outcome) {
        .denied => "denied",
        .canceled => "canceled",
        else => if (result.cleanup_failed) "cleanup failed" else "failed",
    };
    const cause = if (outcome == .failed and !result.cleanup_failed and result.agent == null)
        try shared.tools.managementFailure(self.allocator, .subtask, result)
    else
        null;
    var buffer: [1200]u8 = undefined;
    const message = if (result.agent) |info|
        try std.fmt.bufPrint(&buffer, "{s}{s}{s}", .{ info.title.slice(), if (info.detail.len != 0) "\n  ↳ " else "", info.detail.slice() })
    else if (cause) |label|
        try std.fmt.bufPrint(&buffer, "{s} {s} · {s}", .{ action, reason, label })
    else
        try std.fmt.bufPrint(&buffer, "{s} {s}", .{ action, reason });
    try @import("notices.zig").appendNotice(self, if (outcome == .failed) .failure else .warning, message);
}

/// Align file paths only. Shell commands start one space after the name.
fn namePadding(self: *const Ui, caption: presentation.Caption) usize {
    if (!self.connection.display.detailed or caption.name != null) return 0;
    return switch (caption.kind) {
        .read, .edit => "write_file".len - @import("../activity.zig").toolName(caption.kind).len,
        else => 0,
    };
}

pub fn toolCompleted(self: *Ui, number: ?u64, caption: presentation.Caption, result: r.Execution, local: bool) !void {
    const completion = shared.tools.Completion.fromExecution(result);
    const outcome = completion.outcome;
    const replacement: ?presentation.Caption = if (completion.display) |display|
        try presentation.withBackground(self.allocator, caption, display)
    else if (result.agent) |agent|
        try presentation.agentCaption(self.allocator, caption.name orelse "subagent", agent.title.slice())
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
        const observed = if (outcome == .success and !self.connection.display.detailed) blk: {
            const label = try presentation.singleLine(self.allocator, effective.label, 36);
            errdefer self.allocator.free(label);
            break :blk presentation.Caption{ .kind = effective.kind, .name = if (effective.name) |name| try self.allocator.dupe(u8, name) else null, .label = label, .display = effective.display };
        } else if (outcome == .success) try presentation.completed(self.allocator, effective, completion.file_stats) else blk: {
            // Keep the reason visible even if the path or command is clipped.
            const label = if (outcome.interruptionLabel()) |state|
                try std.mem.concat(self.allocator, u8, &.{ "[", state, if (effective.label.len == 0) "]" else "] ", effective.label })
            else
                try self.allocator.dupe(u8, effective.label);
            errdefer self.allocator.free(label);
            const name = if (effective.name) |display_name| try self.allocator.dupe(u8, display_name) else null;
            errdefer if (name) |display_name| self.allocator.free(display_name);
            break :blk presentation.Caption{
                .kind = effective.kind,
                .name = name,
                .label = label,
                .display = effective.display,
                .failure_reason = if (local or outcome != .failed or result.agent != null) null else try stageFailureReason(self.allocator, effective, result),
            };
        };
        defer observed.deinit(self.allocator);
        // The reason is owned by this completion, not by the Caption contract.
        defer if (observed.failure_reason) |reason| self.allocator.free(reason);
        const handoff = if (effective.display) |display| display.action == .start and outcome == .success else false;
        try prepared.setCommand(self.allocator, observed, outcome, if (handoff or (outcome == .success and !self.connection.display.detailed)) null else completion.duration_ms);
        if (!local and self.connection.display.detailed) {
            const span = &prepared.command_spans.items[0];
            span.name_padding = namePadding(self, effective);
            if (outcome == .success and (effective.kind == .read or effective.kind == .edit or effective.kind == .write))
                span.metric_start = span.label_start + effective.label.len;
        }
        if (effective.kind == .bash and result.test_passed == false and prepared.failure_reason != null and self.connection.display.detailed) {
            prepared.test_failure_label = if (self.connection.display.chinese) "测试命令失败" else "Test command failed";
        }
    }
    if (result.agent) |agent| if (outcome != .success or self.connection.display.detailed) {
        if (agent.detail.len != 0) prepared.agent_details[0] = try self.allocator.dupe(u8, agent.detail.slice());
        if (agent.model.len != 0) prepared.agent_details[1] = try self.allocator.dupe(u8, agent.model.slice());
    };
    try self.reserveRecord();
    const index = self.records.items.len;
    self.records.appendAssumeCapacity(prepared);
    self.registerRecord(index) catch |err| {
        _ = self.records.pop();
        return err;
    };
    const ordinal = number orelse self.tool_views.takeNumber();
    self.records.items[index].tool_number = ordinal;
    if (local) {
        clearToolStage(self);
    } else {
        const detail: ?stage.Highlight = if (outcome != .success or !self.connection.display.detailed or effective.batch != null or effective.display != null) null else switch (effective.kind) {
            .edit => if (result.edit_preview) |pair| .{ .edit = pair } else null,
            .bash => if (result.test_passed == true) .test_passed else if (result.search_count) |n| .{ .matches = n } else null,
            .memory => if (result.search_count) |n| .{ .search = n } else null,
            else => null,
        };
        trackStageResult(self, self.records.items[index].id, outcome == .success, effective.retry_key, detail);
    }
    self.requestDraw();
}

pub fn localCommandOutput(self: *Ui, data: []const u8, truncated: bool) !void {
    const output = try local_command_output.format(self.allocator, data);
    defer self.allocator.free(output.text);
    _ = try self.add(.tool, output.text);
    // A runtime or Bridge cap can cut the JSON envelope itself. Preserve
    // that outer provenance even when the formatter falls back to literal.
    if (truncated) _ = try self.add(.notice, "Command output truncated.");
}

pub fn toolClock(self: *const Ui) presentation.ToolClock {
    return .{
        .now_ms = self.clock_ms,
        .started_ms = self.active_tool.?.started_ms,
        .mode = self.connection.color_mode,
        .flow_elapsed_ms = if (self.connection.display.animations) self.fast_step *| tui.flow_interval_ms else 0,
        .animations = self.connection.display.animations,
    };
}

/// Only the currently running call owns the animated execution clock.
pub fn pendingCommand(self: *Ui, a: std.mem.Allocator, columns: usize) ![]const u8 {
    const glyph = presentation.running_glyph;
    const caption = self.active_tool.?.caption;
    const label = try presentation.commandText(a, caption, glyph);
    defer a.free(label);
    const label_start = presentation.commandPrefixLen(caption, glyph);
    const start = self.active_tool.?.started_ms;
    const background_start = if (caption.display) |display| display.action == .start else false;
    // The band opens on the first character after the tool name and moves
    // one column per 40ms frame. The timer uses the actual elapsed time.
    const elapsed = self.clock_ms -| start;
    return records_module.numberedCommandLine(a, self.active_tool.?.tool_number, label, &.{.{ .start = 0, .end = label.len, .outcome = .pending, .label_start = label_start, .name_padding = namePadding(self, caption) }}, columns, if (background_start) null else elapsed, toolClock(self));
}

/// Ready order and the canonical caption FIFO share the same submission
/// sequence. The running entry still occupies its view until tool_result,
/// but has already consumed its FIFO slot at tool_started.
pub fn waitingBatch(self: *const Ui, entry: tool_views_module.Entry) ?shared.tools.Batch {
    if (!entry.ready or entry.caption.kind != .bash) return null;
    const consumed: usize = if (self.active_tool) |active| if (active.display_key) |identity| @intFromBool(self.tool_views.get(identity) != null) else 0 else 0;
    const index = (self.tool_calls.cursor -| consumed) + entry.order;
    if (index >= self.tool_calls.items.items.len) return null;
    return self.tool_calls.items.items[index].batch;
}

pub fn appendActiveCommand(self: *Ui, a: std.mem.Allocator, lines: *std.ArrayList([]const u8), columns: usize) !void {
    const active = self.active_tool.?;
    if (active.caption.batch) |batch| return records_module.appendBatchLines(a, lines, active.tool_number, batch, columns, .pending, .{ .clock = toolClock(self), .duration_ms = self.clock_ms -| active.started_ms });
    try lines.append(a, try pendingCommand(self, a, columns));
}

pub fn waitingCommand(self: *Ui, a: std.mem.Allocator, entry: tool_views_module.Entry, columns: usize, waiting_ms: ?u64) ![]const u8 {
    var observed: ?presentation.Caption = null;
    defer if (observed) |value| value.deinit(a);
    const caption = if (entry.write_progress != null and entry.caption.kind == .write) blk: {
        observed = try presentation.provisionalWrite(a, entry.caption, entry.write_progress.?);
        break :blk observed.?;
    } else entry.caption;
    const glyph = presentation.statusGlyph(.pending);
    const label = try presentation.commandText(a, caption, glyph);
    defer a.free(label);
    const label_start = presentation.commandPrefixLen(caption, glyph);
    const generating = !entry.ready and entry.write_progress != null and entry.caption.kind == .write;
    // The preview tint never changes file statistics or starts an execution timer.
    return records_module.numberedCommandLine(a, entry.tool_number, label, &.{.{
        .start = 0,
        .end = label.len,
        .outcome = .pending,
        .write_marks = if (caption.write_marks) |marks| marks.shifted(label_start) else null,
        .generating = generating,
        .label_start = label_start,
        .name_padding = namePadding(self, caption),
        .waiting_ms = waiting_ms,
    }}, columns, null, null);
}
