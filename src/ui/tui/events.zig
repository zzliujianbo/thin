//! Apply runtime events to the transcript and capture display receipts.
const tui = @import("../tui.zig");
const Ui = tui.Ui;
const delivery_module = @import("delivery.zig");
const navigation_module = @import("navigation.zig");
const notices = @import("notices.zig");
const tools_module = @import("tools.zig");
const bridge_module = @import("../bridge.zig");
const p = @import("../../core/protocol.zig");
const r = @import("../../core/runtime.zig");
const records_module = @import("../record.zig");
const shared = @import("../../presentation.zig");
const std = @import("std");
const Kind = records_module.Kind;

/// Tool metadata can precede a complete name. Keep real prose (including
/// progress reports), but never leave a blank draft above the tool row.
fn beginToolPreview(self: *Ui) void {
    self.discardReasoning();
    const index = self.draft orelse return;
    const record = &self.records.items[index];
    if (!record.clipped and !record.mirror_full and record.stream_written == 0 and
        std.mem.trim(u8, record.body.items, " \t\r\n").len == 0)
    {
        self.removeRecord(index);
    } else if (!record.stage_report) {
        record.stage_report = true;
        record.stage_preview_ms = phaseTime(self);
    }
}

fn phaseTime(self: *const Ui) ?u64 {
    return if (self.busy and !self.applying_history and self.connection.display.animations) self.clock_ms else null;
}

/// 新的思考只占一行，不抢占正文或未结束的工具。
pub fn appendDraft(self: *Ui, kind: Kind, value: []const u8) !void {
    if (value.len == 0) return;
    resolveAnswer(self, .progress);
    if (kind == .reasoning and (self.draft != null or self.toolsPending() or self.stageCount() != 0)) return;
    if (std.mem.trim(u8, value, " \t\r\n").len != 0) tools_module.nextPhase(self);
    const prior = if (kind == .reasoning) self.reasoning else self.draft;
    if (prior) |index| {
        try self.records.items[index].append(self.allocator, value);
    } else {
        const index = try self.add(kind, value);
        if (kind == .reasoning) self.reasoning = index else self.draft = index;
    }
    if (kind == .assistant) {
        self.tool_views.awaiting_name = false;
        self.records.items[self.draft.?].stream.?.reversible = true;
        self.discardReasoning();
    }
}

fn showProgress(self: *Ui, index: usize) void {
    // A display allocation failure must not turn an intermediate report
    // into a permanent answer or discard the earlier phases.
    const record = &self.records.items[index];
    self.stage_reports.add(self.allocator, record.body.items, record.stage_preview_ms orelse phaseTime(self)) catch {};
    self.removeRecord(index);
}

const truncation_notice = "Final response was truncated for display. The streamed text is shown above.";

// A new user message closes the preceding reply even when the same task
// continues. Only another round without user input makes it a phase report.
pub fn resolveAnswer(self: *Ui, outcome: enum { final, progress, keep_tools }) void {
    if (outcome != .progress) self.retainPhaseReports();
    const index = self.draft orelse return;
    const record = &self.records.items[index];
    if (!record.pending_answer) return;
    record.pending_answer = false;
    self.draft = null;
    if (outcome == .progress) {
        showProgress(self, index);
    } else if (record.truncated_preview) {
        _ = self.add(.notice, truncation_notice) catch self.setNotice(.warning, truncation_notice);
    }
    // Legacy histories can end without a separate terminal event.
    if (outcome == .final) self.clearToolStage();
    self.requestDraw();
}

/// Canonical visible body replaces the draft. Reasoning is deliberately not
/// retained in UI history; Runtime protocol history remains untouched.
pub fn replaceCommitted(self: *Ui, blocks: []const p.Block, clipped: bool, blocks_complete: bool) !void {
    self.discardReasoning();
    self.tool_views.awaiting_name = false;
    // Some streams send only whitespace in the text field of a tool call.
    // Preserve indentation whenever there is any actual prose.
    const has_call = shared.answer.hasToolCall(blocks);
    const has_prose = shared.answer.hasVisibleText(blocks);
    if (has_prose) tools_module.nextPhase(self);
    if (blocks_complete and !clipped and has_call and !has_prose) {
        if (self.draft) |index| self.removeRecord(index);
        return;
    }
    var withdrawn_preview = false;
    var truncated_stream = false;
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
                if (!clipped and blocks_complete and canonical.items.len <= records_module.canonical_mirror_limit) {
                    const same = !record.clipped and !record.mirror_full and record.body.items.len == canonical.items.len and
                        std.mem.eql(u8, record.body.items, canonical.items);
                    if (!same) {
                        record.output = false;
                        try record.resetStream();
                        record.body.clearRetainingCapacity();
                        record.clipped = false;
                        record.mirror_full = false;
                        try record.append(self.allocator, canonical.items);
                        // Explicit canonical replacement: the older sequences
                        // now require the REPLACEMENT's own source to be shown,
                        // never the retired generation's.
                        if (record.stream) |stream|
                            delivery_module.retargetDeliveryFencesTo(self, record.id, record.stream_generation, stream.acceptedSourceEnd());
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
                delivery_module.retargetDeliveryFencesTo(self, record.id, record.stream_generation, 0);
            }
        }
    } else {
        // No prior draft (e.g. reasoning-only preview was discarded): the
        // canonical text creates the record exactly as before.
        for (blocks) |block| switch (block) {
            .text => |v| try appendDraft(self, .assistant, v),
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
    if (self.draft) |i| {
        const record = &self.records.items[i];
        // Complete blocks override speculative tool previews. Partial
        // commits can omit a call already observed during streaming.
        if ((blocks_complete and !clipped) or has_call) record.stage_report = has_call;
        if (record.stage_report) {
            showProgress(self, i);
            return;
        }
        if (self.busy or self.applying_history or self.remote() != null) {
            record.pending_answer = true;
            if (record.stream) |stream| stream.reversible = true;
            record.truncated_preview = truncated_stream;
            // An idle local checkpoint can end at the answer without a
            // terminal event. Active reattachments still need the live rows.
            if (self.applying_history and !self.busy and self.remote() == null) {
                self.retainPhaseReports();
                self.clearToolStage();
            }
            return;
        }
        // A standalone, synchronous reply has no later task terminal.
        self.retainPhaseReports();
        self.clearToolStage();
    }
    self.draft = null;
    if (withdrawn_preview) _ = try self.add(.notice, "Stream preview withdrawn (final response has no text)");
    if (truncated_stream) _ = try self.add(.notice, truncation_notice);
}

/// 把一个 bridge 事件应用到 UI 状态：追加文本、更新状态、插入审批或工具记录等。
pub fn event(self: *Ui, item: bridge_module.Item) !void {
    return applyEvent(self, item.event, item.display_truncated, item.canonical_complete);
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
            candidate = recordIndexOfId(self, before.draft_id);
        },
        .assistant_committed => candidate = recordIndexOfId(self, before.draft_id),
        .reasoning => |v| {
            // Empty thinking keeps its explicit UX ownership (the record's
            // newest rows prove it) but carries no new source.
            candidate = recordIndexOfId(self, before.reasoning_id);
            reasoning = true;
            source = v.len != 0;
        },
        // The tool result owns its newly appended row.
        .tool_result => source = false,
        .finished => |result| if (result.archived_summary) {
            source = false;
        } else return,
        .user_committed, .compacted, .compaction_failed, .compaction_skipped, .retry_progress, .fallback => {},
        else => return,
    }
    if (candidate == null) candidate = newestDeliveryRecord(self, before.next_id);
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

fn finishCompactionStatus(self: *Ui, message: []const u8) !usize {
    if (self.compaction_status_id) |id| {
        self.compaction_status_id = null;
        if (recordIndexOfId(self, id)) |index| {
            const record = &self.records.items[index];
            // A notice already committed to scrollback cannot be edited
            // reliably; keep it as history and append the outcome.
            if (!record.output) {
                record.body.clearRetainingCapacity();
                try record.append(self.allocator, message);
                record.single_row = false;
                record.invalidate();
                self.requestDraw();
                return index;
            }
        }
    }
    return self.add(.notice, message);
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

pub fn settleInterruptedCompaction(self: *Ui) void {
    if (!self.compaction_active) return;
    self.compaction_active = false;
    _ = finishCompactionStatus(self, "Compaction interrupted; context was not changed.") catch return;
}

/// One typed event applied to the UI. Local workers reach this through the
/// Bridge; owned remote display deltas reuse the same path directly.
pub fn applyEvent(self: *Ui, event_: r.Event, display_truncated: bool, canonical_complete: bool) !void {
    return applyNumberedEvent(self, event_, display_truncated, canonical_complete, null);
}

pub fn applyNumberedEvent(self: *Ui, event_: r.Event, display_truncated: bool, canonical_complete: bool, ordinal: ?u64) !void {
    switch (event_) {
        .user_committed, .assistant_committed, .tool_view, .tool_preview, .tool_started, .tool_result, .finished => self.response_wait_started_ms = null,
        else => {},
    }
    switch (event_) {
        .user_committed => {
            // Keep the full reply ahead of the steering message. Preserve
            // the running call window and leave tool-only phases live.
            if ((self.applying_history or !self.busy) and (ordinal orelse 0) == 0) {
                resolveAnswer(self, .final);
            } else if (self.draft != null) {
                resolveAnswer(self, .keep_tools);
            }
        },
        // appendDraft handles text and reasoning after ignoring empty updates.
        .assistant_committed, .tool_started, .tool_result => resolveAnswer(self, .progress),
        .state => |state| if (state == .calling_model) resolveAnswer(self, .progress),
        .tool_views => |views| if (views.phase == .begin) resolveAnswer(self, .progress),
        else => {},
    }
    const delivery_before = captureDeliveryBefore(self);
    defer captureDeliveryReceipt(self, delivery_before, event_);
    if (event_ == .text or event_ == .reasoning) self.requestBodyDraw() else self.requestDraw();
    if (event_.panelTool()) |panel| {
        self.tool_views.awaiting_name = false;
        // A provisional caption may have used this key before the final name.
        const key = switch (event_) {
            .tool_view => |v| v.key,
            .tool_started => |v| v.display_key,
            .tool_result => |v| v.display_key,
            else => unreachable,
        };
        if (key) |identity| self.tool_views.remove(self.allocator, identity);
        if (event_ == .tool_view and event_.tool_view.key.generation == self.tool_views.generation)
            self.tool_views.panel_preview = event_.tool_view.key.index;
        if (panel == .collect and (event_ == .tool_started or event_ == .tool_result))
            self.tool_views.collecting_child = event_ == .tool_started;
        if (panel != .todo and event_ == .tool_result) {
            var result = event_.tool_result.result;
            result.truncated = result.truncated or display_truncated;
            try tools_module.childOutcome(self, panel, result);
        }
        return;
    }
    // Archived counters and retry hints never complete a live task.
    if (event_ == .finished and event_.finished.archived_summary) {
        const archived = event_.finished;
        resolveAnswer(self, if (archived.status == .success) .final else .keep_tools);
        tools_module.settleStage(self, archived.status);
        if (archived.status == .success and archived.hide_replay_summary) return;
        const i = try self.addRecord(.notice, switch (archived.status) {
            .success => "",
            .failed => if (!archived.retry_available) "Failed" else if (archived.connection_lost)
                notices.lost_connection ++ notices.continue_hint
            else
                "Failed" ++ notices.continue_hint,
            .canceled => "Canceled",
            .paused => "Paused",
        });
        self.records.items[i].notice_level = switch (archived.status) {
            .success => .plain,
            .failed => .failure,
            .canceled, .paused => .warning,
        };
        self.records.items[i].notice_blank_around = archived.status == .canceled;
        self.records.items[i].notice_duration_ms = archived.duration_ms;
        self.records.items[i].notice_files_edited = archived.files_edited;
        self.records.items[i].notice_file_ops = archived.file_ops;
        self.records.items[i].notice_metrics = archived.metrics;
        self.records.items[i].notice_chinese = self.connection.display.chinese;
        self.records.items[i].notice_tool_calls = archived.tool_calls;
        return;
    }
    self.display.observe(event_, self.clock_ms);
    const meter = &self.display.meter;
    if (!meter.call_active or meter.streaming()) self.response_wait_started_ms = null;
    switch (event_) {
        .state => |state| {
            self.response_wait_started_ms = if (meter.call_active and !self.applying_history) self.clock_ms else null;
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
            if (state == .compacting) try beginCompactionStatus(self);
            self.mode = state;
        },
        .user_committed => |v| {
            if (self.applying_history and (ordinal orelse 0) == 0) self.clearToolStage();
            _ = try self.add(.user, v.text);
            self.clearActiveTool();
            self.tool_views.clearGeneration(self.allocator);
            // Live rows carry the task watermark; cold rows carry the
            // owner's reconstructed ordinal, including through steering.
            if (ordinal) |watermark| self.tool_views.last_number = watermark else if (self.applying_history) self.tool_views.last_number = 0;
            if (self.tool_views.last_number == 0) self.tool_views.phase_base = 0;
            self.draft = null;
            self.discardReasoning();
        },
        .permission_cleared => |id| {
            self.settlePermissionDelivery(id, self.inject_epoch);
            if (self.permission) |permission| if (permission.id == id and permission.epoch == self.inject_epoch) self.clearPermission();
        },
        .text => |v| {
            try appendDraft(self, .assistant, v);
            if (p.stream_probe) |probe| probe.mark(.applied, v);
            if (display_truncated and self.draft != null) {
                self.records.items[self.draft.?].clipped = true;
                self.records.items[self.draft.?].invalidate();
            }
        },
        .reasoning => |v| {
            try appendDraft(self, .reasoning, v);
            if (display_truncated and self.reasoning != null) {
                self.records.items[self.reasoning.?].clipped = true;
                self.records.items[self.reasoning.?].invalidate();
            }
        },
        .assistant_committed => |blocks| {
            try self.captureToolCaptions(blocks);
            if (display_truncated or !canonical_complete) {
                for (self.tool_calls.items.items) |*call| call.retry_key = null;
            }
            try replaceCommitted(self, blocks, display_truncated, canonical_complete);
        },
        .permission => |permission| {
            self.revokeResumeChoice();
            navigation_module.displaceJobs(self); // A late list receipt cannot cover or own this approval.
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
            self.discardReasoning();
            const caption = try self.executionCaption(tool.name, tool.display_key);
            if (self.commandKind()) self.clearToolStage();
            self.tool_views.awaiting_name = false;
            self.clearActiveTool();
            self.active_tool = .{ .id = tool.id, .tool_number = self.tool_views.ownedNumber(ordinal) orelse self.tool_views.numberFor(tool.display_key) orelse self.tool_views.takeNumber(), .caption = caption, .started_ms = tool.started_ms orelse self.clock_ms, .display_key = tool.display_key };
            self.fast_step = 0;
            self.fast_next_ms = self.clock_ms +| tui.flow_interval_ms;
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
            self.tool_views.awaiting_name = false;
            if (self.active_tool) |active| {
                if (active.id == tool.id) {
                    // Both events may arrive in one UI tick; use the worker's
                    // measured result, never queue-drain time as execution time.
                    try self.toolCompleted(self.tool_views.ownedNumber(ordinal) orelse active.tool_number, active.caption, result, local);
                    if (active.display_key orelse tool.display_key) |identity| self.tool_views.remove(self.allocator, identity);
                    self.clearActiveTool();
                }
            } else {
                const caption = try self.executionCaption(tool.name, tool.display_key);
                defer caption.deinit(self.allocator);
                try self.toolCompleted(self.tool_views.ownedNumber(ordinal) orelse self.tool_views.numberFor(tool.display_key), caption, result, local);
                if (tool.display_key) |identity| self.tool_views.remove(self.allocator, identity);
            }
            if (local and !result.denied and result.interruption() == null) try self.localCommandOutput(result.text, result.truncated);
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
            const index = try finishCompactionStatus(self, message);
            self.records.items[index].notice_blank_around = true;
        },
        .compaction_failed => |failure| {
            self.compaction_active = false;
            _ = try finishCompactionStatus(self, compactionFailureNotice(failure.err, failure.name));
        },
        .compaction_skipped => |value| {
            self.compaction_active = false;
            _ = try self.add(.notice, switch (value.reason) {
                .recent => "Automatic compaction skipped: context has not grown enough since the last compaction.",
                .rejected => "Automatic compaction skipped: the last automatic summary was rejected; context remains within budget.",
            });
        },
        // Refresh the active list and acknowledge the event without adding a transcript row.
        .background_completed => {},
        // 这些事件对 UI 没有需要展示的内容。
        .finished => |result| tools_module.finishToolRows(self, result.status),
        // Only the presence of this typed event is displayable. Arguments
        // stay private until a bounded tool_view supplies a safe caption.
        .tool_preview => |preview| {
            if (self.tool_views.panel_preview == preview.index) return;
            if (self.tool_views.generation != null and !self.toolsPending()) {
                self.tool_views.awaiting_name = true;
                beginToolPreview(self);
            }
        },
        .tool_view => |view| {
            self.tool_views.panel_preview = null;
            if (ordinal) |n| try self.tool_views.upsertOwned(self.allocator, view, n) else try self.tool_views.upsert(self.allocator, view);
            if (self.toolsPending()) beginToolPreview(self);
        },
        .tool_views => |stream| switch (stream.phase) {
            .begin => self.tool_views.begin(self.allocator, stream.generation),
            .commit => self.tool_views.commit(self.allocator, stream.generation),
            .discard => self.tool_views.discard(self.allocator, stream.generation),
        },
    }
}
