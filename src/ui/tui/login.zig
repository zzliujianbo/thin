//! Provider login, model selection and reasoning effort.
const tui = @import("../tui.zig");
const Ui = tui.Ui;
const settings_module = @import("settings.zig");
const core_config = @import("../../core/config.zig");
const corecodex = @import("../../core/codex_login.zig");
const input = @import("../input.zig");
const notices = @import("../notice.zig");
const picker_module = @import("../model_picker.zig");
const provider_picker_module = @import("../provider_picker.zig");
const std = @import("std");

pub fn closeProviderPicker(self: *Ui) void {
    self.provider_open = false;
    self.provider_choices.deinit(self.allocator);
    self.provider_picker.clear(); // Lifetime generation survives close/reopen.
    self.displayed_menu.provider = null;
}
pub fn openLogoutPicker(self: *Ui) void {
    self.closeModelPicker();
    self.closeCommandMenu();
    closeProviderPicker(self);
    const state = self.connection.current();
    if (state.model_providers.len == 0) return self.setNotice(.hint, if (self.connection.display.chinese) "没有已登录的服务商" else "No signed-in providers");
    self.provider_choices = provider_picker_module.Choices.forLogout(self.allocator, state.model_providers) catch
        return self.setNotice(.warning, "Cannot open provider list");
    self.provider_picker.selected = 0;
    if (state.selection_name) |name| {
        const alias = name[0 .. std.mem.findScalar(u8, name, '/') orelse name.len];
        for (self.provider_choices.aliases, 0..) |candidate, index| {
            if (std.mem.eql(u8, alias, candidate)) {
                self.provider_picker.selected = index;
                self.provider_choices.current = index;
            }
        }
    }
    self.provider_open = true;
    self.setNotice(.quiet, "Ready");
}

pub fn finishLogout(self: *Ui, alias: []const u8) void {
    self.welcome_login = null;
    self.display.context = self.connection.current().initial_context;
    var buffer: [96]u8 = undefined;
    self.publishNotice(std.fmt.bufPrint(&buffer, "Signed out of {s}", .{alias}) catch "Signed out");
    self.requestDraw();
}

fn logout(self: *Ui, alias: []const u8) void {
    defer closeProviderPicker(self);
    if (self.connection.async_actions != null) {
        _ = self.beginAsync(.{ .logout = alias }, .logout);
        return;
    }
    self.connection.logout(alias) catch |err| {
        @import("requests.zig").logoutFailure(self, err);
        return;
    };
    finishLogout(self, alias);
}

pub fn openProviderPicker(self: *Ui) void {
    self.closeModelPicker();
    self.closeCommandMenu();
    closeProviderPicker(self);
    const state = self.connection.current();
    self.provider_choices = provider_picker_module.choices(!tui.configured(state) and state.provider == null);
    self.provider_picker.selected = 0;
    for (self.provider_choices.items[0..self.provider_choices.len], 0..) |choice, index| {
        if (choice == .provider and state.provider == choice.provider) {
            self.provider_picker.selected = index;
            if (tui.configured(state)) self.provider_choices.current = index;
        }
    }
    self.provider_open = true;
    self.setNotice(.quiet, "Ready");
}
pub fn revokeCodexInput(self: *Ui) void {
    self.codex_callback.wipe();
    self.codex_paste_allowed = false;
    self.pending_codex_generation = null;
    self.displayed_codex_generation = null;
}

fn beginCodexInput(self: *Ui) void {
    self.revokeResumeChoice();
    revokeCodexInput(self);
    self.codex_submitted = false;
    self.codex_quarantine = false;
    self.parser.secretMode(true);
}

pub fn closeCodexLogin(self: *Ui) void {
    revokeCodexInput(self);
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

pub fn startCodexLogin(self: *Ui) void {
    const baseline = self.connection.current().codex_login.generation;
    if (self.connection.async_actions != null) {
        // Queue admission is not the owner's acceptance: keep the panel
        // closed until the typed RPC completion arrives.
        if (self.beginAsync(.{ .codex_login = .{ .action = .start, .generation = 0 } }, .codex_login) == null) return;
        closeProviderPicker(self);
        beginCodexInput(self);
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
    closeProviderPicker(self);
    beginCodexInput(self);
    self.codex_baseline = baseline;
    self.codex_generation = null;
    self.codex_cancel_waiting = false;
    self.codex_view_hash = 0;
    self.codex_opening = false;
    self.codex_open = true;
    self.setNotice(.quiet, "Ready");
    self.parser.stop_feed = true;
    observeCodexLogin(self);
    self.requestDraw();
}

pub fn cancelCodexLogin(self: *Ui) void {
    revokeCodexInput(self);
    if (self.codex_submitted and self.hasAsync(.codex_login)) {
        self.codex_cancel_waiting = true;
        return;
    }
    if (self.codex_generation) |generation| {
        if (self.connection.current().codex_login.generation != generation) {
            closeCodexLogin(self);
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
        closeCodexLogin(self);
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

pub fn observeCodexLogin(self: *Ui) void {
    if (!self.codex_open and !self.codex_opening) return;
    if (self.codex_opening and self.codex_from_launcher) return;
    if (self.remote()) |client| {
        const snapshot = client.snapshot();
        if (!snapshot.attached or !snapshot.available or snapshot.control_epoch != self.remote_epoch) {
            closeCodexLogin(self);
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
        revokeCodexInput(self);
        self.codex_view_hash = 0;
        return;
    }
    if (self.codex_cancel_waiting and !self.hasAsync(.codex_login)) {
        // Consume the deferred intent exactly once. A rejected admission is
        // not retried on every poll, which would repaint the same warning.
        self.codex_cancel_waiting = false;
        cancelCodexLogin(self);
        return;
    }
    switch (view.status) {
        .idle => closeCodexLogin(self),
        .succeeded => {
            closeCodexLogin(self);
            self.setNotice(.quiet, "Ready");
            self.loginReceipt(.{ .connected = .openai_codex });
            self.requestDraw();
        },
        .canceled => {
            closeCodexLogin(self);
            self.setNotice(.quiet, "Ready");
            self.requestDraw();
        },
        .failed => {
            closeCodexLogin(self);
            self.setNotice(.codex_failure, codexFailureText(view.failure orelse .other));
            self.requestDraw();
        },
        .pending => {
            const hash = std.hash.Wyhash.hash(view.generation, tui.codexAuthorizationUrl(&view));
            if (hash != self.codex_view_hash) {
                revokeCodexInput(self);
                self.codex_view_hash = hash;
                self.requestDraw();
            }
        },
    }
}

pub fn codexKey(self: *Ui, event_: input.Event) void {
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
        cancelCodexLogin(self);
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
            if (self.codex_callback.failed) self.setNotice(.callback_hint, "Invalid callback. Ctrl+U to reset.");
        },
        .backspace, .delete => self.codex_callback.erase(),
        .clear, .kill_start => {
            self.codex_callback.wipe();
            self.setNotice(.quiet, "Ready");
        },
        .enter => {
            // Recheck the live owner at delivery, not just the drawn generation.
            observeCodexLogin(self);
            if (self.displayed_codex_generation != gen or self.parser.pasted or self.frame.len != 0) return;
            const callback = self.codex_callback.value() orelse {
                self.setNotice(.callback_hint, "Paste the callback URL. Ctrl+U to reset.");
                return;
            };
            const action: corecodex.Action = .{ .submit = callback };
            if (self.connection.async_actions != null) {
                if (self.beginAsync(.{ .codex_login = .{ .action = action, .generation = gen } }, .codex_login) == null) return;
            } else self.connection.codexLogin(action, gen) catch {
                revokeCodexInput(self);
                self.setNotice(.callback_hint, "Callback not accepted; paste again");
                self.parser.stop_feed = true;
                return;
            };
            self.codex_submitted = true;
            revokeCodexInput(self);
            self.parser.secretMode(true);
            self.requestDraw();
        },
        else => {},
    }
}

pub fn beginSecret(self: *Ui, provider: ?core_config.providers.Id) void {
    self.revokeResumeChoice();
    self.secret_provider = provider;
    self.login_workspace = null;
    self.secret.wipe();
    self.secret_mode = true;
    self.parser.secretMode(true);
    self.setNotice(.quiet, "Ready");
}
pub fn providerKey(self: *Ui, event_: input.Event) !void {
    if (!settings_module.menuInputAllowed(self, event_, null)) return;
    switch (event_) {
        .escape, .cancel => {
            closeProviderPicker(self);
            self.setNotice(.quiet, "Ready");
        },
        .paste_start => self.provider_picker.generation +%= 1,
        .clear, .kill_start => self.provider_picker.clear(),
        .left => try self.backToCommands(if (self.provider_choices.aliases.len != 0) .logout else .auth),
        .up, .down => self.provider_picker.move(event_ == .down, self.provider_choices.len),
        .enter => {
            if (!self.settingsIdle() or self.frame.len != 0 or self.provider_choices.len == 0 or
                self.displayed_menu.provider != self.provider_picker.generation) return;
            const choice = self.provider_choices.at(@min(self.provider_picker.selected, self.provider_choices.len - 1));
            self.bridge.reset() catch {
                self.setNotice(.warning, if (choice == .logout) "Wait for sync, then retry /logout." else "Wait for sync, then retry /login.");
                return;
            };
            const id: ?core_config.providers.Id = switch (choice) {
                .logout => |alias| return logout(self, alias),
                .current => null,
                .provider => |service| if (service == .openai_codex) return startCodexLogin(self) else service,
            };
            closeProviderPicker(self);
            beginSecret(self, id);
        },
        else => {},
    }
}

pub fn openModelPicker(self: *Ui) void {
    self.closeModelPicker();
    self.model_epoch +%= 1;
    self.model_picker = picker_module.Picker.init(self.allocator);
    const state = self.connection.current();
    self.model_picker.?.allow_custom = state.allow_custom_models;
    self.model_picker.?.provider = state.provider;
    self.setNotice(.quiet, "Ready");
}
pub fn selectModel(self: *Ui, name: []const u8) !void {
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
    finishModelSelection(self, inherited);
}

pub fn finishModelSelection(self: *Ui, inherited: bool) void {
    self.welcome_login = null;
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
    self.setNotice(.plain, if (inherited) "Model selected. Using previous context limit." else "Model selected");
    self.requestDraw();
}
/// Shift+Tab is allowed while the main task runs: the owner queues the
/// selection at the next request boundary, so the UI only lifts the
/// task-idle requirement. Every ownership guard stays exactly as strict as
/// before: poison, secret/paste isolation, overlays, confirmation, approval
/// and exit authority. This is not a relaxed settingsIdle().
fn effortBlocker(self: *const Ui) ?notices.ForegroundNotice {
    if (self.remoteSynchronizing()) return .{ .kind = .syncing, .text = "Synchronizing session; draft kept" };
    if (self.poisoned) return .{ .kind = .warning, .text = "Cleanup unconfirmed: exit and inspect before continuing" };
    if (self.exitAuthorized()) return .{ .kind = .warning, .text = "Session is closing" };
    if (self.permission != null or self.secret_mode or self.secret_quarantine or self.model_picker != null or
        self.provider_open or self.settings_open or self.stop_open or self.codex_open or self.codex_opening or self.commandMenuVisible())
        return .{ .kind = .warning, .text = "Finish the current interaction before changing thinking level." };
    if (self.parser.pasted or self.parser.batch_paste) return .{ .kind = .warning, .text = "Finish pasting, then press Shift+Tab." };
    return null;
}

pub fn cycleEffort(self: *Ui) void {
    if (effortBlocker(self)) |reason| {
        self.setNotice(reason.kind, reason.text);
        return;
    }
    // A running task keeps its bridge, draft, body, tool rows and busy
    // state: resetting them here would interrupt the request that the new
    // selection must not touch.
    if (!self.busy) self.bridge.reset() catch {
        self.setNotice(.warning, "Wait for sync, then change thinking level.");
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

pub fn flashingEffort(self: *const Ui) ?[]const u8 {
    const flash = self.effort_flash orelse return null;
    return if (self.clock_ms < flash.until_ms) flash.level.name() else null;
}

pub fn expireEffortFlash(self: *Ui) void {
    if (self.effort_flash) |pending| {
        if (self.clock_ms >= pending.until_ms) {
            self.effort_flash = null;
            if (!self.resize_waiting) self.requestDraw();
        }
    }
}
pub fn modelKey(self: *Ui, event_: input.Event) !void {
    if (self.normalAsyncPending() and event_ != .escape and event_ != .cancel) return;
    const picker = &self.model_picker.?;
    if (!settings_module.menuInputAllowed(self, event_, settings_module.MenuPasteField.of(&picker.query))) return;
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
                if (self.frame.len != 0 or choices.len == 0 or self.displayed_menu.model_epoch != self.model_epoch or self.displayed_menu.model_generation != picker.generation) return;
                const choice = choices[@min(picker.selected, choices.len - 1)];
                if (choice.disabled) {
                    self.setNotice(.warning, "Cannot select this model. API protocol unknown.");
                    return;
                }
                const name = try picker.selectionName(self.allocator, choice);
                defer self.allocator.free(name);
                if (!picker.modelShown(name)) return;
                selectModel(self, name) catch |err| {
                    if (err != error.AsyncPending) self.setNotice(.warning, self.describeError(err));
                };
            } else picker.move(event_ == .down, choices.len);
        },
        else => {},
    }
}
