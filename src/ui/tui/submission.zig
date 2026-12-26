//! Command dispatch and local or remote task submission.
const tui = @import("../tui.zig");
const Ui = tui.Ui;
const navigation_module = @import("navigation.zig");
const queue_module = @import("queue.zig");
const replay_module = @import("replay.zig");
const requests_module = @import("requests.zig");
const commands_module = @import("../commands.zig");
const jobs_panel = @import("../jobs_panel.zig");
const picker_module = @import("../model_picker.zig");
const r = @import("../../core/runtime.zig");
const records_module = @import("../record.zig");
const session_client = @import("../session_client.zig");
const std = @import("std");
const task = @import("../../core/task.zig");
const AcceptedReview = tui.AcceptedReview;
const Connection = tui.Connection;
const Io = std.Io;
const Record = records_module.Record;
const configured = tui.configured;

/// 提交当前输入并启动后台任务。忙碀或已 poisoned 时拒绝；提交不排队。
pub fn submit(self: *Ui) !void {
    if (self.exitAuthorized()) return;
    if (self.blocksSubmit()) {
        self.setNotice(.operation_pending, "Action pending. Draft kept.");
        return;
    }
    const raw = self.editor.bytes.items;
    const typed = std.mem.trim(u8, raw, " \t\r\n");
    const slash_name = if (self.command_mode) null else commands_module.slashName(raw);
    const slash = slash_name != null;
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
        if (self.editor.paste_lossy or (slash and !commands_module.singleCommandLine(raw))) {
            if (slash and std.mem.eql(u8, slash_name.?, "/cd")) {
                self.setNotice(.warning, requests_module.directoryError(error.InvalidPath)); // Keep the literal path editable.
            } else {
                const lossy = self.editor.paste_lossy;
                if (slash and std.mem.eql(u8, slash_name.?, "/login")) self.wipeEditor(); // May contain a credential.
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
    if (!self.command_mode and commands_module.slashToken(command, "/q")) {
        return @import("quick.zig").submit(self, std.mem.trim(u8, command["/q".len..], " \t"));
    }
    if (!self.command_mode and commands_module.slashToken(command, "/help")) {
        if (!self.settingsIdle()) return self.setNotice(.hint, "Open help when idle");
        return navigation_module.openSearch(self, .help, std.mem.trim(u8, command[5..], " \t"));
    }
    if (!self.command_mode and commands_module.slashToken(command, "/memory")) {
        if (self.permission != null or self.stop_open or self.jobs != null or self.secret_mode or self.secret_quarantine) return;
        self.recordSlash(.memory);
        navigation_module.openDetail(self, .memory);
        return;
    }
    if (!self.command_mode and commands_module.slashToken(command, "/todo")) {
        if (self.permission != null or self.stop_open or self.jobs != null or self.secret_mode or self.secret_quarantine) return;
        const args = std.mem.trim(u8, command["/todo".len..], " \t");
        if (args.len == 0) {
            self.recordSlash(.todo);
            navigation_module.openDetail(self, .todo);
        } else if (!std.mem.eql(u8, args, "clear")) {
            self.setNotice(.hint, "Usage: /todo [clear]");
        } else if (self.busy or self.connection.current().busy) {
            self.setNotice(.hint, "Wait for the task to finish before clearing Todos");
        } else {
            if (self.remote()) |client| {
                if (!navigation_module.applyManage(self, client, .clear_todos)) return;
            } else {
                const clear = self.connection.clear_todos_fn orelse return self.setNotice(.warning, "Todo list unavailable");
                clear(self.connection.context) catch |err| return self.manageFailure(.clear_todos, err);
                self.setNotice(.hint, "Todo list cleared");
            }
            self.recordSlash(.todo);
            self.wipeEditor();
        }
        return;
    }
    const detail: jobs_panel.DetailKind = if (std.mem.startsWith(u8, command, "/usage")) .usage else if (std.mem.startsWith(u8, command, "/agents")) .agents else .jobs;
    const detail_command: []const u8 = switch (detail) {
        .jobs => "/jobs",
        .agents => "/agents",
        .usage => "/usage",
        .memory, .todo => unreachable,
    };
    if (!self.command_mode and std.mem.startsWith(u8, command, detail_command) and
        (command.len == detail_command.len or std.ascii.isWhitespace(command[detail_command.len])))
    {
        if (self.permission != null or self.stop_open or self.jobs != null or self.secret_mode or self.secret_quarantine) return;
        if (!std.mem.eql(u8, std.mem.trim(u8, self.editor.bytes.items, " \t"), detail_command)) {
            self.setNotice(.warning, switch (detail) {
                .usage => "Usage: /usage",
                .memory, .todo => unreachable,
                .jobs => "Usage: /jobs",
                .agents => "Usage: /agents",
            });
            return;
        }
        self.recordSlash(switch (detail) {
            .usage => .usage,
            .memory, .todo => unreachable,
            .jobs => .jobs,
            .agents => .agents,
        });
        navigation_module.openDetail(self, detail);
        return;
    }
    // Handle session commands before steering. enqueueDraft rejects other commands.
    if (!self.command_mode and navigation_module.runManageText(self, command)) return;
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
    const review_arg = commands_module.reviewArguments(command);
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
    if (self.idle_breaks != 0 and command.len != 0 and (!slash or review or commands_module.slashToken(command, "/compact") or commands_module.slashToken(command, "/retry"))) {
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
    if (review_arg) |arg| if (arg.len != 0) return navigation_module.openGitReview(self);
    const model_arg: ?[]const u8 = if (commands_module.modelCommand(command)) std.mem.trim(u8, command["/model".len..], " \t") else null;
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
    const retry = commands_module.slashToken(command, "/retry");
    if (retry or commands_module.slashToken(command, "/compact")) {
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
            _ = try remoteStart(self, client, kind, "");
        } else if (self.connection.current().runtime) |runtime| {
            if (retry and !runtime.canRetry()) {
                self.setNotice(.warning, self.describeError(error.NoRetryAvailable));
                return;
            }
            if (!retry and runtime.messages().len == 0) {
                self.setNotice(.warning, "No conversation to compact yet");
                return;
            }
            startHistoryTask(self, runtime, kind) catch |err| {
                if (err != error.QueueOwnerChanged) return err;
                queue_module.showQueueConflict(self);
            };
        } else {
            rejectUnconfigured(self, self.connection.current());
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
    if (!review and slash) {
        if (std.mem.eql(u8, slash_name.?, "/logout")) {
            if (!std.mem.eql(u8, command, "/logout")) {
                self.wipeEditor();
                self.setNotice(.hint, "Use /logout without arguments");
            } else if (!self.settingsIdle() or self.connection.current().busy) {
                self.setNotice(.warning, "Logout requires an idle session");
            } else {
                self.wipeEditor();
                self.recordSlash(.logout);
                self.openLogoutPicker();
            }
            return;
        }
        const login_name = std.mem.eql(u8, slash_name.?, "/login");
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
                self.setNotice(.warning, "Wait for sync, then retry /login.");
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
    const submitted = if (review) commands_module.review_prompt else if (self.command_mode) command else self.editor.bytes.items;
    if (local_command and !self.settingsIdle()) {
        self.setNotice(.warning, "Commands require an idle session");
        return;
    }
    if (local_command and std.mem.trim(u8, command[1..], " \t\r\n").len == 0) {
        self.setNotice(.warning, "Usage: !command");
        return;
    }
    try submitTask(self, submitted, if (review) .review else if (local_command) .command else .prompt, null, if (review) .review else null);
}

pub fn submitTask(self: *Ui, submitted: []const u8, kind: session_client.TaskKind, git_generation: ?u64, accepted_review: ?AcceptedReview) !void {
    const state = self.connection.current();
    if (self.remote()) |client| {
        if (try remoteStartFrom(self, client, kind, submitted, git_generation, accepted_review)) {
            if (accepted_review) |review| review.deliver(self);
            if (git_generation != null) self.closeResumePicker() else self.wipeEditor();
        }
        return;
    }
    const runtime = state.runtime orelse {
        if (git_generation == null) self.wipeEditor();
        rejectUnconfigured(self, state);
        return;
    };

    startPrompt(self, runtime, submitted, kind) catch |err| {
        if (err != error.QueueOwnerChanged) return err;
        queue_module.showQueueConflict(self);
        self.parser.stop_feed = true;
        return;
    };
    if (accepted_review) |review| review.deliver(self);
    if (git_generation != null) self.closeResumePicker() else self.wipeEditor();
}

/// A rejected action is distinct from the persistent owner setup state.
fn rejectUnconfigured(self: *Ui, state: Connection.State) void {
    const setup = tui.setupHint(state) orelse if (state.settings_notice == null) tui.missingSetupHint(state) else null;
    self.setNotice(.failure, if (setup) |cause| cause.text() else "Session unavailable; operation not run");
    self.notice.rejected_setup = setup;
    self.notice.rejected_owner = if (state.settings_notice) |n| n.event else null;
    self.publishCurrentNotice();
}

// All fallible display/history preparation precedes worker launch. Queued
// prompts pass explicit text and never borrow or clear the current draft.
pub fn startPrompt(self: *Ui, runtime: *r.Runtime, value: []const u8, kind: session_client.TaskKind) !void {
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
    errdefer if (history_entry) |entry| @import("../input_history.zig").History.discard(self.allocator, entry);

    var record = Record{ .kind = .user };
    errdefer record.deinit(self.allocator);
    if (kind != .review) {
        try record.append(self.allocator, prompt);
        try self.reserveRecord();
    }
    self.job = .{ .runtime = runtime, .cancel = self.cancel, .prompt = prompt, .kind = switch (kind) {
        inline else => |k| @field(@TypeOf(self.job.kind), @tagName(k)),
    } };
    queue_module.attachInbox(self, runtime);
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
pub fn startHistoryTask(self: *Ui, runtime: *r.Runtime, kind: session_client.TaskKind) !void {
    std.debug.assert(!kind.takesInput());
    self.bridge.reset() catch {
        self.setNotice(.warning, if (kind == .retry) "Wait for sync, then use /retry." else "Wait for sync, then use /compact.");
        return;
    };
    self.cancel.* = .{};
    if (!self.queueOwnerMatches()) return error.QueueOwnerChanged;
    self.job = .{ .runtime = runtime, .cancel = self.cancel, .prompt = "", .kind = if (kind == .retry) .retry else .compact };
    queue_module.attachInbox(self, runtime);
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
pub fn remoteStart(self: *Ui, client: session_client.Client, kind: session_client.TaskKind, value: []const u8) !bool {
    return remoteStartFrom(self, client, kind, value, null, null);
}

fn remoteStartFrom(self: *Ui, client: session_client.Client, kind: session_client.TaskKind, value: []const u8, git_generation: ?u64, accepted_review: ?AcceptedReview) !bool {
    if (kind.takesInput() and self.displayBackpressured()) {
        self.setNotice(.warning, "Display is catching up; draft kept");
        return false;
    }
    if (!self.queueOwnerMatches()) {
        queue_module.showQueueConflict(self);
        return false;
    }
    const snapshot = client.snapshot();
    if (!snapshot.available or replay_module.remoteSnapshotSynchronizing(self, snapshot)) {
        if (snapshot.attached) self.setNotice(.syncing, "Synchronizing session; draft kept") else self.setNotice(.warning, "Session unavailable; exit and reconnect");
        return false;
    }
    self.bridge.reset() catch {
        self.setNotice(.warning, "Not sent. Wait for the display to catch up, then try again.");
        return false;
    };
    // Prepare display and history ownership before the backend accepts the
    // request so an accepted task cannot lose its visible user row.
    var history_entry: ?[]u8 = null;
    if (kind.takesInput() and kind != .review) history_entry = try self.input_history.prepare(self.allocator, value);
    var history_committed = false;
    defer if (!history_committed) {
        if (history_entry) |entry| @import("../input_history.zig").History.discard(self.allocator, entry);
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
    acceptRemote(self, kind, &record, &history_entry);
    record_moved = true;
    history_committed = true;
    return true;
}

pub fn acceptRemote(self: *Ui, kind: session_client.TaskKind, record: *Record, history_entry: *?[]u8) void {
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
