//! Project changes, background jobs, Git review and session navigation.
const tui = @import("../tui.zig");
const Ui = tui.Ui;
const notices_module = @import("notices.zig");
const queue_module = @import("queue.zig");
const replay_module = @import("replay.zig");
const requests_module = @import("requests.zig");
const submission_module = @import("submission.zig");
const commands_module = @import("../commands.zig");
const input = @import("../input.zig");
const jobs_panel = @import("../jobs_panel.zig");
const resume_picker_module = @import("../resume_picker.zig");
const session_client = @import("../session_client.zig");
const std = @import("std");
const AsyncPending = tui.AsyncPending;
const AsyncPurpose = tui.AsyncPurpose;
const Connection = tui.Connection;
const Io = std.Io;

/// Session-management commands are parsed before busy/steering handling: they
/// never enter model history, Steering, FollowUp or an inference request.
pub fn runManageText(self: *Ui, command: []const u8) bool {
    const trimmed = std.mem.trim(u8, command, " \t");
    if (trimmed.len == 0 or trimmed[0] != '/') return false;
    const name_end = std.mem.findAny(u8, trimmed, " \t\r\n") orelse trimmed.len;
    const name = trimmed[0..name_end];
    if (std.mem.eql(u8, name, "/cd")) {
        changeDirectoryText(self, null);
        return true;
    }
    if (std.mem.eql(u8, name, "/rename")) {
        self.command_menu.dismiss();
        if (!self.settingsIdle() or self.connection.current().busy) {
            self.setNotice(.hint, if (self.connection.display.chinese) "请等待当前任务完成后重命名" else "Wait for the task to finish before renaming");
            return true;
        }
        const usage = if (self.connection.display.chinese) @as([]const u8, "用法 /rename 新标题（1 至 64 个字符）") else "Usage: /rename title (1-64 characters)";
        const title = @import("../../core/session_metadata.zig").Title.parse(trimmed[name_end..]) catch {
            self.setNotice(.hint, usage);
            return true;
        };
        if (!@import("../text.zig").hasVisibleGlyph(title.text())) {
            self.setNotice(.hint, usage);
            return true;
        }
        const client = self.remote() orelse {
            self.setNotice(.warning, "Session commands need a session connection");
            return true;
        };
        if (applyManage(self, client, .{ .rename = title })) {
            self.recordSlash(.rename);
            self.wipeEditor();
        }
        return true;
    }
    const is_resume = std.mem.eql(u8, name, "/resume");
    const is_new = std.mem.eql(u8, name, "/new");
    if (!is_resume and !is_new) return false;
    const single_line = std.mem.findAny(u8, trimmed, "\x00\r\n") == null;
    const has_args = name_end != trimmed.len;
    const backend = self.remote() orelse {
        self.wipeEditor();
        self.setNotice(.warning, "Session commands need a session connection");
        return true;
    };
    if (!single_line or has_args) {
        self.wipeEditor();
        self.setNotice(.warning, if (!single_line) "Session commands are single-line" else if (is_resume) "Usage: /resume" else "Usage: /new");
    } else {
        self.recordSlash(if (is_resume) .resume_list else .new_session);
        const admitted = if (is_resume) requestResumeList(self, backend) else applyManage(self, backend, .new_session);
        if (admitted and self.editor.bytes.items.len != 0) self.wipeEditor();
    }
    return true;
}

pub fn changeDirectoryText(self: *Ui, selected: ?[]const u8) void {
    if (self.parser.pasted or self.parser.batch_paste or (self.editor_pasted and !self.parser.standalone_enter)) {
        self.setNotice(.pasted_draft, "Finish pasting, then press Enter separately");
        return; // Do not discard a possible paste marker later in this feed.
    }
    // Tab edits the draft, never switches projects via a CR in its read
    // or a second read arriving before the new composer reached the TTY.
    if (self.directory_browse_revision == self.editor_revision) return;
    self.parser.stop_feed = true;
    // Validate raw bytes, not submit's trimmed command or the folded display.
    const raw = self.editor.bytes.items;
    if (self.editor.paste_lossy or !commands_module.directoryTextSafe(raw) or (self.editor_pasted and !std.mem.startsWith(u8, raw, "/cd"))) {
        self.setNotice(.warning, requests_module.directoryError(error.InvalidPath));
        return;
    }
    if (!self.settingsIdle() or !self.composerMounted() or self.resume_pending != null or self.resume_picker != null or
        self.terminal_notice_pending != null or self.mode != null or self.active_tool != null or
        self.presentationWaiting() or self.connection.current().busy)
    {
        self.setNotice(.hint, tui.directory_idle_hint);
        return;
    }
    const command = std.mem.trimStart(u8, raw, " ");
    const path = selected orelse commands_module.directoryArgument(command);
    if (path.len == 0) {
        self.wipeEditor();
        const dir = self.connection.current().project_dir orelse {
            self.setNotice(.warning, "Current project unavailable");
            return;
        };
        self.recordSlash(.cd);
        showDirectory(self, dir);
        return;
    }
    const client = self.remote() orelse {
        self.setNotice(.warning, "Session commands need a session connection");
        return;
    };
    const snapshot = client.snapshot();
    if (snapshot.busy or snapshot.steering != 0 or snapshot.follow_up != 0 or client.buffered() or !self.bridgeEmpty()) {
        self.setNotice(.hint, tui.directory_idle_hint);
        return;
    }
    // Borrow until a synchronous reply or the channel's owned clone. Do
    // not wipe the backing editor first or send the path as conversation.
    self.recordSlash(.cd);
    _ = applyManage(self, client, .{ .change_directory = path });
}

fn showDirectory(self: *Ui, path: []const u8) void {
    if (commands_module.directoryTextSafe(path) and std.mem.indexOfScalar(u8, path, '\\') == null) return self.publishNotice(path);
    // An existing directory (or symlink target) may contain arbitrary
    // filesystem bytes. Preserve them without manufacturing terminal rows.
    var escaped: std.Io.Writer.Allocating = .init(self.allocator);
    defer escaped.deinit();
    for (path) |byte| {
        if (byte >= 0x20 and byte < 0x7f and byte != '\\') {
            escaped.writer.writeByte(byte) catch break;
        } else escaped.writer.print("\\x{x:0>2}", .{byte}) catch break;
    } else return self.publishNotice(escaped.written());
    self.setNotice(.warning, "Out of memory");
}

pub fn acceptDirectory(self: *Ui, outcome: *const session_client.Outcome, pending: ?*const AsyncPending) void {
    if (outcome.switched) {
        self.resetSessionView(self.remote().?.snapshot()) catch return;
    } else if (pending) |request| requests_module.clearSubmittedEditor(self, request) else self.wipeEditor();
    if (outcome.notice) |path| showDirectory(self, path);
    self.requestDraw();
}

pub fn closeJobs(self: *Ui) void {
    if (self.jobs) |*panel| panel.deinit(self.allocator);
    self.jobs = null;
}

pub fn displaceJobs(self: *Ui) void {
    if (self.jobs == null and !self.jobs_displaced) return;
    closeJobs(self);
    self.jobs_displaced = true;
    self.frame_replaces_jobs = false; // An older staged frame cannot release input.
    self.requestDraw();
}

pub fn jobsFailed(self: *Ui, err: anyerror) void {
    closeJobs(self);
    self.setNotice(.warning, self.describeError(err));
}

pub fn jobsContextCurrent(self: *const Ui) bool {
    const panel = if (self.jobs) |*value| value else return false;
    return self.remote() == null or (panel.epoch == self.remote_epoch and resumeContextCurrent(self, panel.epoch, panel.session_id, panel.launcher));
}

pub fn acceptJobs(self: *Ui, outcome: *const session_client.Outcome) void {
    if (!jobsContextCurrent(self)) return closeJobs(self);
    const jobs = outcome.background_jobs orelse return jobsFailed(self, error.BackgroundJobsUnavailable);
    self.jobs.?.load(self.allocator, jobs, self.clock_ms) catch |err| jobsFailed(self, err);
}

const memory_panel = @import("../memory_panel.zig");

fn showMemory(self: *Ui, argument: []const u8) void {
    const state = self.connection.current();
    const doc = memory_panel.details(self.allocator, self.io, state.project_dir, state.recall, argument) catch |err| return jobsFailed(self, err);
    const panel = &self.jobs.?;
    if (panel.wrapped) |old| @import("../markdown.zig").release(self.allocator, old);
    if (panel.document) |old| self.allocator.free(old);
    panel.wrapped = null;
    panel.document = doc;
    panel.top = 0;
    panel.memory_choice = null;
    if (argument.len == 0 or std.mem.eql(u8, argument, "stats")) panel.setMemoryChoice(self.allocator, 0);
    self.requestDraw();
}

fn memoryKey(self: *Ui, event: input.Event) bool {
    const panel = &self.jobs.?;
    if (event == .backspace or event == .left) {
        showMemory(self, "");
        return true;
    }
    const selected = panel.memory_choice orelse return false;
    const count = memory_panel.actions.len;
    const chosen: usize = switch (event) {
        .enter => selected,
        .text => |text| if (!text.pasted and text.value.len == 1 and text.value[0] >= '1' and text.value[0] <= '0' + count) text.value[0] - '1' else return true,
        .up, .down, .page_up, .page_down => {
            const next = switch (event) {
                .up => (selected + count - 1) % count,
                .down => (selected + 1) % count,
                .page_up => 0,
                else => count - 1,
            };
            panel.setMemoryChoice(self.allocator, next);
            self.requestDraw();
            return true;
        },
        else => return true,
    };
    const op = memory_panel.actions[chosen];
    if (std.mem.eql(u8, op, "search")) {
        closeJobs(self);
        _ = self.editor.insert("/memory search ") catch {
            self.setNotice(.warning, "Could not open memory search");
            return true;
        };
        self.editor_revision +%= 1;
        self.requestDraw();
    } else showMemory(self, op);
    self.parser.stop_feed = true;
    return true;
}

pub fn openDetail(self: *Ui, kind: jobs_panel.DetailKind) void {
    self.parser.stop_feed = true;
    self.jobs = .{ .kind = kind };
    if (self.remote()) |client| {
        const snapshot = client.snapshot();
        self.jobs.?.epoch = self.remote_epoch;
        self.jobs.?.session_id = snapshot.session_id;
        if (snapshot.launcher_dir) |dir| self.jobs.?.launcher = self.allocator.dupe(u8, dir) catch |err| return jobsFailed(self, err);
        if (!jobsContextCurrent(self)) return jobsFailed(self, error.StaleControl);
    }
    if (kind == .memory) {
        const text = std.mem.trim(u8, self.editor.bytes.items, " \t");
        showMemory(self, if (commands_module.slashToken(text, "/memory")) std.mem.trim(u8, text["/memory".len..], " \t") else "");
    } else if (kind == .todo) {
        const state = self.connection.current();
        self.jobs.?.loadTodos(self.allocator, &state.todos, self.busy or state.busy) catch |err| return jobsFailed(self, err);
    } else if (kind == .agents) {
        self.jobs.?.loadAgents(self.allocator, self.connection.current().tasks, self.clock_ms) catch |err| return jobsFailed(self, err);
    } else if (kind == .usage) {
        const state = self.connection.current();
        self.jobs.?.document = @import("../usage.zig").details(self.allocator, state.usage_totals, state.quota, self.wallSeconds(), self.display.context, .{
            .embedded_ssh = self.terminal.remote,
            .events = if (self.terminal.remote) @import("../../platform/terminal_remote.zig").widthEvents() else null,
            .reported = self.terminal.physicalSize(),
            .layout = self.size,
        }) catch |err| return jobsFailed(self, err);
    } else if (self.remote()) |client| {
        const action: session_client.Manage = .background_jobs;
        if (self.connection.async_actions != null) {
            const pending = self.beginAsync(.{ .manage = action }, .manage) orelse return closeJobs(self);
            self.jobs.?.ticket = pending.ticket;
        } else {
            var outcome = client.manage(self.allocator, action) catch |err| return jobsFailed(self, err);
            defer outcome.deinit(self.allocator);
            acceptJobs(self, &outcome);
        }
    } else {
        const list = self.connection.background_jobs_fn orelse return jobsFailed(self, error.BackgroundJobsUnavailable);
        const jobs = list(self.connection.context, self.allocator) catch |err| return jobsFailed(self, err);
        defer self.allocator.free(jobs);
        self.jobs.?.load(self.allocator, jobs, self.clock_ms) catch |err| return jobsFailed(self, err);
    }
    if (self.jobs != null) {
        self.wipeEditor();
        self.closeCommandMenu();
    }
}

pub fn jobsKey(self: *Ui, event_: input.Event) void {
    if (self.parser.pasted or self.parser.batch_paste) return;
    if (!jobsContextCurrent(self) or event_ == .escape or event_ == .quit) {
        closeJobs(self);
        self.parser.stop_feed = true;
        return;
    }
    const panel = &self.jobs.?;
    if (panel.kind == .memory and memoryKey(self, event_)) return;
    const lines = if (panel.wrapped) |wrapped| wrapped.lines.len else return;
    switch (event_) {
        .up, .page_up => panel.top -|= if (event_ == .up) 1 else panel.page,
        .down, .page_down => panel.top = @min(lines -| panel.page, panel.top +| if (event_ == .down) @as(usize, 1) else panel.page),
        else => {},
    }
}

pub fn clearResumePending(self: *Ui) void {
    if (self.resume_pending) |pending| {
        if (pending.launcher) |launcher| self.allocator.free(launcher);
    }
    self.resume_pending = null;
}

pub fn closeResumePicker(self: *Ui) void {
    if (self.resume_picker) |*picker| picker.deinit(self.allocator);
    self.resume_picker = null;
    revokeResumeChoice(self);
}

pub fn revokeResumeChoice(self: *Ui) void {
    self.deferred_resume = null;
    self.displayed_resume_generation = null;
    self.frame_resume_generation = null;
    self.frame_resume_running = false;
}

fn resumeOwnsInput(self: *Ui) bool {
    return self.composerMounted() and !self.jobs_displaced and !self.codex_open and !self.codex_opening and !self.codex_quarantine and
        self.resume_pending == null and !self.parser.secret and !self.parser.pasted and !self.parser.batch_paste and
        !self.parser.edits_only and self.parser.drain == null and self.parser.escape_len == 0 and self.parser.utf8_len == 0 and
        !self.exitAuthorized() and !self.remoteSynchronizing() and !self.normalAsyncPending() and !self.hasAsync(.open_stop) and !self.hasAsync(.release_stop);
}

// Called outside finishFrame, after its arena and delivery accounting are released.
pub fn flushDeferredResume(self: *Ui) void {
    const pending = self.deferred_resume orelse return;
    if (self.frame.len != 0) return;
    self.deferred_resume = null;
    const picker = self.resume_picker orelse return;
    if (!resumeOwnsInput(self) or !self.frame_resume_running or self.displayed_resume_generation != pending.generation or
        picker.git != null or picker.generation != pending.generation or picker.selected != pending.index or
        pending.index >= picker.itemCount() or !std.mem.eql(u8, &picker.sessions[picker.source(pending.index)].id, &pending.id)) return;
    resumeKey(self, .enter); // Recheck session, launcher and control epoch on the ordinary confirmation path.
}

fn resumeContextCurrent(self: *const Ui, epoch: u64, session_id: ?[32]u8, launcher: ?[]const u8) bool {
    const client = self.remote() orelse return false;
    const current = client.snapshot();
    if (current.control_epoch != epoch or !std.meta.eql(current.session_id, session_id)) return false;
    if (current.launcher_dir) |dir| return if (launcher) |old| std.mem.eql(u8, dir, old) else false;
    return launcher == null;
}

fn gitProject(self: *const Ui, state: Connection.State, buf: []u8) ?[]const u8 {
    if (state.project_dir) |project| return project;
    if (self.remote() != null) return null;
    return buf[0 .. Io.Dir.cwd().realPath(self.io, buf) catch return null];
}

pub fn gitContextCurrent(self: *const Ui, picker: *const resume_picker_module.Picker, allow_creation: bool) bool {
    const current = self.connection.current();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = gitProject(self, current, &buf) orelse return false;
    if (!std.mem.eql(u8, path, picker.git.?.project)) return false;
    if (allow_creation and current.control_epoch != 0 and current.session_id != null) return true;
    return current.control_epoch == picker.epoch and std.meta.eql(current.session_id, picker.session_id);
}

pub fn openGitReview(self: *Ui) void {
    self.parser.stop_feed = true;
    const state = self.connection.current();
    var cwd_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const project = gitProject(self, state, &cwd_buf) orelse {
        self.setNotice(.warning, "Current project unavailable");
        return;
    };
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    var moved = false;
    defer if (!moved) arena.deinit();
    const a = arena.allocator();
    const path = a.dupe(u8, project) catch {
        self.setNotice(.warning, "Out of memory");
        return;
    };
    const commits = @import("../git_review.zig").load(a, self.io, path) catch |err| {
        self.setNotice(.warning, switch (err) {
            error.OutOfMemory => "Out of memory",
            error.NotGitRepository => "Current project is not a Git repository",
            error.EmptyGitHistory => "No Git commits to review",
            else => "Git history unavailable; check the repository and its history",
        });
        return;
    };
    if (commits.len == 0) {
        self.setNotice(.warning, "No Git commits to review");
        return;
    }
    closeResumePicker(self);
    self.resume_serial +%= 1;
    self.resume_picker = .{ .git = .{ .arena = arena, .project = path, .commits = commits }, .generation = self.resume_serial, .session_id = state.session_id, .epoch = state.control_epoch, .launcher = null };
    moved = true;
    self.recordSlash(.review_git);
    self.wipeEditor();
    self.closeCommandMenu();
    self.setNotice(.quiet, "Ready");
}

pub fn openResumeRequest(self: *Ui, client: session_client.Client) void {
    _ = requestResumeList(self, client);
}

fn requestResumeList(self: *Ui, client: session_client.Client) bool {
    clearResumePending(self);
    const snapshot = client.snapshot();
    const launcher = if (snapshot.launcher_dir) |dir| self.allocator.dupe(u8, dir) catch {
        self.setNotice(.warning, "Out of memory; session list not requested");
        return false;
    } else null;
    self.resume_pending = .{ .epoch = snapshot.control_epoch, .session_id = snapshot.session_id, .launcher = launcher };
    return applyManage(self, client, .saved_sessions);
}

pub fn openSearch(self: *Ui, kind: resume_picker_module.Kind, query: []const u8) !void {
    const state = self.connection.current();
    var picker = resume_picker_module.Picker{ .kind = kind, .session_id = state.session_id, .epoch = state.control_epoch, .launcher = null };
    errdefer picker.deinit(self.allocator);
    if (kind == .history) {
        const entries = self.input_history.entries.items;
        if (entries.len == 0) return self.setNotice(.hint, if (self.connection.display.chinese) "暂无输入历史" else "No input history");
        for (0..entries.len) |index| try picker.add(self.allocator, entries[entries.len - 1 - index]);
    } else {
        if (query.len > picker.query.len or std.mem.findScalar(u8, query, '\t') != null)
            return self.setNotice(.warning, if (self.connection.display.chinese) "请输入不超过 256 字节的单行搜索词" else "Use a single search line up to 256 bytes");
        const commands = @import("../command_menu.zig");
        for (commands.items) |item| {
            if (self.remote() == null and commands.sessionOnly(item.command)) continue;
            var buf: [256]u8 = undefined;
            const gap = if (item.arguments.len != 0) " " else "";
            const spaces = "                                ";
            const used = commands.labelBytes(item.command) - 2;
            try picker.add(self.allocator, try std.fmt.bufPrint(&buf, "{s}{s}{s}{s}{s}", .{ item.value, gap, item.arguments, spaces[0..@max(2, 29 -| used)], commands.description(item, self.connection.display.chinese) }));
        }
        picker.shortcut_start = picker.entries.items.len;
        for (commands.shortcuts) |shortcut| try picker.add(self.allocator, if (self.connection.display.chinese) shortcut[1] else shortcut[0]);
        if (query.len != 0) try picker.filter(self.allocator, .{ .text = .{ .value = query, .pasted = false } }, null);
        self.recordSlash(.help);
        self.wipeEditor();
    }
    self.closeCommandMenu();
    closeResumePicker(self);
    self.resume_serial +%= 1;
    picker.generation = self.resume_serial;
    self.resume_picker = picker;
    self.parser.stop_feed = true;
    self.setNotice(.quiet, "Ready");
    self.requestDraw();
}

pub fn resumeKey(self: *Ui, event_: input.Event) void {
    const picker = &self.resume_picker.?;
    const is_git = picker.git != null;
    // While admission is in flight only its receipt can settle the picker:
    // the first worker's identity can become visible before that receipt.
    if (is_git and self.hasAsync(.submit)) return;
    const current = self.connection.current();
    const valid = if (picker.kind != .sessions)
        std.meta.eql(current.session_id, picker.session_id) and current.control_epoch == picker.epoch
    else if (is_git)
        gitContextCurrent(self, picker, false)
    else
        resumeContextCurrent(self, picker.epoch, picker.session_id, picker.launcher);
    if (!valid) {
        const picker_kind = picker.kind;
        self.parser.stop_feed = true;
        closeResumePicker(self);
        self.setNotice(.warning, if (is_git) "Session context changed; reopen /review git" else if (picker_kind == .sessions) "Session context changed; reopen /resume" else "Session changed. Search closed.");
        return;
    }
    if (!is_git) {
        const settings = @import("settings.zig");
        if (!settings.menuInputAllowed(self, event_, settings.MenuPasteField.of(picker))) {
            if (event_ == .invalid_input and picker.paste_lossy) self.requestDraw();
            return;
        }
    }
    if (!is_git and (event_ == .text or event_ == .backspace or event_ == .clear or event_ == .kill_start)) {
        self.resume_serial +%= 1;
        picker.generation = self.resume_serial;
        picker.filter(self.allocator, event_, current.project_dir) catch {};
        self.requestDraw();
        return;
    }
    if (event_ == .paste_start) {
        self.resume_serial +%= 1;
        picker.generation = self.resume_serial;
        return;
    }
    if (self.parser.pasted or self.parser.batch_paste) return;
    switch (event_) {
        .escape, .left, .cancel => {
            self.parser.stop_feed = true;
            closeResumePicker(self);
        },
        .tab => if (picker.kind == .help and picker.len == 0) {
            picker.selected = if (picker.selected < picker.shortcut_start) picker.shortcut_start else 0;
            self.requestDraw();
        },
        .up, .down => {
            self.resume_serial +%= 1;
            picker.move(event_ == .down);
            picker.generation = self.resume_serial;
        },
        .enter => {
            if (picker.itemCount() == 0 or picker.kind == .help) return;
            if (self.displayed_resume_generation != picker.generation or self.normalAsyncPending()) return;
            if (self.frame.len != 0) {
                // Only a manual Enter on a previously delivered choice may
                // wait for the same running-session list to finish redrawing.
                if (!is_git and self.frame_fresh and self.frame_resume_running and self.frame_resume_generation == picker.generation and
                    self.parser.standalone_enter and resumeOwnsInput(self) and self.deferred_resume == null)
                    self.deferred_resume = .{ .generation = picker.generation, .index = picker.selected, .id = picker.sessions[picker.source(picker.selected)].id };
                return;
            }
            if (picker.kind == .history) {
                const pos = picker.source(picker.selected);
                const selected = picker.entries.items[pos];
                const original = picker.entries.items.len - 1 - pos;
                const history = self.input_history.entries.items;
                if (original >= history.len or !std.mem.eql(u8, selected, history[original])) {
                    closeResumePicker(self);
                    return self.setNotice(.hint, "History changed. Press Ctrl+P again.");
                }
                queue_module.recallInput(self, .{ .index = original, .text = selected }) catch return self.setNotice(.warning, "Could not restore input");
                self.parser.stop_feed = true;
                closeResumePicker(self);
                self.requestDraw();
                return;
            }
            if (picker.git) |list| {
                if (!self.settingsIdle() or self.blocksSubmit() or self.terminal_notice_pending != null) return;
                // Every retry needs a new visible selection, including after a refusal.
                self.resume_serial +%= 1;
                picker.generation = self.resume_serial;
                self.parser.stop_feed = true;
                const prompt = commands_module.gitReviewPrompt(self.allocator, list.commits[picker.selected]) catch |err| {
                    self.setNotice(.warning, self.describeError(err));
                    return;
                };
                defer self.allocator.free(prompt);
                submission_module.submitTask(self, prompt, .review, picker.generation, if (picker.session_id == null) .persist_review_git else null) catch |err| {
                    self.setNotice(.warning, self.describeError(err));
                };
                return;
            }
            // Move the selected project out before freeing the picker rows.
            // applyManage consumes synchronously or clones the request.
            const row = &picker.sessions[picker.source(picker.selected)];
            const target: session_client.ResumeTarget = .{ .id = row.id, .title = row.title, .project = row.project, .unindexed = row.unindexed };
            const project = row.project;
            row.project = null;
            defer if (project) |path| self.allocator.free(path);
            self.parser.stop_feed = true;
            closeResumePicker(self);
            if (self.remote()) |client| _ = applyManage(self, client, .{ .@"resume" = target });
        },
        else => {},
    }
}

pub fn applyManage(self: *Ui, client: session_client.Client, request: session_client.Manage) bool {
    // A successful switch must publish its boundary before the first history
    // event, even if no further display allocation can be made. The reset
    // retains these two capacities; the client supplies the owned caption.
    if (request == .@"resume") self.reserveRecord() catch {
        self.setNotice(.warning, "Out of memory");
        return false;
    };
    if (self.connection.async_actions != null) {
        const purpose: AsyncPurpose = switch (request) {
            .new_session, .@"resume" => .switch_session,
            .change_directory => .change_directory,
            else => .manage,
        };
        const admitted = self.beginAsync(.{ .manage = request }, purpose) != null;
        if (!admitted and request == .saved_sessions) clearResumePending(self);
        return admitted;
    }
    var outcome = client.manage(self.allocator, request) catch |err| {
        if (request == .saved_sessions) clearResumePending(self);
        self.manageFailure(request, err);
        self.requestDraw();
        return false;
    };
    defer outcome.deinit(self.allocator);
    if (request == .change_directory) acceptDirectory(self, &outcome, null) else acceptManage(self, &outcome, request == .@"resume");
    if (request == .saved_sessions) clearResumePending(self);
    return true;
}

pub fn acceptManage(self: *Ui, outcome: *session_client.Outcome, preserve_editor: bool) void {
    if (outcome.saved_sessions) |sessions| {
        if (self.resume_pending) |pending| {
            if (resumeContextCurrent(self, pending.epoch, pending.session_id, pending.launcher)) {
                if (sessions.len == 0) {
                    self.setNotice(.warning, if (self.connection.display.chinese) "没有已保存的会话" else "No saved sessions");
                } else {
                    closeResumePicker(self);
                    self.resume_serial +%= 1;
                    self.resume_picker = .{ .sessions = sessions, .epoch = pending.epoch, .session_id = pending.session_id, .launcher = pending.launcher, .generation = self.resume_serial };
                    self.resume_pending = null;
                    outcome.saved_sessions = null;
                    self.setNotice(.quiet, "Ready");
                }
            }
        }
        clearResumePending(self);
    }
    if (outcome.switched) if (self.remote()) |client| {
        if (preserve_editor) {
            // A recalled entry still belongs to the old owner. Preserve the
            // user's unsent draft behind it, including its paste provenance.
            if (self.input_history.index != null) queue_module.restoreHistoryDraft(self);
            const parked = self.editor;
            const pasted = self.editor_pasted;
            const command_mode = self.command_mode;
            self.editor = .{ .allocator = self.allocator };
            const result = self.resetSessionView(client.snapshot());
            self.editor.deinit();
            self.editor = parked;
            self.editor_pasted = pasted;
            self.command_mode = command_mode;
            result catch return;
        } else self.resetSessionView(client.snapshot()) catch return;
    };
    // Leaving the owner view ends any handled-terminal wait; the result and
    // its notice stay as the last known state instead of a busy display.
    if (self.remote()) |client| if (!client.snapshot().attached and self.remote_terminal_wait) replay_module.releaseRemoteTerminalWait(self);
    if (outcome.notice) |notice| {
        if (outcome.restored and outcome.switched) {
            // Local transcript only. The canonical baseline retains notices,
            // and its history items cannot overtake this switch receipt.
            const index = self.addRecord(.notice, "") catch {
                self.setNotice(.warning, "Display notice unavailable; inspect operation state");
                return;
            };
            self.records.items[index].body = .fromOwnedSlice(notice);
            self.records.items[index].resume_divider = .pending;
            self.history_notice_shown = true;
        } else if (self.connection.display.chinese and std.mem.eql(u8, notice, "Session renamed")) {
            self.allocator.free(notice);
            self.setNotice(.plain, "会话已重命名");
        } else self.adoptNotice(.plain, notice);
        outcome.notice = null;
    }
    if (outcome.switched and outcome.restored) {
        notices_module.showSavedCommands(self);
        if (outcome.empty_history) {
            const message = if (self.connection.display.chinese) "该会话没有可显示的历史消息" else "No saved messages to display.";
            notices_module.appendNotice(self, .plain, message) catch self.setNotice(.plain, message);
        }
    }
    self.requestDraw();
}
