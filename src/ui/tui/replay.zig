//! Remote history replay, snapshot adoption and session reset.
const tui = @import("../tui.zig");
const Ui = tui.Ui;
const login_module = @import("login.zig");
const notices_module = @import("notices.zig");
const queue_module = @import("queue.zig");
const settings_module = @import("settings.zig");
const commands_module = @import("../commands.zig");
const session_client = @import("../session_client.zig");
const std = @import("std");

/// A baseline replaces model history. A session switch also drops local
/// history, except for echoes and notices still waiting below the welcome
/// to enter native scrollback. Neither path replays input to the owner.
fn resetRecords(self: *Ui, keep: enum { local, welcome, none }) void {
    var kept: usize = 0;
    for (self.records.items) |*record| {
        const retain = switch (keep) {
            .local => record.kind.localTranscript() and record.notice_duration_ms == null,
            .welcome => !record.output and record.welcome_followup != .none,
            .none => false,
        };
        if (retain) {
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
}

/// Take the next delta that belongs to the current control epoch. Deltas a
/// replaced controller queued before takeover are discarded, never rendered
/// or allowed to authorize anything in the new session view.
pub fn pollRemote(client: session_client.Client, a: std.mem.Allocator) !?session_client.Item {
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
pub fn seedRemoteInputHistory(self: *Ui, snapshot: *const session_client.Snapshot) void {
    if (self.input_history_seeded or snapshot.input_history.len == 0) return;
    var next: @TypeOf(self.input_history) = .{};
    defer next.deinit(self.allocator);
    for (snapshot.input_history) |prompt| {
        if (!commands_module.historyPrompt(prompt)) continue;
        const owned = next.prepare(self.allocator, prompt) catch return;
        next.commit(self.allocator, owned);
    }
    if (self.input_history.index != null and self.history_draft != null) queue_module.restoreHistoryDraft(self);
    std.mem.swap(@TypeOf(next), &self.input_history, &next);
    self.input_history_seeded = true;
}

/// Local foreground startup uses the same checkpoint contract without a
/// remote snapshot. The borrowed messages are consumed before any task.
pub fn seedLocalInputHistory(self: *Ui) void {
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
        if (!commands_module.historyPrompt(prompt_buf.items)) continue;
        const owned = self.input_history.prepare(self.allocator, prompt_buf.items) catch continue;
        self.input_history.commit(self.allocator, owned);
    }
    self.input_history_seeded = self.input_history.entries.items.len != 0;
}

/// History carries the same host-projected events as live delivery.
pub fn applyHistoryItem(self: *Ui, item: *const session_client.Item) !void {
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
pub fn adoptReplayHistory(self: *Ui, item: *const session_client.Item) void {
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
            self.setNotice(.warning, "History sync paused. Current display kept.");
            self.requestDraw();
            return;
        }
        // Replace the current view with one canonical baseline, including a
        // submit whose receipt overtook the baseline. Do not clear native
        // scrollback, the composer, pending commands, or owner barriers.
        self.clearToolStage();
        self.discardResizedFrame();
        self.clearPermission();
        self.clearActiveTool();
        self.clearToolCaptions();
        self.tool_calls.deinit(self.allocator);
        self.tool_calls = .{};
        self.tool_views.clear(self.allocator);
        // The startup banner and local notices are not canonical history;
        // a first baseline must not erase them before the first frame.
        resetRecords(self, .local);
        self.requestDraw();
    }
    if (item.history_reset) {
        if (self.input_history.index != null and self.history_draft != null) {
            queue_module.restoreHistoryDraft(self);
        } else self.dropHistoryDraft();
        if (!self.input_history_seeded) self.input_history.resetForReplay(self.allocator);
    }
    if (self.input_history_seeded or !item.history_replay or item.display_truncated or !item.canonical_complete) return;
    const committed = switch (item.event) {
        .user_committed => |value| value.text,
        else => return,
    };
    if (!commands_module.historyPrompt(committed)) return;
    const owned = self.input_history.prepare(self.allocator, committed) catch return;
    self.input_history.commitReplay(self.allocator, owned);
}

pub fn bridgeEmpty(self: *const Ui) bool {
    return self.bridge.status().drained;
}

/// Track owner-reported activity. A task that becomes idle without a
/// delivered terminal is settled explicitly after a second observation, so
/// a lost result never leaves the composer stuck in a busy state.
pub fn remoteSynchronizing(self: *const Ui) bool {
    const client = self.remote() orelse return false;
    return remoteSnapshotSynchronizing(self, client.snapshot());
}

pub fn remoteSnapshotSynchronizing(self: *const Ui, snapshot: *const session_client.Snapshot) bool {
    return snapshot.attached and (!snapshot.available or snapshot.control_epoch != self.remote_epoch);
}

pub fn adoptRemoteActivity(self: *Ui, snapshot: *const session_client.Snapshot) void {
    const syncing = remoteSnapshotSynchronizing(self, snapshot);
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
        if (self.remote_idle_ticks >= 2 and self.bridge.terminal == null and bridgeEmpty(self)) {
            if (self.remote_terminal_wait) releaseRemoteTerminalWait(self) else settleRemoteIdle(self);
        }
    }
    self.remote_observed_busy = snapshot.busy;
}

/// Owner-ordered idle consumed a terminal that was already handled: the task
/// view may end, but the delivered result and its notice stay visible. This
/// is not the missing-terminal path.
pub fn releaseRemoteTerminalWait(self: *Ui) void {
    self.remote_terminal_wait = false;
    self.busy = false;
    self.mode = null;
    self.remote_idle_ticks = 0;
    self.requestDraw();
}

pub fn settleRemoteIdle(self: *Ui) void {
    self.retainPhaseReports();
    self.clearToolStage();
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
    self.setNotice(.hint, "Task ended. Reconnect to check the result.");
    self.requestDraw();
}

/// A new control epoch (attach/takeover/session switch) revokes every piece
/// of display authority that belonged to the old session.
pub fn resetSessionView(self: *Ui, snapshot: *const session_client.Snapshot) !void {
    self.todo_panel = .{};
    self.pending_bells = 0;
    @import("quick.zig").reset(self);
    if (self.codex_open or self.codex_opening) login_module.closeCodexLogin(self);
    self.closeJobs();
    self.closeResumePicker();
    self.clearResumePending();
    self.task_top = 0;
    self.shown_reports = @splat(0);
    self.shown_report_next = 0;
    self.staged_band = .{};
    // Revoke old frame and approval authority even if the bridge is busy.
    // Do not adopt the new epoch or destroy the old display until both
    // operations succeed.
    self.clearPermission();
    self.discardResizedFrame();
    self.frame_fresh = false;
    self.displayed_stop = null;
    self.frame_stop = null;
    settings_module.invalidateMenus(self);
    self.delivery_proven = 0;
    self.delivery_receipt = null;
    self.frame_delivery_epoch = 0;
    self.frame_delivery_sequence = 0;
    self.bridge.reset() catch |err| {
        self.setNotice(.warning, "Cannot reset display. Reconnect to sync.");
        self.requestDraw();
        return err;
    };
    const host = self.bridge.host();
    if (host.rebase_permission_fn) |rebase| rebase(host.context) catch |err| {
        self.setNotice(.warning, "Cannot reset display. Reconnect to sync.");
        self.requestDraw();
        return err;
    };
    // The owner's snapshot is the only source of epoch identity.
    self.remote_epoch = snapshot.control_epoch;
    self.discardWithdrawn();
    self.observed_refresh = self.connection.current().metadata_refresh;
    notices_module.baselineSuggestionNotice(self);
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
    self.clearToolStage();
    self.discardResizedFrame();
    resetRecords(self, if (self.natural_flow and @import("requests.zig").freshWelcome(self)) .welcome else .none);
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
    self.deferred_notices.clear(self.allocator);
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
    self.login_workspace = null;
    if (!self.codex_quarantine) {
        self.parser.abandonPaste();
        self.parser.secretMode(false);
    }
    self.input_history.deinit(self.allocator);
    self.input_history_seeded = false;
    self.wipeEditor();
    seedRemoteInputHistory(self, snapshot);
    self.discardResizedFrame();
    self.invalidatePermissionFrame();
    settings_module.invalidateMenus(self);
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
