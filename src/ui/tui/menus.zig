//! Suggestion, slash command and directory menu interaction.
const tui = @import("../tui.zig");
const Ui = tui.Ui;
const login_module = @import("login.zig");
const navigation_module = @import("navigation.zig");
const command_menu_module = @import("../command_menu.zig");
const commands_module = @import("../commands.zig");
const directories = @import("../directory_candidates.zig");
const std = @import("std");
const Connection = tui.Connection;
const DirectoryMenu = commands_module.DirectoryMenu;

pub fn commandSuggestion(value: []const u8) bool {
    const start = commands_module.commandStart(value);
    return commands_module.slashName(start) != null or std.mem.startsWith(u8, start, "!");
}

pub fn suggestionFrame(self: *Ui, state: Connection.State) ?Ui.SuggestionFrame {
    if (state.suggestion.status == .ready and commands_module.commandStart(state.suggestion.text.slice()).len == 0) return null;
    if ((state.suggestion.status != .generating and state.suggestion.status != .ready) or !tui.configured(state) or state.busy or
        !self.settingsIdle() or !self.composerMounted() or self.presentationWaiting() or
        self.jobs_displaced or self.resume_pending != null or self.resume_picker != null or commandMenuVisible(self) or
        self.mode != null or self.active_tool != null or self.draft != null or self.deferred_submit != null or
        self.terminal_notice_pending != null or self.idle_breaks != 0 or self.command_mode or self.editor.bytes.items.len != 0 or
        self.parser.escape_len != 0 or self.parser.utf8_len != 0 or self.size.columns < 9 or self.size.rows < 7) return null;
    if (self.remote()) |client| {
        const snapshot = client.snapshot();
        if (!snapshot.attached or !snapshot.available or snapshot.control_epoch != state.control_epoch or
            !std.meta.eql(snapshot.session_id, state.session_id) or client.buffered()) return null;
    }
    const queue = self.queueSnapshot();
    if (queue.active or queue.confirming or queue.steering != 0 or queue.follow_up != 0 or queue.preview_count != 0) return null;
    // A hidden generation transition cannot release passive resize or
    // displace an actionable hint. The same projection drives drawing.
    if (state.suggestion.status == .generating and (state.background.active_count != 0 or self.idleHint(state).present() or login_module.flashingEffort(self) != null)) return null;
    return .{
        .status = state.suggestion.status,
        .generation = state.suggestion.generation,
        .text_hash = std.hash.Wyhash.hash(0, state.suggestion.text.slice()),
        .epoch = state.control_epoch,
        .session = state.session_id,
        .revision = self.editor_revision,
        .task_epoch = self.task_epoch,
    };
}

pub fn closeModelPicker(self: *Ui) void {
    if (self.model_picker) |*picker| picker.deinit();
    self.model_picker = null;
    self.displayed_menu.model_epoch = null;
    self.displayed_menu.model_generation = null;
}
/// Project the current draft, not how its bytes entered the composer.
pub fn refreshCommandMenu(self: *Ui) void {
    const active = self.settingsIdle() and !self.command_mode and self.jobs == null and self.resume_picker == null and self.model_picker == null and !self.provider_open and !self.settings_open and !self.editor.paste_lossy;
    if (!active) {
        self.command_matches = .{};
        return;
    }
    const found = command_menu_module.suggestions(self.editor.bytes.items, self.editor.cursor, self.parser.pasted);
    // Session management is only executable with a remote adapter; hide it
    // from local foreground mode instead of advertising a dead command.
    var matches = command_menu_module.Matches{};
    if (self.remote() != null) {
        matches = found;
    } else {
        for (found.commands[0..found.len]) |command| {
            if (command_menu_module.sessionOnly(command)) continue;
            matches.commands[matches.len] = command;
            matches.len += 1;
        }
    }
    if (matches.len == 0) {
        self.command_matches = .{};
        return;
    }
    // Compare identities too: /m -> /lg has the same number of candidates.
    if (!std.mem.eql(command_menu_module.Command, self.command_matches.commands[0..self.command_matches.len], matches.commands[0..matches.len])) self.command_menu.changed();
    self.command_matches = matches;
}
pub fn clearDirectoryMenu(self: *Ui) void {
    const menu = self.directory_menu orelse return;
    self.directory_menu = null;
    self.allocator.free(menu.project);
    self.allocator.free(menu.partial);
    directories.free(self.allocator, menu.items);
    self.command_menu.changed();
}

pub fn directoryEditing(self: *const Ui) bool {
    return std.mem.startsWith(u8, self.editor.bytes.items, "/cd ") and self.editor.cursor == self.editor.bytes.items.len and
        !self.editor.paste_lossy and !self.parser.pasted and !self.command_mode and
        self.remote() != null and self.settingsIdle() and self.composerMounted() and !self.jobs_displaced and
        self.resume_pending == null and self.resume_picker == null and !self.presentationWaiting();
}

/// Coalesce typed bytes until drawing or a navigation key. Empty results
/// are cached too: idle redraws never rescan an unchanged directory.
pub fn refreshDirectoryMenu(self: *Ui) !void {
    if (!directoryEditing(self)) {
        // A transient pending operation may hide the popup. Don't turn
        // its completion (or an idle metadata tick) into a disk rescan.
        if (!std.mem.startsWith(u8, self.editor.bytes.items, "/cd ")) clearDirectoryMenu(self);
        return;
    }
    const project = self.connection.current().project_dir orelse return clearDirectoryMenu(self);
    const partial = commands_module.directoryArgument(self.editor.bytes.items);
    if (partial.len >= std.Io.Dir.max_path_bytes) return clearDirectoryMenu(self);
    if (self.directory_menu) |old| {
        if (std.mem.eql(u8, old.project, project) and std.mem.eql(u8, old.partial, partial)) return;
        clearDirectoryMenu(self);
    }
    if (self.directory_oom_revision == self.editor_revision) return;
    loadDirectoryMenu(self, project, partial) catch |err| switch (err) {
        error.OutOfMemory => self.directory_oom_revision = self.editor_revision,
        else => return err,
    };
}

fn loadDirectoryMenu(self: *Ui, project: []const u8, partial: []const u8) !void {
    const a = self.allocator;
    const owned_project = try a.dupe(u8, project);
    errdefer a.free(owned_project);
    const owned_partial = try a.dupe(u8, partial);
    errdefer a.free(owned_partial);
    const items: [][]const u8 = directories.list(a, self.io, project, self.connection.home_dir, partial) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        else => &.{}, // Manual path entry remains available.
    };
    self.directory_menu = .{ .project = owned_project, .partial = owned_partial, .items = items };
    self.command_menu.changed();
    for (items, 0..) |item, i| if (std.mem.eql(u8, partial, item)) {
        self.command_menu.selected = i;
        break;
    };
}

pub fn commandMenuVisible(self: *const Ui) bool {
    const directory = if (self.directory_menu) |menu| menu.items.len != 0 and directoryEditing(self) else false;
    return self.settingsIdle() and !self.command_mode and !self.parser.pasted and !self.editor.paste_lossy and (directory or self.command_matches.len != 0) and self.command_menu.state == .open and self.jobs == null and self.resume_picker == null and self.model_picker == null and !self.provider_open and !self.settings_open;
}
pub fn closeCommandMenu(self: *Ui) void {
    clearDirectoryMenu(self);
    self.command_matches = .{};
    self.command_menu.changed();
    self.displayed_menu.command = null;
}
fn commandChoiceShown(self: *const Ui) bool {
    return !self.parser.batch_paste and commandMenuVisible(self) and self.frame.len == 0 and
        self.displayed_menu.command == self.command_menu.generation;
}
/// Tab only edits the composer, never opens a picker or starts a job. Like
/// menu confirmation, completion may only use a fully shown current choice.
pub fn completeCommandMenu(self: *Ui) !void {
    if (!commandChoiceShown(self)) return;
    const command = self.command_menu.choice(self.command_matches) orelse return;
    const value = command_menu_module.info(command).value;
    if (!std.mem.eql(u8, self.editor.bytes.items, value)) {
        // Prepare before clearing so allocation failure leaves the input intact.
        try self.editor.bytes.ensureTotalCapacity(self.editor.allocator, value.len);
        self.editor.clear();
        self.editor.bytes.appendSliceAssumeCapacity(value);
        self.editor.cursor = value.len;
    }
    closeCommandMenu(self);
    refreshCommandMenu(self);
    self.command_menu.state = .completed;
}

/// A bounded or cached listing can omit a valid literal. On Enter only,
/// probe that spelling (including symlink/.. traversal); uncertainty must
/// not redirect the user's command to a different, similarly named target.
fn preferLiteralDirectory(self: *const Ui, menu: DirectoryMenu) bool {
    const path = menu.partial;
    const home_path = std.mem.eql(u8, path, "~") or std.mem.startsWith(u8, path, "~/");
    const base = if (home_path) self.connection.home_dir orelse return true else menu.project;
    if (!std.fs.path.isAbsolute(base)) return true;
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const target = if (std.fs.path.isAbsolute(path))
        std.fmt.bufPrint(&buf, "{s}/.", .{path}) catch return true
    else
        std.fmt.bufPrint(&buf, "{s}{s}{s}/.", .{ base, if (std.mem.endsWith(u8, base, "/")) "" else "/", if (home_path) std.mem.trimStart(u8, path[1..], "/") else path }) catch return true;
    std.Io.Dir.accessAbsolute(self.io, target, .{ .execute = true }) catch |err| return err != error.FileNotFound;
    return true;
}

pub fn chooseDirectory(self: *Ui, browse: bool) !void {
    const menu = self.directory_menu.?;
    const item = menu.items[self.command_menu.selected];
    // A pasted path is literal until the user explicitly navigates the
    // menu. An existing typed path also wins over a cached similar name.
    if (!browse and !menu.moved) {
        if (self.editor_pasted) return self.submit();
        if (menu.partial.len != 0 and (std.mem.eql(u8, item, menu.partial) or
            std.mem.endsWith(u8, menu.partial, "/") or preferLiteralDirectory(self, menu))) return self.submit();
    }
    if (!commandChoiceShown(self)) return;
    // The selected path is borrowed until manage returns or the channel
    // clones it. On refusal the original partial draft remains editable.
    if (!browse) return navigation_module.changeDirectoryText(self, item);
    // The editor will parse this again: don't let a leading filename
    // space become another command separator. Menu labels stay unchanged.
    const prefix = if (item[0] == ' ') "/cd ./" else "/cd ";
    try self.editor.bytes.ensureTotalCapacity(self.editor.allocator, prefix.len + item.len + 1);
    self.editor.clear();
    self.editor.bytes.appendSliceAssumeCapacity(prefix);
    self.editor.bytes.appendSliceAssumeCapacity(item);
    self.editor.bytes.appendAssumeCapacity('/');
    self.editor.cursor = self.editor.bytes.items.len;
    self.input_history.index = null;
    self.dropHistoryDraft();
    self.editor_revision +%= 1;
    clearDirectoryMenu(self);
    self.directory_browse_revision = self.editor_revision;
}

/// Only a fully acknowledged, current menu may choose an action. Enter
/// submits through the usual guarded command path.
pub fn acceptCommandMenu(self: *Ui) !void {
    if (!commandChoiceShown(self) or (self.editor_pasted and !self.parser.standalone_enter)) return;
    const command = self.command_menu.choice(self.command_matches) orelse return;
    if (command == .rename) return completeCommandMenu(self);
    const item = command_menu_module.info(command);
    self.editor.clear();
    _ = try self.editor.insert(item.value);
    closeCommandMenu(self);
    self.command_matches = command_menu_module.suggestions(self.editor.bytes.items, self.editor.cursor, false);
    self.command_menu.dismiss();
    try self.submit();
}
pub fn backToCommands(self: *Ui, selected: command_menu_module.Command) !void {
    // Prepare before closing the child menu; no stale child-frame authority
    // can confirm the newly opened parent, even if a write is in flight.
    try self.editor.bytes.ensureTotalCapacity(self.editor.allocator, 1);
    closeModelPicker(self);
    self.closeProviderPicker();
    self.closeSettingsMenu();
    self.wipeEditor();
    self.editor.bytes.appendSliceAssumeCapacity("/");
    self.editor.cursor = 1;
    closeCommandMenu(self);
    refreshCommandMenu(self);
    for (self.command_matches.commands[0..self.command_matches.len], 0..) |command, index| {
        if (command == selected) self.command_menu.selected = index;
    }
    self.setNotice(.quiet, "Ready");
}
