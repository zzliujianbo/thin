//! Input parsing, secret entry, approval choices and keyboard dispatch.
const tui = @import("../tui.zig");
const Ui = tui.Ui;
const login_module = @import("login.zig");
const menus_module = @import("menus.zig");
const navigation_module = @import("navigation.zig");
const notices_module = @import("notices.zig");
const queue_module = @import("queue.zig");
const requests_module = @import("requests.zig");
const command_menu_module = @import("../command_menu.zig");
const frame_renderer = @import("../frame_renderer.zig");
const input = @import("../input.zig");
const r = @import("../../core/runtime.zig");
const std = @import("std");
const ApprovalChoice = frame_renderer.ApprovalChoice;

pub fn wipeEditor(self: *Ui) void {
    menus_module.clearDirectoryMenu(self);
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

pub fn endSecret(self: *Ui) void {
    self.secret_quarantine = self.parser.secret_paste;
    self.secret.wipe();
    self.secret_mode = false;
    self.secret_provider = null;
    self.login_workspace = null;
    self.parser.secretMode(false);
}

const workspace_hint = "Invalid workspace ID. Ctrl+U to reset.";
pub fn secretKey(self: *Ui, event_: input.Event) !void {
    if (self.hasAsync(.configure) and event_ != .escape and event_ != .cancel) return;
    const workspace_input = self.enteringWorkspace();
    switch (event_) {
        .text => |v| {
            self.secret.insert(v.value);
            if (self.secret.failed) self.setNotice(.secret_hint, if (workspace_input) workspace_hint else tui.key_rejected_hint) else if (self.notice.kind == .secret_empty) self.setNotice(.quiet, "Ready");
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
            endSecret(self);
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
            endSecret(self);
            self.setNotice(.quiet, "Setup canceled");
        },
        .enter => {
            if (workspace_input) {
                if (self.secret.failed) return self.setNotice(.secret_hint, workspace_hint);
                self.login_workspace = @import("../../core/providers.zig").BailianWorkspace.parse(self.secret.value() orelse "") catch {
                    self.secret.reject();
                    return self.setNotice(.secret_hint, workspace_hint);
                };
                self.secret.wipe();
                self.parser.secretMode(true);
                self.setNotice(.quiet, "Ready");
                self.requestDraw();
                return;
            }
            const workspace: @import("../../core/providers.zig").BailianWorkspace = self.login_workspace orelse .{};
            const key_bytes = self.secret.value() orelse {
                if (self.secret.failed) self.setNotice(.secret_hint, tui.key_rejected_hint) else self.setNotice(.secret_empty, tui.key_empty_hint);
                return;
            };
            const provider = self.secret_provider;
            if (self.connection.async_actions != null) {
                if (self.beginAsync(.{ .configure = .{ .provider = provider, .key = key_bytes, .workspace = workspace } }, .configure) != null) self.secret.wipe();
                return;
            }
            const saved = if (self.secret_provider) |id| self.connection.configureProviderAt(id, key_bytes, workspace) else self.connection.configure(key_bytes);
            saved catch |err| {
                endSecret(self);
                requests_module.credentialFailure(self, err);
                self.publishCurrentNotice();
                return;
            };
            endSecret(self);
            // A fresh Enter authorizes the completed paste, not its read tail.
            // endSecret still wipes parser scratch and sets stop_feed.
            self.secret_quarantine = false;
            wipeEditor(self);
            self.display.context = self.connection.current().initial_context;
            self.loginReceipt(.{ .saved = provider });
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

pub fn decidePermission(self: *Ui, decision: r.Decision, require_choice_ack: bool) void {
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
pub fn permissionKey(self: *Ui, event_: input.Event) void {
    // Paste may move the current choice to Deny, never decide. Ignore
    // its entire read (including bytes following the closing delimiter).
    if (event_ == .paste_start) return selectPermission(self, .deny);
    if (self.parser.pasted or self.parser.batch_paste) return;
    switch (event_) {
        .text => |value| {
            selectPermission(self, .deny);
            if (!value.pasted) self.setNotice(.approval_hint, "Arrows select · Enter confirms · Esc denies");
        },
        .left, .up => selectPermission(self, .allow_once),
        .right, .down => selectPermission(self, .deny),
        .tab => selectPermission(self, if (self.permission.?.choice == .deny) .allow_once else .deny),
        .enter => decidePermission(self, if (self.permission.?.choice == .allow_once) .allow_once else .deny, true),
        .escape => decidePermission(self, .deny, false),
        // Two is the compact preview's minimum visible page after its hint;
        // conservative overlap prevents skipping lines.
        .page_up => {
            self.permission_scroll -|= @max(1, @min(2, self.size.rows -| 7));
            self.invalidatePermissionFrame();
        },
        .page_down => {
            self.permission_scroll +|= @max(1, @min(2, self.size.rows -| 7));
            self.invalidatePermissionFrame();
        },
        .home => {
            self.permission_scroll = 0;
            self.invalidatePermissionFrame();
        },
        .end => {
            self.permission_scroll = std.math.maxInt(usize);
            self.invalidatePermissionFrame();
        },
        else => {},
    }
}

fn mouse(ctx: *anyopaque, event: input.Mouse) void {
    const self: *Ui = @ptrCast(@alignCast(ctx));
    if (!self.composerMounted() or self.commandMenuVisible() or self.parser.batch_paste) return;
    if (self.scroll.mouse(event, self.size.columns)) {
        self.urgent_draw = true;
        self.requestDraw();
    }
}

fn consumeCpr(ctx: *anyopaque, sequence: []const u8) bool {
    const self: *Ui = @ptrCast(@alignCast(ctx));
    return self.terminal.consumeLateCpr(self.io, sequence);
}

pub fn feedInput(self: *Ui, bytes: []const u8) !void {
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
    try self.parser.feed(bytes, .{ .context = self, .emit_fn = key, .mouse_fn = mouse, .consume_cpr_fn = consumeCpr });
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
pub fn key(ctx: *anyopaque, raw_event: input.Event) !void {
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
        login_module.codexKey(self, event_);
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
        try secretKey(self, event_);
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
    if (self.jobs != null and self.permission == null) return navigation_module.jobsKey(self, event_);
    if (self.jobs_displaced) return;
    if ((event_ == .escape or event_ == .quit) and self.resume_pending != null and self.permission == null and !self.parser.pasted and !self.parser.batch_paste) {
        self.clearResumePending();
        self.parser.stop_feed = true;
        self.setNotice(.quiet, "Ready");
        return;
    }
    if (self.resume_picker != null and self.permission == null and !self.stop_open) return self.resumeKey(menuKeyEvent(self, event_));
    const unowned_paste = self.parser.batch_paste and self.editor.terminal_paste_id != self.parser.paste_id;
    if (event_ == .cancel and (self.busy or self.queueSnapshot().newest_id != null)) {
        if (unowned_paste) return;
        self.openStop();
        return;
    }
    if (self.permission != null) {
        permissionKey(self, event_);
        return;
    }
    if (event_ == .escape and (self.busy or self.queueSnapshot().newest_id != null)) {
        try queue_module.escapeQueue(self);
        return;
    }
    if (self.command_mode and self.settingsIdle() and !self.stop_open and !self.settings_open and !self.provider_open and self.model_picker == null and self.resume_picker == null) {
        if (event_ == .escape or ((event_ == .backspace or event_ == .delete) and self.editor.bytes.items.len == 0)) {
            wipeEditor(self);
            self.setNotice(.quiet, "Ready");
            self.parser.stop_feed = true;
            self.requestDraw();
            return;
        }
    }
    if (self.settings_open and self.permission == null) return self.settingsKey(menuKeyEvent(self, event_));
    if (self.provider_open and self.permission == null) return self.providerKey(menuKeyEvent(self, event_));
    if (self.model_picker != null and self.permission == null) return self.modelKey(menuKeyEvent(self, event_));
    // The opening marker must have reached this particular draft. Includes
    // a modal's terminator-read suffix (whose events need not say pasted).
    if (event_ != .paste_start and unowned_paste) {
        if (self.parser.pasted) self.parser.abandonPaste();
        return;
    }
    self.refreshCommandMenu();
    switch (event_) {
        .enter, .tab, .up, .down, .escape, .quit => try menus_module.refreshDirectoryMenu(self),
        else => {},
    }
    if (event_ == .quit) {
        if (self.commandMenuVisible()) {
            event_ = menuKeyEvent(self, event_);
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
            menus_module.clearDirectoryMenu(self);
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
                if (self.directory_menu != null) return menus_module.chooseDirectory(self, false);
                const chosen = self.command_menu.choice(self.command_matches).?;
                // A literal command (typed or completed from an ACKed choice)
                // keeps the fast input path, not unseen candidate acceptance.
                if (std.mem.eql(u8, self.editor.bytes.items, command_menu_module.info(chosen).value)) {
                    try self.submit();
                } else try menus_module.acceptCommandMenu(self);
                self.refreshCommandMenu();
                return;
            },
            .tab => {
                if (self.directory_menu != null) return menus_module.chooseDirectory(self, true);
                self.editor_revision +%= 1;
                return menus_module.completeCommandMenu(self);
            },
            .page_up, .page_down, .cycle_effort, .toggle_reasoning, .toggle_todos => return,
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
                beginCommandMode(self);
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
            if (accept and menus_module.commandSuggestion(state.suggestion.text.slice())) self.parser.edits_only = true;
            self.input_history.index = null;
            self.dropHistoryDraft();
            self.command_menu.changed();
        },
        .enter => {
            // An empty Enter must not advance the prompt or leave scrollback.
            if (!self.command_mode and std.mem.trim(u8, self.editor.bytes.items, " \t\r\n").len == 0) {
                if (self.editor.bytes.items.len != 0 and !self.editor_pasted and !self.busy) wipeEditor(self);
                return;
            }
            self.scroll.follow();
            try self.submit();
        },
        .follow_up => {
            if (self.busy) try self.enqueueDraft(.follow_up) else try self.submit();
        },
        // Active tasks/queues were handled above; idle modal handlers get
        // first refusal. Ordinary idle Ctrl-C must not erase the composer.
        .cancel => {},
        .quit => unreachable,
        .toggle_todos => if (!self.parser.batch_paste and self.todo_panel.desired() != 0) {
            self.todo_panel.collapsed = !self.todo_panel.collapsed;
        },
        .history_search => if (self.settingsIdle() and !self.parser.batch_paste and self.resume_pending == null) try navigation_module.openSearch(self, .history, ""),
        .toggle_reasoning => self.show_reasoning = !self.show_reasoning,
        .cycle_effort => self.cycleEffort(),
        .escape => {},
        .up, .down => try self.navigateInput(event_ == .down),
        .page_up, .page_down => {
            if (self.task_page_acked and self.staged_band.shown < self.staged_band.total) {
                notices_module.pageTasks(self, event_ == .page_down);
            } else if (self.scroll.move(event_ == .page_down, @max(1, self.scroll.track.height -| 1))) self.requestDraw();
        },
        .backspace => self.editor.backspace(),
        .delete => self.editor.delete(),
        .left, .cursor_left => self.editor.left(),
        .right, .cursor_right => self.editor.right(),
        .word_left => self.editor.wordLeft(),
        .word_right => self.editor.wordRight(),
        .home => self.editor.cursor = 0,
        .end => {
            self.scroll.follow();
            self.editor.cursor = self.editor.bytes.items.len;
        },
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
