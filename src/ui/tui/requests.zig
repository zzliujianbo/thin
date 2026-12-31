//! Session requests, pending editor ownership and completion handlers.
const tui = @import("../tui.zig");
const Ui = tui.Ui;
const login_module = @import("login.zig");
const navigation_module = @import("navigation.zig");
const notices_module = @import("notices.zig");
const queue_module = @import("queue.zig");
const settings_module = @import("settings.zig");
const submission_module = @import("submission.zig");
const tools_module = @import("tools.zig");
const notices = @import("../notice.zig");
const remote_action = @import("../remote_action.zig");
const session_client = @import("../session_client.zig");
const std = @import("std");
const welcome_view = @import("../welcome.zig");
const AsyncPending = tui.AsyncPending;
const AsyncPurpose = tui.AsyncPurpose;
const Copy = notices.Copy;
const NoticeKind = notices.NoticeKind;

/// Directory path lookup has its own context; other failures keep the
/// decoded backend cause (including worker startup and transport failures).
pub fn directoryError(err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound => "Directory not found",
        error.NotDir => "Path is not a directory",
        error.AccessDenied, error.PermissionDenied => "Permission denied for project directory",
        error.InvalidPath => "Invalid directory path",
        error.Busy => tui.directory_idle_hint,
        error.StaleControl => "Session changed; check /cd before switching",
        else => session_client.describe(err),
    };
}

pub fn manageFailure(self: *Ui, request: session_client.Manage, err: anyerror) void {
    if (request == .@"resume") {
        const reason: ?[]const u8 = switch (err) {
            error.CurrentSessionRunning => "Cannot switch sessions while the current task is running. Wait for it to finish, then retry /resume.",
            error.ControllerAttached => "Session open in another terminal. Use it there or disconnect it before /resume.",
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
        .new_session => switch (err) {
            error.Transport => self.setNotice(.warning, if (self.connection.display.chinese) "连接异常，/new 未能切换到新会话" else "Connection error during /new. Could not switch to a new session."),
            else => self.setNotice(.warning, describeError(self, err)),
        },
        .rename => switch (err) {
            error.ResumeNotFound => self.setNotice(.warning, if (self.connection.display.chinese) "请先发送消息或恢复已保存的会话" else "Send a message or resume a saved session before renaming"),
            error.InvalidTitle => self.setNotice(.warning, if (self.connection.display.chinese) "标题无效或含有凭据，请换一个标题" else "Invalid title or credential detected. Choose another title."),
            else => operationFailure(self, .warning, "Rename session", err),
        },
        .saved_sessions => operationFailure(self, .warning, "List saved sessions", err),
        .@"resume" => |target| switch (err) {
            error.ConfigurationUnavailable, error.ProjectNotWritable => self.setNotice(.warning, describeError(self, err)),
            error.UnsafeResumeFile, error.CheckpointUnreadable => resumeTargetFailure(self, target.id, "Open storage for selected session", err),
            error.ResumeNotFound, error.InvalidCheckpoint, error.InvalidResumeLength, error.InvalidResumeMagic, error.InvalidResumeVersion, error.InvalidResumeSelection => {
                // Only the validated archive ID is a filename. Picker titles and
                // project strings are not error text and may be private.
                if (!@import("../../app/session_id.zig").valid(target.id)) return operationFailure(self, .warning, "Load selected session archive", err);
                const message = std.fmt.allocPrint(self.allocator, "Load .thin/sessions/{s}.session: {s}", .{ &target.id, @errorName(err) }) catch return self.setNotice(.warning, "Cannot load selected session archive");
                self.adoptNotice(.warning, message);
            },
            else => resumeTargetFailure(self, target.id, "Resume selected session", err),
        },
        .change_directory => self.setNotice(.warning, directoryError(err)),
        else => self.setNotice(.warning, describeError(self, err)),
    }
}

fn resumeTargetFailure(self: *Ui, id: [32]u8, comptime operation: []const u8, err: anyerror) void {
    if (!@import("../../app/session_id.zig").valid(id)) return operationFailure(self, .warning, operation, err);
    const message = std.fmt.allocPrint(self.allocator, operation ++ " {s}: {s}", .{ &id, @errorName(err) }) catch return self.setNotice(.warning, operation ++ " failed");
    self.adoptNotice(.warning, message);
}

fn operationFailure(self: *Ui, kind: NoticeKind, comptime operation: []const u8, err: anyerror) void {
    const cause = switch (err) {
        error.AuthStoreBusy, error.AuthVersionConflict, error.PermissionDenied, error.AccessDenied => describeError(self, err),
        else => @errorName(err),
    };
    const message = std.fmt.allocPrint(self.allocator, operation ++ ": {s}", .{cause}) catch return self.setNotice(kind, operation ++ " failed");
    self.adoptNotice(kind, message);
}

pub fn settingsSaveFailure(self: *Ui, err: anyerror) void {
    if (err == error.ConfigurationUnavailable) return self.setNotice(.warning, describeError(self, err));
    operationFailure(self, .warning, "Save settings (~/.thin/config.json)", err);
}

pub fn credentialFailure(self: *Ui, err: anyerror) void {
    const kind = asyncFailureKind(self, .configure);
    if (err == error.ConfigurationUnavailable) return self.setNotice(kind, describeError(self, err));
    operationFailure(self, kind, "Save credential (~/.thin/config.json)", err);
}

pub fn logoutFailure(self: *Ui, err: anyerror) void {
    operationFailure(self, .warning, "Remove credential (~/.thin/config.json)", err);
}

pub fn actionFailure(self: *Ui, action: remote_action.Action, purpose: AsyncPurpose, err: anyerror) void {
    switch (action) {
        .manage => |request| manageFailure(self, request, err),
        .configure => credentialFailure(self, err),
        .logout => logoutFailure(self, err),
        .preference, .image, .suggestion_model, .proxy, .proxy_address => settingsSaveFailure(self, err),
        else => self.setNotice(asyncFailureKind(self, purpose), if (purpose == .codex_login) @errorName(err) else describeError(self, err)),
    }
}

pub fn describeError(_: *Ui, err: anyerror) []const u8 {
    return session_client.describe(err);
}

/// Only occupied entries are inspected during a UI tick. Tickets identify
/// completions, so filling a removed slot with the last entry is safe.
pub const Pending = struct {
    storage: [8]AsyncPending = undefined,
    len: usize = 0,

    pub fn items(self: *Pending) []AsyncPending {
        return self.storage[0..self.len];
    }

    pub fn append(self: *Pending, value: AsyncPending) *AsyncPending {
        std.debug.assert(self.len < self.storage.len);
        self.storage[self.len] = value;
        self.len += 1;
        return &self.storage[self.len - 1];
    }

    fn take(self: *Pending, ticket: u64) ?AsyncPending {
        for (self.items(), 0..) |*entry, index| {
            if (entry.ticket != ticket) continue;
            const result = entry.*;
            self.len -= 1;
            if (index != self.len) entry.* = self.storage[self.len];
            self.storage[self.len] = undefined;
            return result;
        }
        return null;
    }
};

pub fn hasAsync(self: *const Ui, purpose: AsyncPurpose) bool {
    for (self.async_pending.storage[0..self.async_pending.len]) |*value| {
        if (value.purpose == purpose) return true;
    }
    return false;
}

pub fn presentationWaiting(self: *const Ui) bool {
    // A request is not an accepted Runtime task, but it is not a settled
    // idle composer either. Keep task/history state receipt-gated.
    return self.async_pending.len != 0;
}

fn urgentAsync(purpose: AsyncPurpose) bool {
    return switch (purpose) {
        .approve, .cancel, .cancel_clear, .open_stop, .release_stop => true,
        else => false,
    };
}

pub fn normalAsyncPending(self: *const Ui) bool {
    for (self.async_pending.storage[0..self.async_pending.len]) |*value| {
        if (!urgentAsync(value.purpose)) return true;
    }
    return false;
}

pub fn blocksSubmit(self: *const Ui) bool {
    // Thinking/metadata probes do not switch the primary model or session.
    // Preserve a fast Enter behind them instead of dropping submit intent.
    for (self.async_pending.storage[0..self.async_pending.len]) |*value| {
        if (!urgentAsync(value.purpose) and value.purpose != .effort and value.purpose != .refresh) return true;
    }
    return false;
}

pub fn asyncFailureKind(self: *const Ui, purpose: AsyncPurpose) NoticeKind {
    return switch (purpose) {
        .submit, .release_stop => .failure,
        .codex_login => if (self.codex_open or self.codex_opening) .callback_hint else .hint,
        .configure => if (tui.configured(self.connection.current())) .warning else .failure,
        else => .warning,
    };
}

pub fn beginAsync(self: *Ui, action: remote_action.Action, purpose: AsyncPurpose) ?*AsyncPending {
    const channel = self.connection.async_actions orelse return null;
    if ((!urgentAsync(purpose) and (if (purpose == .submit) blocksSubmit(self) else normalAsyncPending(self))) or
        (purpose != .open_stop and purpose != .release_stop and hasAsync(self, purpose)))
    {
        self.setNotice(.operation_pending, "Action pending. Draft kept.");
        return null;
    }
    if (self.async_pending.len == self.async_pending.storage.len) {
        self.setNotice(.warning, "Too many pending actions. Draft kept.");
        return null;
    }
    const original = self.allocator.dupe(u8, self.editor.bytes.items) catch {
        self.setNotice(asyncFailureKind(self, purpose), "Out of memory; action not sent");
        self.publishCurrentNotice();
        return null;
    };
    const epoch = if (purpose == .approve) (if (self.permission) |permission| permission.epoch else self.remote_epoch) else self.remote_epoch;
    const ticket = channel.start(epoch, action) catch |err| {
        self.allocator.free(original);
        actionFailure(self, action, purpose, err);
        self.publishCurrentNotice();
        return null;
    };
    const slot = self.async_pending.append(.{ .ticket = ticket, .purpose = purpose, .original_editor = original, .editor_revision = self.editor_revision, .epoch = epoch, .permission_id = if (self.permission) |permission| permission.id else null, .previous_effort = self.connection.current().reasoning_effort, .settings_generation = self.settings_menu.generation, .stop_instance = self.stop_instance });
    if (purpose == .cancel or purpose == .cancel_clear) queue_module.captureCancel(self, ticket);
    if (purpose == .open_stop or purpose == .release_stop) self.async_stop_intent = ticket;
    // Effort changes do not transfer input ownership; retain the rest of
    // this feed without clearing a barrier set by an earlier action.
    if (purpose != .effort) self.parser.stop_feed = true;
    if (purpose != .approve and purpose != .effort and purpose != .refresh and !(action == .manage and action.manage == .background_jobs)) {
        self.setNotice(.waiting, tui.pending_session_notice);
        slot.waiting_event = self.notice.event;
    }
    self.requestDraw();
    return slot;
}

pub fn clearSubmittedEditor(self: *Ui, pending: *const AsyncPending) void {
    if (self.editor_revision == pending.editor_revision and std.mem.eql(u8, self.editor.bytes.items, pending.original_editor)) self.wipeEditor();
}

pub fn adoptEditorOwned(self: *Ui, bytes: []u8) void {
    if (!self.parser.secret) self.parser.abandonPaste();
    self.editor.deinit();
    self.editor = .{ .allocator = self.allocator, .bytes = .{ .items = bytes, .capacity = bytes.len, .pointer_stability = .{} }, .cursor = bytes.len };
    self.editor_pasted = false;
    self.command_mode = false;
    self.history_draft_command_mode = false;
    self.input_history.index = null;
    self.vertical_column = null;
}

pub fn adoptWithdrawn(self: *Ui, bytes: []u8) void {
    adoptEditorOwned(self, bytes);
    publishNotice(self, Copy.draft_restored);
}

pub fn activateStop(self: *Ui) void {
    self.revokeResumeChoice();
    self.stop_instance +%= 1;
    self.stop_open = true;
    self.stop_danger = false;
    self.stop_identity = self.stopIdentity();
    queue_module.invalidateStop(self);
    self.parser.stop_feed = true;
}

pub fn pumpAsync(self: *Ui) void {
    const channel = self.connection.async_actions orelse return;
    for (0..self.async_pending.storage.len) |_| {
        var completion = channel.poll() orelse break;
        defer completion.deinit();
        if (completion.request.action == .quick) {
            @import("quick.zig").complete(self, &completion);
            continue;
        }
        var pending = self.async_pending.take(completion.request.ticket) orelse continue;
        defer pending.deinit(self.allocator);
        if (pending.purpose == .cancel or pending.purpose == .cancel_clear) {
            const current = if (self.remote()) |client| pending.epoch == self.remote_epoch and pending.epoch == client.snapshot().control_epoch else false;
            if (!current or completion.obsolete or completion.failure != null) self.tool_views.rejectCancel(self.allocator, pending.ticket);
            if (!current) continue;
        }
        if (pending.purpose == .manage and completion.request.action.manage == .background_jobs) {
            const panel = if (self.jobs) |*panel| panel else continue;
            if (panel.ticket != pending.ticket) continue; // Esc or a different owner.
            if (completion.obsolete or !navigation_module.jobsContextCurrent(self)) {
                self.closeJobs();
            } else if (completion.failure) |err| {
                navigation_module.jobsFailed(self, err);
            } else if (completion.value == .managed) {
                navigation_module.acceptJobs(self, &completion.value.managed);
            } else navigation_module.jobsFailed(self, error.ListUnavailable);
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
            if (completion.obsolete or (completion.failure != null and completion.failure.? == error.StaleControl) or !navigation_module.gitContextCurrent(self, &picker, created)) {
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
                login_module.closeCodexLogin(self);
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
                    login_module.closeCodexLogin(self);
                    self.setNotice(.callback_hint, @errorName(err));
                } else if (completion.request.action.codex_login.action == .submit) {
                    self.codex_submitted = false;
                    login_module.revokeCodexInput(self);
                    self.setNotice(.callback_hint, "Callback not accepted; paste again");
                } else self.setNotice(.callback_hint, @errorName(err));
                self.requestDraw();
                continue;
            }
            actionFailure(self, completion.request.action, pending.purpose, err);
            self.publishCurrentNotice();
            if (pending.purpose == .configure and self.secret_mode) self.endSecret();
            self.requestDraw();
            continue;
        }
        completeAsync(self, &pending, &completion);
        self.requestDraw();
    }
}

/// Publish a one-shot UI outcome independently of canonical conversation.
/// On capacity/allocation failure retain an actionable hint instead of losing it.
pub fn publishNotice(self: *Ui, message: []const u8) void {
    if (self.notice.delivery == .fresh and notices_module.appendSafePoint(self)) self.publishCurrentNotice();
    self.appendNotice(.plain, message) catch {
        if (self.notice.delivery != .retry) self.setNotice(.warning, "Display notice unavailable; inspect operation state");
        self.requestDraw();
        return;
    };
    if (self.notice.delivery != .retry) self.setNotice(.quiet, "Ready");
}

pub fn freshWelcome(self: *const Ui) bool {
    return self.welcome_enabled and self.task_epoch == 0 and !self.busy and
        !self.input_history_seeded and !self.history_notice_shown and self.last_terminal == null;
}

pub fn loginReceipt(self: *Ui, login: welcome_view.Login) void {
    if (freshWelcome(self) and self.size.rows >= 7 and self.size.chromeColumns() >= 22) {
        self.welcome_login = login;
        if (self.notice.delivery != .retry) self.setNotice(.quiet, "Ready");
        self.requestDraw();
        return;
    }
    publishNotice(self, switch (login) {
        .saved => |provider| if (provider != null) "Key saved locally. Use /model to select a model." else "Saved locally. Send a message to connect.",
        .connected => "OpenAI Codex connected",
    });
}

pub fn enqueueSucceeded(self: *Ui) void {
    if (self.notice.delivery != .retry) self.setNotice(.quiet, "Ready");
}

fn completeAsync(self: *Ui, pending: *AsyncPending, completion: *remote_action.Completion) void {
    const action = completion.request.action;
    switch (pending.purpose) {
        .submit => {
            const record = if (pending.record) |*value| value else return;
            if (self.remote()) |client| self.remote_epoch = client.snapshot().control_epoch;
            submission_module.acceptRemote(self, action.submit.kind, record, &pending.history_entry);
            if (pending.accepted_review) |review| review.deliver(self);
            if (pending.git_review_generation == null) clearSubmittedEditor(self, pending);
        },
        .enqueue => {
            clearSubmittedEditor(self, pending);
            enqueueSucceeded(self);
        },
        .withdraw => {
            if (completion.value != .withdrawn) return;
            const bytes = completion.value.withdrawn orelse {
                self.setNotice(.warning, Copy.already_taken);
                return;
            };
            completion.value = .none;
            if (self.editor.bytes.items.len == 0) adoptWithdrawn(self, bytes) else {
                self.withdrawn_draft = bytes;
                self.setNotice(.hint, "Message withdrawn. Clear the draft and press Esc to restore it.");
            }
        },
        .change_directory => {
            if (completion.value == .managed) navigation_module.acceptDirectory(self, &completion.value.managed, pending);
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
                if (pending.canceled_preview) |entry| tools_module.interruptedPendingRow(self, entry);
            }
            if (self.permission) |permission| if (permission.epoch == pending.epoch and pending.permission_id == permission.id) self.clearPermission();
            if (pending.purpose == .cancel_clear and self.stop_open and self.stop_instance == pending.stop_instance) {
                self.stop_open = false;
                self.stop_identity = null;
                self.stop_instance +%= 1;
                queue_module.invalidateStop(self);
            }
            if (self.last_terminal) |result| {
                if (pending.ownsWaiting(self.notice)) self.setNotice(.quiet, Ui.terminalNotice(result));
            } else if (pending.purpose == .cancel_clear) {
                publishNotice(self, "Stop requested. Queue cleared. Draft kept.");
            } else if (pending.ownsWaiting(self.notice)) self.setNotice(.hint, tui.canceling_notice);
        },
        .open_stop => if (self.async_stop_intent == pending.ticket) {
            activateStop(self);
            self.setNotice(.confirm_stop, "Confirm stop");
        },
        .release_stop => if (self.async_stop_intent == pending.ticket and self.last_terminal == null) {
            self.setNotice(.quiet, "Stop dismissed");
        },
        .configure => {
            if (self.secret_mode) self.endSecret();
            self.secret_quarantine = false;
            self.display.context = self.connection.current().initial_context;
            loginReceipt(self, .{ .saved = action.configure.provider });
        },
        .logout => login_module.finishLogout(self, action.logout),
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
                if (request.action == .cancel) login_module.closeCodexLogin(self);
                // Submit acceptance is not OAuth success. Wait for the owner.
                self.setNotice(.quiet, "Ready");
            }
        },
        .model => {
            login_module.finishModelSelection(self, pending.inherited);
            clearSubmittedEditor(self, pending);
        },
        .effort => {
            const next = if (completion.value == .effort) completion.value.effort else self.connection.current().reasoning_effort;
            if (next == pending.previous_effort) {
                self.setNotice(.warning, "This model has no other supported thinking level");
                return;
            }
            self.display.setEffort(next);
            self.effort_flash = .{ .level = next, .until_ms = self.clock_ms +| 5000 };
            if (!normalAsyncPending(self) and self.notice.kind == .operation_pending) self.setNotice(.quiet, "Ready");
        },
        .preference, .image, .suggestion_model, .proxy, .proxy_address => {
            self.display.context = self.connection.current().initial_context;
            self.frame_menu.settings = .{};
            const same_menu = self.settings_open and self.settings_menu.generation == pending.settings_generation;
            if (same_menu) switch (pending.purpose) {
                .preference => if (self.settings_value_picker != null) settings_module.backFromSettingsValue(self),
                .image => if (self.settings_model_picker == .image) settings_module.backToSettings(self),
                .suggestion_model => if (self.settings_model_picker == .suggestion) settings_module.backToSettings(self),
                .proxy_address => if (self.proxy_address_open) settings_module.backToProxySubmenu(self, 0),
                else => {},
            };
            publishNotice(self, switch (pending.purpose) {
                .proxy => "Saved proxy models; main route applies in a new session",
                .proxy_address => settings_module.proxyAddressNotice(action.proxy_address.len == 0),
                else => "Settings saved",
            });
        },
        .refresh => {}, // A receipt is not progress: the owner event drives the hint.
    }
}
