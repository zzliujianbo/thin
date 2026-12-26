//! Composer history, queue ownership, stop confirmation and cancellation.
const tui = @import("../tui.zig");
const Ui = tui.Ui;
const requests_module = @import("requests.zig");
const commands_module = @import("../commands.zig");
const composer_layout = @import("../composer_layout.zig");
const inbox_module = @import("../../core/inbox.zig");
const input = @import("../input.zig");
const notices = @import("../notice.zig");
const r = @import("../../core/runtime.zig");
const std = @import("std");
const text = @import("../text.zig");
const Copy = notices.Copy;
const StopIdentity = tui.StopIdentity;

/// Return the unsent draft parked by Up browsing to the editor without
/// allocating: bytes, cursor and paste provenance are the ones the user
/// left behind. The moved value is cleared from `history_draft` first so
/// `wipeEditor`'s own cleanup cannot free it twice.
pub fn restoreHistoryDraft(self: *Ui) void {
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

pub fn dropHistoryDraft(self: *Ui) void {
    if (self.history_draft) |*draft| {
        draft.clear();
        std.crypto.secureZero(u8, draft.bytes.allocatedSlice());
        draft.deinit();
    }
    self.history_draft = null;
    self.history_draft_pasted = false;
    self.history_draft_command_mode = false;
}

pub fn navigateInput(self: *Ui, forward: bool) !void {
    // Only the exact raw-input origin enters history. A top visual line at
    // any other column must not discard the draft or browse history.
    if (self.editor.cursor != 0) {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const cols = self.size.columns -| 1;
        const prepared = try self.prepareComposer(a, self.connection.current(), cols);
        const visible = prepared.editable_text;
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
    try recallInput(self, selected);
}

pub fn recallInput(self: *Ui, selected: @import("../input_history.zig").History.Selection) !void {
    // Allocate a replacement before moving either owner; OOM preserves the
    // selected entry, draft, original cursor and paste provenance.
    var replacement: input.Editor = .{ .allocator = self.editor.allocator };
    errdefer replacement.deinit();
    const selected_command = selected.text.len != 0 and selected.text[0] == '!';
    if (!try replacement.insert(if (selected_command) selected.text[1..] else selected.text)) return error.InputLimit;
    replacement.cursor = 0; // Repeated history keys still satisfy the rule.
    if (self.input_history.index == null) {
        dropHistoryDraft(self);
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

pub fn detachInbox(self: *Ui) void {
    if (self.attached_runtime) |runtime| runtime.inbox = null;
    self.attached_runtime = null;
}

pub fn attachInbox(self: *Ui, runtime: *r.Runtime) void {
    self.queue_owner = .{ .runtime = runtime, .session = self.connection.current().session_id };
    runtime.inbox = &self.inbox;
    self.attached_runtime = runtime;
}

pub fn showQueueConflict(self: *Ui) void {
    self.setNotice(.queue_conflict, "Queue belongs to another session. Ctrl+C to review before clearing.");
}

pub fn queueOwnerMatches(self: *Ui) bool {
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

pub fn enqueueDraft(self: *Ui, kind: inbox_module.Kind) !void {
    if (self.command_mode) {
        self.setNotice(.warning, "Commands require an idle session");
        return;
    }
    const value = std.mem.trim(u8, self.editor.bytes.items, " \t\r\n");
    if (value.len == 0) return;
    if (commands_module.slashName(value) != null or value[0] == '!') {
        self.setNotice(.warning, "Only ordinary conversation text can be queued");
        self.publishCurrentNotice();
        return;
    }
    if (self.poisoned or self.stop_open or !queueOwnerMatches(self)) {
        self.setNotice(.warning, "Queue unavailable for this task/session");
        return;
    }
    if (kind == .steering and switch (self.taskKind()) {
        .command, .compact => true,
        .prompt, .review, .retry => false,
    }) {
        self.setNotice(.warning, "Alt+Enter queues a message for the next turn.");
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
        requests_module.enqueueSucceeded(self);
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
    requests_module.enqueueSucceeded(self);
}

pub fn dispatchNext(self: *Ui) !void {
    // The backend dispatches its own queue; the UI never launches a remote job.
    if (self.remote() != null) return;
    if (self.terminal_notice_pending != null or self.busy or self.future != null or self.exitAuthorized() or self.poisoned or self.stop_open or
        self.secret_mode or self.secret_quarantine or self.settings_open or self.provider_open or self.model_picker != null) return;
    if (self.clock_ms < self.queue_retry_at_ms) return;
    if (!queueOwnerMatches(self)) return;
    const lease = self.inbox.claimNext() orelse {
        self.queue_retry_at_ms = 0;
        self.queue_retry_delay_ms = tui.queue_retry_initial_ms;
        return;
    };
    const runtime = self.connection.current().runtime orelse {
        self.inbox.restore(lease);
        return;
    };
    self.startPrompt(runtime, lease.text, .prompt) catch {
        self.inbox.restore(lease);
        self.queue_retry_at_ms = self.clock_ms +| self.queue_retry_delay_ms;
        self.queue_retry_delay_ms = @min(self.queue_retry_delay_ms * 2, tui.queue_retry_max_ms);
        self.setNotice(.warning, "Queued launch failed; message kept");
        self.requestDraw();
        return;
    };
    if (self.inbox.commit(lease)) |value| {
        var entry = value;
        entry.deinit();
        self.queue_retry_at_ms = 0;
        self.queue_retry_delay_ms = tui.queue_retry_initial_ms;
    }
    self.requestDraw();
}

pub fn stopIdentity(self: *Ui) StopIdentity {
    const state = self.connection.current();
    return .{ .runtime = state.runtime, .session = state.session_id, .task_epoch = self.task_epoch, .revision = self.queueSnapshot().revision, .busy = self.busy, .remote_epoch = self.remote_epoch };
}

pub fn invalidateStop(self: *Ui) void {
    self.stop_generation +%= 1;
    self.displayed_stop = null;
    self.frame_stop = null;
    self.requestDraw();
}

pub fn refreshStop(self: *Ui) void {
    const revision = self.queueSnapshot().revision;
    if (self.queue_revision != revision) {
        self.queue_revision = revision;
        self.requestDraw();
    }
    if (!self.stop_open) return;
    const identity = stopIdentity(self);
    if (self.remote() != null) {
        if (self.stop_identity) |old| {
            if (old.remote_epoch != identity.remote_epoch or !std.meta.eql(old.session, identity.session)) {
                // The owner behind this modal was replaced. Close against the
                // old identity (its epoch no longer matches, so no release is
                // sent) instead of rebinding Esc to the new session.
                closeStop(self);
                return;
            }
        }
    }
    if (!std.meta.eql(self.stop_identity, @as(?StopIdentity, identity))) {
        self.stop_identity = identity;
        self.stop_danger = false;
        invalidateStop(self);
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
                    self.setNotice(.failure, "Stop dismissed. Reconnect to release the pending confirmation.");
                    self.publishCurrentNotice();
                };
            }
        }
    } else self.inbox.pauseClaims(false);
    self.stop_open = false;
    self.stop_instance +%= 1;
    self.stop_danger = false;
    self.stop_identity = null;
    invalidateStop(self);
    self.parser.stop_feed = true;
}

pub fn stopKey(self: *Ui, event_: input.Event) void {
    refreshStop(self);
    if (!self.stop_open) return;
    switch (event_) {
        .escape => closeStop(self),
        .left, .right, .up, .down, .tab => {
            self.stop_danger = switch (event_) {
                .right, .down => true,
                .left, .up => false,
                else => !self.stop_danger,
            };
            invalidateStop(self);
            self.parser.stop_feed = true;
        },
        .enter => {
            if (self.displayed_stop != self.stop_generation or self.parser.pasted or
                self.parser.utf8_len != 0 or self.parser.escape_len != 0)
            {
                // A held Enter started before ACK cannot become a later
                // dangerous authorization merely because output caught up.
                self.stop_danger = false;
                invalidateStop(self);
                self.parser.stop_feed = true;
                return;
            }
            if (!self.stop_danger) return closeStop(self);
            const identity = self.stop_identity orelse return;
            if (!std.meta.eql(identity, stopIdentity(self))) {
                refreshStop(self);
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
                    closeStop(self);
                    return;
                };
            } else if (!self.inbox.cancelClear(identity.revision, self.cancel)) {
                refreshStop(self);
                return;
            }
            captureCancel(self, null);
            self.clearPermission();
            // The owner clears its own barrier on a successful cancel/clear.
            self.stop_open = false;
            self.stop_identity = null;
            invalidateStop(self);
            self.parser.stop_feed = true;
            self.setNotice(.hint, "Stop requested. Queue cleared. Draft kept.");
        },
        .paste_start => {
            self.stop_danger = false;
            invalidateStop(self);
            // Consume the paste through its terminator; batch_paste keeps
            // its tail quarantined without stranding Parser.pasted=true.
        },
        .cancel => {
            self.stop_danger = false;
            invalidateStop(self);
            self.parser.stop_feed = true;
        },
        else => {},
    }
}

pub fn openStop(self: *Ui) void {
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

pub fn escapeQueue(self: *Ui) !void {
    self.parser.stop_feed = true;
    if (self.editor.bytes.items.len != 0) {
        self.setNotice(.warning, "Draft kept; clear it before withdrawing a pending message");
        return;
    }
    if (self.withdrawn_draft) |bytes| {
        self.withdrawn_draft = null;
        requests_module.adoptWithdrawn(self, bytes);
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
                self.setNotice(.warning, Copy.already_taken);
                return;
            };
            defer self.allocator.free(draft);
            if (!(try self.editor.insert(draft))) {
                self.setNotice(.warning, "Could not withdraw into the draft; pending message kept");
                return;
            }
            self.editor_pasted = false;
            self.input_history.index = null;
            self.publishNotice(Copy.draft_restored);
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
            self.publishNotice(Copy.draft_restored);
        } else self.setNotice(.warning, Copy.already_taken);
        return;
    }
    if (self.busy) requestCancel(self);
}

pub fn captureCancel(self: *Ui, ticket: ?u64) void {
    if (self.active_tool == null) self.tool_views.captureCancel(self.allocator, ticket);
}

pub fn requestCancel(self: *Ui) void {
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
        captureCancel(self, null);
        self.setNotice(.hint, tui.canceling_notice);
        self.clearPermission();
        self.parser.stop_feed = true;
        return;
    }
    captureCancel(self, null);
    self.cancel.cancel();
    self.setNotice(.hint, tui.canceling_notice);
    self.clearPermission();
}
