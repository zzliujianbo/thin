//! ThinAgent 终端界面（TUI）模块。
//! 职责：维护对话显示记录、把 Markdown 渲染为终端行、处理键盘输入与工具审批，
//! 并通过 bridge 与运行时后台任务（Job）通信。绘制采用“整帧生成 + 分段写出”。
const std = @import("std");
const quick_ui = @import("tui/quick.zig");
const requests_module = @import("tui/requests.zig");
const delivery_module = @import("tui/delivery.zig");
const replay_module = @import("tui/replay.zig");
const navigation_module = @import("tui/navigation.zig");
const tools_module = @import("tui/tools.zig");
const events_module = @import("tui/events.zig");
const menus_module = @import("tui/menus.zig");
const settings_module = @import("tui/settings.zig");
const login_module = @import("tui/login.zig");
const submission_module = @import("tui/submission.zig");
const queue_module = @import("tui/queue.zig");
const keys_module = @import("tui/keys.zig");
const notices_module = @import("tui/notices.zig");
const frames_module = @import("tui/frames.zig");
const draw_module = @import("tui/draw.zig");
const welcome_view = @import("welcome.zig");
const frame_renderer = @import("frame_renderer.zig");
const ApprovalChoice = frame_renderer.ApprovalChoice;
const putStyled = frame_renderer.putStyled;
const putCandidateLine = frame_renderer.putCandidateLine;

const commands_module = @import("commands.zig");
const DirectoryMenu = commands_module.DirectoryMenu;
const review_prompt = commands_module.review_prompt;
const gitReviewPrompt = commands_module.gitReviewPrompt;

const records_module = @import("record.zig");
const canonical_mirror_limit = records_module.canonical_mirror_limit;
const reasoning_tail_rows = records_module.reasoning_tail_rows;
const reasoning_tail_bytes = records_module.reasoning_tail_bytes;
const Kind = records_module.Kind;
const Record = records_module.Record;

const notices = @import("notice.zig");
const Copy = notices.Copy;
const NoticeLevel = notices.NoticeLevel;
const NoticeKind = notices.NoticeKind;
const ForegroundNotice = notices.ForegroundNotice;
const SetupHint = notices.SetupHint;
const selected_login_hint = notices.selected_login_hint;
const SettingsNotice = notices.SettingsNotice;

const r = @import("../core/runtime.zig");
const inbox_module = @import("../core/inbox.zig");
const p = @import("../core/protocol.zig");
const core_config = @import("../core/config.zig");
const task = @import("../core/task.zig");
const interrupt = @import("../platform/interrupt.zig");
const terminal_module = @import("terminal.zig");
const input = @import("input.zig");
const composer_layout = @import("composer_layout.zig");
const picker_module = @import("model_picker.zig");
const provider_picker_module = @import("provider_picker.zig");
const corecodex = @import("../core/codex_login.zig");
const command_menu_module = @import("command_menu.zig");
const directories = @import("directory_candidates.zig");
const resume_picker_module = @import("resume_picker.zig");
const settings_menu_module = @import("settings_menu.zig");
const settings_model_module = @import("settings_model_picker.zig");
const proxy_picker_module = @import("proxy_picker.zig");
const preference = @import("../core/settings.zig");
const settings_value_module = @import("settings_value_picker.zig");
const tool_views_module = @import("tool_views.zig");
const tool_stage = @import("tool_stage.zig");
const text = @import("text.zig");
const markdown = @import("markdown.zig");
const plain_tail = @import("plain_tail.zig");
const tail_frame = @import("tail_frame.zig");
const StreamPrefix = @import("stream_prefix.zig").Prefix;
const theme = @import("theme.zig");
const activity = @import("activity.zig");
const presentation = @import("presentation.zig");
const shared = @import("../presentation.zig");
const bridge_module = @import("bridge.zig");
const session_client = @import("session_client.zig");
const background_status = @import("../core/background_status.zig");
const subagent_status = @import("../core/subagent_status.zig");
const remote_action = @import("remote_action.zig");
const Io = std.Io;

pub const ModelProvider = picker_module.Provider;

/// Ordinary body-repaint cadence. Pending work is coalesced onto this interval,
/// measured from the previous draw's start; input and geometry never wait for it.
const draw_interval_ms: u16 = 8;

/// Idle poll window: input and worker wakeups are fd-driven, so a quiet UI can
/// sleep longer than the animation/draw cadence. Real timer deadlines still cap
/// this wait in `baseWaitMs`.
const idle_poll_ms: u16 = 100;
const escape_expiry_ms: u64 = 150;
pub const disconnect_hint = "Press Ctrl+D again to disconnect. Task will keep running.";
pub const disconnect_short = "Ctrl+D: detach";

/// The running tool band advances one column per delivered animation step.
pub const flow_interval_ms: u64 = 40;
/// The existing busy tint is independent of the braille glyph's motion.
pub const pulse_interval_ms: u16 = 80;

const SubmitOwner = struct { runtime: ?*r.Runtime, session: ?[32]u8, epoch: u64 };

pub const StopIdentity = struct {
    runtime: ?*r.Runtime,
    session: ?[32]u8,
    task_epoch: u64,
    revision: u64,
    busy: bool,
    /// Remote control epoch: takeover makes an open confirmation stale.
    remote_epoch: u64 = 0,
};

pub const tool_window: usize = 3;

pub const key_rejected_hint = "Invalid key input. Ctrl+U to reset.";
pub const key_empty_hint = "Enter the API key, then press Enter.";
const Permission = struct {
    id: u64,
    description: []const u8,
    clipped: bool,
    choice: ApprovalChoice = .allow_once,
    /// Remote control epoch the approval was displayed in; 0 for local.
    epoch: u64 = 0,
};

/// UI-owned callbacks; the application owns the runtime and configuration lifetime.
pub const Connection = struct {
    pub const ModelChoice = settings_model_module.Choice;
    /// The frontend's startup HOME, never its current project or process cwd.
    home_dir: ?[]const u8 = null,
    /// A fresh worker also replays a settings baseline. Only the launcher
    /// knows whether the user actually requested conversation restoration.
    welcome_on_entry: bool = false,
    memory_debug: bool = false,
    suggestion_debug: bool = false,
    quick_fn: ?*const fn (*anyopaque, std.mem.Allocator, @import("../core/quick.zig").Request) anyerror!@import("../core/quick.zig").Reply = null,
    display: @import("display_preferences.zig").Preferences = .{},
    completion_bell: bool = true,
    color_mode: theme.Mode = .dark,
    image_fn: ?*const fn (*anyopaque, ModelChoice) anyerror!void = null,
    suggestion_model_fn: ?*const fn (*anyopaque, ModelChoice) anyerror!void = null,
    preference_fn: ?*const fn (*anyopaque, preference.Key, ?u32) anyerror!void = null,
    /// Exact proxy-model routing toggle: the owner saves the list and
    /// republishes its snapshot. Settings only; no network request here.
    proxy_fn: ?*const fn (*anyopaque, []const u8, bool) anyerror!void = null,
    /// Owner saves (host:port or [IPv6]:port) or clears (empty) the endpoint.
    /// Settings only; the main route changes with the next session.
    proxy_address_fn: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    context: *anyopaque,
    current_fn: *const fn (*anyopaque) State,
    configure_fn: *const fn (*anyopaque, []const u8) anyerror!void,
    /// Owner callbacks; no network calls. Model selection stays local and
    /// idle-only; effort/cycle-effort are the only two operations also issued
    /// while the main task runs, and the owner queues that value for the next
    /// request boundary instead of mutating a live request's configuration.
    select_model_fn: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    logout_fn: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    configure_provider_fn: ?*const fn (*anyopaque, core_config.providers.Id, []const u8, core_config.providers.BailianWorkspace) anyerror!void = null,
    codex_login_fn: ?*const fn (*anyopaque, corecodex.Action, u64) anyerror!void = null,
    set_effort_fn: ?*const fn (*anyopaque, shared.ReasoningEffort) anyerror!void = null,
    /// Explicit owner-side action may adopt newly discovered missing capability
    /// metadata. Redraw snapshots and existing accepted maps remain frozen.
    cycle_effort_fn: ?*const fn (*anyopaque) anyerror!shared.ReasoningEffort = null,
    /// Startup-only borrowed context, consumed before any worker exists.
    initial_history_fn: ?*const fn (*anyopaque) []const p.Message = null,
    /// Explicit metadata refresh and bounded owner polling, separate from LLM jobs.
    refresh_models_fn: ?*const fn (*anyopaque) anyerror!void = null,
    poll_models_fn: ?*const fn (*anyopaque, bool) bool = null,
    clear_todos_fn: ?*const fn (*anyopaque) anyerror!void = null,
    background_jobs_fn: ?*const fn (*anyopaque, std.mem.Allocator) anyerror![]background_status.Job = null,
    peek_background_fn: ?*const fn (*anyopaque) ?background_status.Terminal = null,
    take_background_fn: ?*const fn (*anyopaque, background_status.Id) void = null,
    /// Local foreground task lifecycle. The owner marks its own shared
    /// configuration as owned between begin and the matching joined, so a
    /// request boundary never reads a selection that is still being published.
    /// A remote backend already owns its task; that path never calls these.
    task_begin_fn: ?*const fn (*anyopaque) anyerror!void = null,
    task_joined_fn: ?*const fn (*anyopaque) void = null,
    /// Owner-only, once after joining a successful local prompt (not shutdown).
    prompt_succeeded_fn: ?*const fn (*anyopaque, []const u8) void = null,
    /// Optional remote session adapter (daemon --connect / --attach). When set,
    /// the TUI never dereferences a Runtime: tasks, Inbox, approvals and
    /// checkpoints stay owned by the backend and the UI only submits, ACKs and
    /// renders. Absent keeps the original local foreground ownership path.
    session_client: ?session_client.Client = null,
    /// Optional nonblocking command/completion channel. Queue admission never
    /// authorizes optimistic UI success or bypasses the existing frame ACK.
    async_actions: ?remote_action.Channel = null,

    pub const State = struct {
        runtime: ?*r.Runtime,
        /// Remote session is attachable: submitting plus model/settings UI are
        /// allowed even though `runtime` is null. Two session owners never
        /// coexist for one connection.
        available: bool = false,
        /// Owner-reported task activity of the attached remote session.
        busy: bool = false,
        /// Controller epoch; a change invalidates old approvals and queue sends.
        control_epoch: u64 = 0,
        project_dir: ?[]const u8 = null,
        /// Only an attached view with a verified project and session can use its display ledger.
        command_history: enum { none, read_only, writable } = .none,
        recall: @import("../core/memory_recall.zig").Report = .{},
        usage_totals: @import("../core/session_usage.zig").Totals = .{},
        quota: @import("../core/quota.zig").View = .{},
        /// Immutable app-prepared startup snapshot; no runtime dereference in draw.
        initial_context: ?r.ContextSnapshot = null,
        model: []const u8,
        /// Immutable owner snapshot, valid even without a journal submission.
        session_id: ?[32]u8 = null,
        /// Metadata-only catalog for this endpoint; never a credential catalog.
        models: []const core_config.Model = &.{},
        /// Nonsecret logged-in aliases filter the flat model list. Empty means
        /// no logged-in provider, never "all providers".
        model_providers: []const ModelProvider = &.{},
        model_context_official: []const bool = &.{},
        model_disabled: []const bool = &.{},
        context_official: bool = false,
        metadata_refresh: @import("../core/metadata_refresh.zig").Event = .{},
        selection_name: ?[]const u8 = null,
        provider: ?core_config.providers.Id = null,
        /// Nonsecret configured-status bits; never credential bytes.
        configured_providers: u8 = 0,
        codex_login: corecodex.View = .{},
        allow_custom_models: bool = true,
        context_limit: u32 = 0,
        image_enabled: bool = false,
        image_models: []const core_config.Model = &.{},
        image_model: ?[]const u8 = null,
        suggestion_models: []const core_config.Model = &.{},
        suggestion_model: ?[]const u8 = null,
        background: background_status.View = .{},
        tasks: subagent_status.View = .{},
        todos: @import("../core/todo.zig").List = .{},
        suggestion: @import("../core/suggestion.zig").View = .{},
        /// Owner-published proxy host/port availability; never inferred or guessed.
        proxy_configured: bool = false,
        /// Owner-published bare host (IPv6 without brackets); null means none.
        proxy_address: ?[]const u8 = null,
        proxy_port: u16 = 0,
        /// Exact provider/raw-ID strings routed through that proxy, in order.
        proxy_models: []const []const u8 = &.{},
        global_settings_available: bool = true,
        limits: core_config.Limits = .{},
        /// Immutable configured request option, not inferred from stream time.
        reasoning_effort: shared.ReasoningEffort = .unspecified,
        /// Default preference awaiting an exact capability map; not a wire option.
        pending_default_effort: ?shared.ReasoningEffort = null,
        /// Capability metadata prepared by the owner; zero means unknown.
        effort_levels: shared.activity.EffortSet = .{},
        settings_error: ?anyerror = null,
        settings_notice: ?SettingsNotice = null,
        base_url: []const u8,
        /// 由应用层以原子状态发布；UI 不读日志文件、不持有其写入器。
        log_error: ?anyerror = null,
        checkpoint_error: ?anyerror = null,
        title_error: ?anyerror = null,
    };

    pub fn current(self: Connection) State {
        return self.current_fn(self.context);
    }

    pub fn peekBackground(self: Connection) ?background_status.Terminal {
        const callback = self.peek_background_fn orelse return null;
        return callback(self.context);
    }

    pub fn takeBackground(self: Connection, id: background_status.Id) void {
        const callback = self.take_background_fn orelse return;
        callback(self.context, id);
    }

    pub fn configure(self: Connection, key: []const u8) !void {
        try self.configure_fn(self.context, key);
    }
    pub fn configureProvider(self: Connection, provider: core_config.providers.Id, key: []const u8) !void {
        try self.configureProviderAt(provider, key, .{});
    }
    pub fn configureProviderAt(self: Connection, provider: core_config.providers.Id, key: []const u8, workspace: core_config.providers.BailianWorkspace) !void {
        if (provider != .bailian and workspace.len != 0) return error.InvalidInput;
        const callback = self.configure_provider_fn orelse return error.SelectionUnavailable;
        try callback(self.context, provider, key, workspace);
    }
    pub fn logout(self: Connection, alias: []const u8) !void {
        const callback = self.logout_fn orelse return error.SelectionUnavailable;
        try callback(self.context, alias);
    }
    pub fn codexLogin(self: Connection, action: corecodex.Action, generation: u64) !void {
        const callback = self.codex_login_fn orelse return error.SelectionUnavailable;
        try callback(self.context, action, generation);
    }
    pub fn selectModel(self: Connection, name: []const u8) !void {
        const callback = self.select_model_fn orelse return error.SelectionUnavailable;
        try callback(self.context, name);
    }
    pub fn setEffort(self: Connection, effort: shared.ReasoningEffort) !void {
        const callback = self.set_effort_fn orelse return error.SelectionUnavailable;
        try callback(self.context, effort);
    }
};

pub fn codexAuthorizationUrl(view: *const corecodex.View) []const u8 {
    if (view.url_len > view.url.len) return "";
    const url = view.authorizationUrl();
    return if (corecodex.validAuthorizationUrl(url)) url else "";
}

/// Configured means a local Runtime exists or a remote session is available;
/// never infer it from model text or from the absence of a Runtime alone.
pub fn configured(state: Connection.State) bool {
    return state.runtime != null or state.available;
}

pub fn missingSetupHint(state: Connection.State) SetupHint {
    if (state.model.len != 0) return .login;
    return if (state.model_providers.len == 0) .unconfigured else .model;
}

/// These exact owner-published setup conditions are ongoing states, not
/// completed operations. Other settings notices remain transcript advisories.
pub fn setupHint(state: Connection.State) ?SetupHint {
    if (configured(state)) return null;
    const notice = state.settings_notice orelse return null;
    return switch (notice.kind) {
        .login_required => if (state.model.len == 0 and state.model_providers.len != 0) .select else .login,
        .model_unavailable => if (state.model.len == 0 and state.model_providers.len == 0) .unconfigured else .model,
        else => null,
    };
}

/// Frontend-only launch data, never a session state or transcript record.
pub const SshWelcome = struct { peer: ?[]const u8, project: []const u8 };

/// TUI 入口：打开终端，运行事件循环直到退出，并恢复终端属性。返回进程退出码。
pub fn run(a: std.mem.Allocator, io: Io, connection: Connection, bridge: *bridge_module.Bridge, cancel: *p.Cancellation, owner: @import("../app/cli.zig").WorkerOwner, welcome: ?SshWelcome) !u8 {
    // Snapshot immutable identity BEFORE the loop; never inspect writer Store.
    const session_id = connection.current().session_id;
    if (session_id) |id| for (id) |byte| {
        if (!((byte >= '0' and byte <= '9') or (byte >= 'a' and byte <= 'f'))) return error.InvalidSessionID;
    };
    // Caller initialized the C.UTF-8 width locale before starting application I/O.
    // 打开终端并进入 TUI 模式；终端属性由 terminal 模块保存，退出时恢复。
    var terminal = try terminal_module.Terminal.open();
    // defer 逆序执行：先 ui.deinit（等待 worker 结束），再 terminal.deinit（恢复终端）。
    defer terminal.deinit();
    const entry = terminal.entryPosition(io, .{ .stopped_fn = entryInterrupted });
    const initial_size = terminal.size();
    const origin = if (entry) |value| if (value.row < initial_size.rows and
        value.size.rows == initial_size.rows and value.size.columns == initial_size.columns) value else null else null;
    if (connection.async_actions) |actions| try terminal.setNotification(actions.wake_fd);
    var ui = Ui{ .show_reasoning = connection.display.reasoning, .allocator = a, .io = io, .connection = connection, .bridge = bridge, .cancel = cancel, .terminal = &terminal, .size = initial_size, .entry_origin = origin, .natural_flow = true, .editor = .{ .allocator = a }, .job = .{ .runtime = undefined, .cancel = cancel, .prompt = "" } };
    defer ui.deinit();
    ui.welcome_enabled = connection.welcome_on_entry;
    ui.ssh_entry = welcome != null;
    ui.startup = if (welcome) |ssh| try .initSsh(a, owner, initial_size.columns, ssh) else .init(owner, initial_size.columns);
    if (connection.color_mode == .light) {
        const line = &ui.startup.?;
        theme.applyLight(line.buffer()[0..line.len]);
    }
    ui.observed_refresh = connection.current().metadata_refresh; // Baseline is state, not a new completion.

    // Enter in normal flow without replaying pre-existing terminal history;
    // the composer moves down with output until it reaches the bottom.
    // Remote attach may already own a running task; adopt its epoch before the
    // first frame so a stale approval or queue send cannot cross sessions.
    if (connection.session_client) |client| ui.adoptRemoteSession(client) else {
        notices_module.baselineSuggestionNotice(&ui);
        replay_module.seedLocalInputHistory(&ui);
    }
    notices_module.showSavedCommands(&ui);

    // 事件循环出错时直接返回，资源释放交给上面的 defer。
    const result = ui.loop() catch |err| {
        // ui.deinit joins its worker before terminal.deinit restores attributes.
        return err;
    };

    // Leave the last displayed prompt in native history. Terminal.restore
    // releases the terminal modes and moves the next writer to a fresh line.
    return finishExit(&terminal, result, ui.exitQuota(), interrupt.signal);
}

fn entryInterrupted(_: ?*const anyopaque) bool {
    return interrupt.signal() != 0;
}

fn finishExit(terminal: *terminal_module.Terminal, result: u8, quota: ?@import("../core/quota.zig").View, read_signal: *const fn () u8) !u8 {
    if (!terminal.restore()) return error.TerminalRestoreFailed;
    const signal = read_signal();
    if (signal != 0) return 128 + signal;
    if (result == 0) if (quota) |view| {
        const Signal = struct {
            read: *const fn () u8,

            fn stopped(ctx: ?*const anyopaque) bool {
                const self: *const @This() = @ptrCast(@alignCast(ctx.?));
                return self.read() != 0;
            }
        };
        const guard: Signal = .{ .read = read_signal };
        var buf: [128]u8 = undefined;
        terminal.writeAfterRestoreStopped(@import("usage.zig").exitLine(&buf, view), .{ .context = &guard, .stopped_fn = Signal.stopped }) catch |err| switch (err) {
            error.Canceled => return 128 + read_signal(),
            else => return err,
        };
    };
    const final_signal = read_signal();
    return if (final_signal != 0) 128 + final_signal else result;
}

/// Footer placeholder owned by an admitted-but-unaccepted control request.
/// Only this exact text may be replaced by a later failure/obsolete receipt.
pub const pending_session_notice = "Waiting for session...";
pub const directory_idle_hint = "Changing projects requires an idle session";
pub const canceling_notice = "Canceling...";
pub const canceled_notice = "Task canceled";

/// TUI 的全部状态。只在 UI 线程（run/loop）中访问；后台 Job 只通过 bridge 与之通信。
pub const AsyncPurpose = enum { submit, enqueue, withdraw, manage, switch_session, change_directory, approve, cancel, cancel_clear, open_stop, release_stop, configure, logout, codex_login, model, effort, preference, image, suggestion_model, proxy, proxy_address, refresh };
// Only an accepted submission can bind a launcher review to its first session.
pub const AcceptedReview = enum {
    review,
    persist_review_git,

    pub fn deliver(self: AcceptedReview, ui: *Ui) void {
        switch (self) {
            .review => ui.recordSlash(.review),
            .persist_review_git => notices_module.persistSlash(ui, .review_git), // Already echoed on picker open.
        }
    }
};
pub const AsyncPending = struct {
    ticket: u64,
    purpose: AsyncPurpose,
    waiting_event: ?u64 = null,
    original_editor: []u8,
    editor_revision: u64,
    epoch: u64,
    permission_id: ?u64,
    inherited: bool = false,
    // A generated review owns its picker selection, not the current composer.
    git_review_generation: ?u64 = null,
    accepted_review: ?AcceptedReview = null,
    previous_effort: shared.ReasoningEffort,
    settings_generation: u64,
    stop_instance: u64,
    // Only when an owner terminal beats this control receipt. Never delays
    // settling the task; an obsolete/failed ticket simply frees the caption.
    canceled_preview: ?tool_views_module.Entry = null,
    record: ?Record = null,
    history_entry: ?[]u8 = null,

    pub fn ownsWaiting(self: *const AsyncPending, notice: ForegroundNotice) bool {
        return notice.kind == .waiting and self.waiting_event == notice.event;
    }

    pub fn deinit(self: *AsyncPending, a: std.mem.Allocator) void {
        if (self.canceled_preview) |entry| entry.caption.deinit(a);
        if (self.record) |*record| record.deinit(a);
        if (self.history_entry) |entry| @import("input_history.zig").History.discard(a, entry);
        std.crypto.secureZero(u8, self.original_editor);
        a.free(self.original_editor);
    }
};

pub const FrameRecord = struct {
    record_id: u64,
    generation: u64,
    stream_rows: usize = 0,
    /// A zero-row metadata render staged in an unobscured frame.
    metadata_staged: bool = false,
    output_candidate: bool = false,
    flow_change: bool = false,
    flow_prefix: ?StreamPrefix = null,
    flow_layout_valid: bool = false,
    /// Absolute accepted source end this frame actually displayed for the
    /// record, captured from the pinned render BEFORE `Body.commit`. Zero means
    /// no source was proven visible by this frame.
    visible_source_end: usize = 0,
    /// Candidates captured before commit: coverage of the whole pinned render,
    /// and coverage of the frozen prefix rows that went to native scrollback.
    stream_full_end: usize = 0,
    stream_prefix_end: usize = 0,
    /// This record has no undisplayed row left over after this frame's layout:
    /// every row either went to native scrollback or sits inside the visible
    /// mutable tail. A cropped/overlaid tail is never "complete".
    visible_complete: bool = false,
    /// Index into the frame's mutable tail where this record's tail rows begin,
    /// and how many rows it contributed. Used only to decide `visible_complete`
    /// after the final tail crop is known.
    tail_line_start: usize = 0,
    tail_rows: usize = 0,
    /// Thinking is a rolling window: its proof is "the newest rows are on
    /// screen", not "every retained row exists".
    reasoning: bool = false,
};

/// One admitted live event's display obligation. Created only AFTER the event
/// was successfully applied, so its target is state the UI really owns; nothing
/// here is a prediction. Fences keep the admitted order and are never merged
/// while their proof is outstanding, so an unmet hole can never swallow a later
/// independently shown event.
///
/// `record_id == 0` means the event has no display record of its own (owner
/// state, usage, captions): a complete fresh frame staged after application
/// proves it. A record fence needs that record's rows actually displayed, so a
/// retained mutable window can still be acknowledged without waiting for EOF.
pub const DeliveryFence = struct {
    epoch: u64,
    /// Highest sequence this entry covers (its own sequence, or the last of an
    /// already-enqueued proven run).
    sequence: u64,
    /// Lowest sequence of that run; equals `sequence` for a single event.
    first: u64 = 0,
    record_id: u64 = 0,
    generation: u64 = 0,
    /// Absolute accepted source end that must be visible for this record.
    /// Zero for records without an incremental body (a whole-row obligation).
    target: usize = 0,
    reasoning: bool = false,
    permission_id: ?u64 = null,
    permission_epoch: u64 = 0,
    proven: bool = false,
    /// Its exact interval was already handed to the delivery ACK channel. The
    /// proof is retained (compactly) only to advance the contiguous watermark.
    enqueued: bool = false,
};

/// Bounded per-event fences, one per admitted live sequence and never merged:
/// an unmovable later target must not swallow earlier already-shown proof. The
/// bound is real backpressure, not a discard policy (`displayBackpressured`).
pub const delivery_fence_capacity = 256;

/// What an applied live payload actually advanced. `source` distinguishes a
/// payload that appended new source bytes from one that carried none (an
/// exactly empty text/reasoning delta): an empty increment owns no source
/// obligation, so it must never inherit the current body's accepted end.
const DeliveryReceipt = struct { id: u64, generation: u64, reasoning: bool = false, source: bool = true, permission_id: ?u64 = null, permission_epoch: u64 = 0 };

pub const queue_retry_initial_ms: u64 = 250;
pub const queue_retry_max_ms: u64 = 5_000;

const task_panel = @import("task_panel.zig");
const jobs_panel = @import("jobs_panel.zig");
const TaskWindow = task_panel.TaskWindow;
const TaskBand = task_panel.TaskBand;
const TaskLineBuffer = task_panel.TaskLineBuffer;
const BackgroundWindow = jobs_panel.BackgroundWindow;
const JobsPanel = jobs_panel.JobsPanel;

pub fn taskView(state: Connection.State) task_panel.View {
    return .{ .rows = state.tasks.rows, .available = configured(state) };
}

pub const TerminalNotice = struct { result: r.Terminal, quota: [96]u8 = undefined, quota_len: usize = 0 };

pub const Ui = struct {
    pub const DividerCut = struct { id: u64, end: usize };

    // Text stays with its owner. Only a painted row grants Tab authority.
    pub const SettingsFrame = struct {
        generation: ?u64 = null,
        picker: ?settings_model_module.Fingerprint = null,
        proxy: ?proxy_picker_module.Fingerprint = null,
    };
    const MenuFrame = struct {
        command: ?u64 = null,
        provider: ?u64 = null,
        model_epoch: ?u64 = null,
        model_generation: ?u64 = null,
        settings: SettingsFrame = .{},
    };
    pub const SuggestionFrame = struct {
        status: @import("../core/suggestion.zig").Status,
        generation: u64,
        text_hash: u64,
        epoch: u64,
        session: ?[32]u8,
        revision: u64,
        task_epoch: u64,
    };

    /// 分配显示记录、草稿与帧缓冲的内存分配器。
    allocator: std.mem.Allocator,
    io: Io,
    connection: Connection,
    async_pending: requests_module.Pending = .{},
    async_stop_intent: u64 = 0,
    stop_instance: u64 = 0,
    withdrawn_draft: ?[]u8 = null,
    /// 事件队列与审批应答通道，运行时与 UI 的唯一桥梁。
    bridge: *bridge_module.Bridge,
    /// 取消信号，与后台任务共享。
    cancel: *p.Cancellation,
    terminal: *terminal_module.Terminal,
    title: draw_module.WindowTitle = .{},
    frame_has_title: bool = false,
    pending_title: []const u8 = "",
    pending_bells: usize = 0,
    secret: input.SecretInput = .{},
    secret_mode: bool = false,
    /// After a secret paste, trailing bytes remain quarantined until explicit clear.
    secret_quarantine: bool = false,
    /// 输入框编辑器（UTF-8 字节缓冲）。
    editor: input.Editor,
    editor_revision: u64 = 0,
    recall_generation: u64 = 0,
    observed_suggestion: ?SuggestionFrame = null,
    /// Null while a remote baseline ahead of its ordered cutoff is still withheld.
    suggestion_notice_floor: ?u64 = 0,
    todo_panel: @import("todo_panel.zig").Panel = .{},
    observed_tasks: TaskWindow = .{},
    shown_reports: [subagent_status.archive_limit]u64 = @splat(0),
    shown_report_next: usize = 0,
    task_top: usize = 0,
    task_reserved: usize = 1,
    staged_band: TaskBand = .{},
    staged_editor_revision: u64 = 0,
    task_page_acked: bool = false,
    activity_wait_ms: ?u16 = null,
    resized_task_hash: ?u64 = null,
    frame_suggestion: ?SuggestionFrame = null,
    displayed_suggestion: ?SuggestionFrame = null,
    input_history: @import("input_history.zig").History = .{},
    /// True when this session was seeded from the owner's checkpoint snapshot,
    /// not from display replay. Reset on a session view replacement.
    input_history_seeded: bool = false,
    history_draft: ?input.Editor = null,
    history_draft_pasted: bool = false,
    history_draft_command_mode: bool = false,
    vertical_column: ?usize = null,
    /// 终端输入解析器，处理转义序列与粘贴边界。
    parser: input.Parser = .{},
    editor_pasted: bool = false,
    /// The leading `!` is represented by the composer marker, not editor text.
    command_mode: bool = false,
    model_picker: ?picker_module.Picker = null,
    provider_picker: provider_picker_module.Picker = .{},
    provider_open: bool = false,
    codex_open: bool = false,
    /// Start/cancel was admitted to the async channel but the owner has not
    /// accepted it yet. No panel is displayed until the receipt arrives.
    codex_opening: bool = false,
    codex_from_launcher: bool = false,
    codex_baseline: u64 = 0,
    codex_generation: ?u64 = null,
    codex_cancel_waiting: bool = false,
    codex_submitted: bool = false,
    codex_quarantine: bool = false,
    codex_paste_allowed: bool = false,
    codex_return_visible: bool = false,
    frame_codex_return: bool = false,
    displayed_codex_generation: ?u64 = null,
    codex_callback: input.BoundedSecretInput(corecodex.max_callback_bytes) = .{},
    codex_view_hash: u64 = 0,
    display_open: bool = false,
    settings_open: bool = false,
    settings_model_picker: settings_module.SettingsModelPicker = .none,
    /// Searchable multi-select proxy child. Enter saves one exact model.
    proxy_open: bool = false,
    /// Proxy second level: Address and Models rows.
    proxy_sub_open: bool = false,
    /// Proxy address editor; the submenu stays visible above it.
    proxy_address_open: bool = false,
    settings_value_picker: ?settings_value_module.Picker = null,
    settings_return_selected: usize = 0,
    // Only a completely written frame can publish menu choices.
    frame_menu: MenuFrame = .{},
    displayed_menu: MenuFrame = .{},
    settings_menu: settings_menu_module.Menu = .{},
    /// The active Settings child borrows the editor; the parent draft is not a query.
    settings_draft: ?input.Editor = null,
    provider_choices: provider_picker_module.Choices = .{},
    pending_codex_generation: ?u64 = null,
    secret_provider: ?core_config.providers.Id = null,
    login_workspace: ?core_config.providers.BailianWorkspace = null,
    /// Non-modal slash-command suggestions shown above the composer while the
    /// editor holds a bare command token. Local only; never executes by itself.
    jobs: ?JobsPanel = null,
    jobs_displaced: bool = false,
    frame_replaces_jobs: bool = false,
    jobs_tool_visible: bool = false,
    resume_picker: ?resume_picker_module.Picker = null,
    resume_pending: ?struct { epoch: u64, session_id: ?[32]u8, launcher: ?[]u8 } = null,
    resume_serial: u64 = 0,
    displayed_resume_generation: ?u64 = null,
    frame_resume_generation: ?u64 = null,
    frame_resume_running: bool = false,
    deferred_resume: ?struct { generation: u64, index: usize, id: [32]u8 } = null,
    command_menu: command_menu_module.Menu = .{},
    command_matches: command_menu_module.Matches = .{},
    directory_menu: ?DirectoryMenu = null,
    directory_browse_revision: ?u64 = null,
    directory_oom_revision: ?u64 = null,

    model_epoch: u64 = 0,
    observed_refresh: @import("../core/metadata_refresh.zig").Event = .{},
    last_input_ms: u64 = 0,
    /// Owned display records; viewport limits do not retire source records.
    records: std.ArrayList(Record) = .empty,
    record_index: std.AutoHashMapUnmanaged(u64, usize) = .empty,
    next_record_id: u64 = 1,
    draw_record_visits: if (@import("builtin").is_test) usize else void = if (@import("builtin").is_test) 0 else {},
    /// First record that can still need drawing. Everything before it is
    /// released output or reasoning-only and only contributes the spacing kind.
    live_start: usize = 0,
    live_previous_kind: ?Kind = null,
    live_previous_gap: bool = false,
    quick: ?quick_ui.Live = null,
    /// 正在流式接收的助手正文记录索引；null 表示没有草稿。
    draft: ?usize = null,
    /// 正在流式接收的推理记录索引。
    reasoning: ?usize = null,
    /// 可见推理只占一个临时行，正文或工具接替后不进入滚屏历史。
    /// 不推断或解密供应商未公开的隐藏推理。
    show_reasoning: bool = true,
    /// 当前待审批的请求；null 表示没有审批。
    permission: ?Permission = null,
    /// 最近一次真正写出到屏幕上的审批 id。只有它与 permission 一致时按键才生效，
    /// 避免用户按的键落到未显示的请求上。
    displayed_permission: ?u64 = null,
    /// The choice proven visible by the same complete frame ACK.
    displayed_permission_choice: ?ApprovalChoice = null,
    frame_permission_choice: ?ApprovalChoice = null,
    /// 审批面板的滚动偏移行数。
    permission_scroll: usize = 0,
    /// 后台任务是否正在运行。
    busy: bool = false,
    // The UI owns the only inbox. Never reach through State.runtime to draw it:
    // display fixtures intentionally contain undefined Runtime pointers.
    inbox: r.Inbox = .{},
    attached_runtime: ?*r.Runtime = null,
    queue_owner: ?struct { runtime: *r.Runtime, session: ?[32]u8 } = null,
    task_epoch: u64 = 0,
    queue_revision: u64 = 0,
    /// Bounded retry after a queued task fails to start; not queue state.
    queue_retry_at_ms: u64 = 0,
    queue_retry_delay_ms: u64 = queue_retry_initial_ms,
    stop_open: bool = false,
    stop_danger: bool = false,
    stop_generation: u64 = 0,
    stop_identity: ?StopIdentity = null,
    displayed_stop: ?u64 = null,
    frame_stop: ?u64 = null,
    /// Remote control epoch currently displayed; a change retires old ACK
    /// authority and any queue ownership for the replaced session.
    remote_epoch: u64 = 0,
    // Live delivery is admitted only after application, and proven only by a
    // complete fresh frame. A failed nonblocking enqueue retains the proof.
    delivery_epoch: u64 = 0,
    delivery_admitted: u64 = 0,
    delivery_proven: u64 = 0,
    delivery_acked: u64 = 0,
    delivery_fault: bool = false,
    /// The attached adapter has no ACK channel. Display stays truthful and the
    /// watermark stays pending; this is reported once instead of silently
    /// retiring live content the backend would resend.
    delivery_ack_unsupported: bool = false,
    /// The adapter has no exact-range ACK channel. Selective proof is retained
    /// but can never be handed over; this is reported instead of closing a hole
    /// with a cumulative claim.
    delivery_range_unsupported: bool = false,
    delivery_fences: std.ArrayListUnmanaged(DeliveryFence) = .empty,
    /// Post-application identity of the record the last event advanced.
    delivery_receipt: ?DeliveryReceipt = null,
    frame_delivery_epoch: u64 = 0,
    frame_delivery_sequence: u64 = 0,
    /// This frame wrote the applied session state (body tail, thinking window
    /// or the approval modal). A narrow/hidden frame proves nothing.
    frame_delivery_shown: bool = false,
    frame_delivery_reasoning: bool = false,
    frame_deferred_thinking: bool = false,
    terminal_delivery: ?struct { epoch: u64, sequence: u64 } = null,
    // Provenance of the finished event currently in the bridge (including unsequenced baseline items).
    replayed_terminal: bool = false,
    replay_refused: bool = false,
    remote_observed_busy: bool = false,
    remote_observed_sync: bool = false,
    remote_kind: session_client.TaskKind = .prompt,
    /// Consecutive idle observations used to settle a lost remote terminal.
    remote_idle_ticks: u8 = 0,
    /// A remote terminal was already handled while the owner still reported that
    /// same task busy. The result and its notice stay visible, but the view keeps
    /// the busy composer until ordered owner idle or a new task state event
    /// arrives; a repeated busy snapshot proves neither.
    remote_terminal_wait: bool = false,
    /// Epoch injected with the next display event; copied into the approval so
    /// the decision is bound to the session that displayed it.
    inject_epoch: u64 = 0,
    /// Owned backend notice text; never a dangling borrowed reply buffer.
    notice_owned: ?[]u8 = null,
    // Only displaced, unpublished transcript occurrences enter this view-owned FIFO.
    // Captions cannot borrow notice_owned, a reply, or the next foreground slot.
    deferred_notices: notices.Deferred = .{},

    /// An explicit quit owns exit authority; local tasks are joined first.
    ctrl_d_exit: bool = false,
    disconnect: ?struct { until_ms: u64, task_epoch: u64, staged: bool = false, shown: bool = false } = null,
    // Unlike tail_size (also needed for reflow), this proof expires on every resize.
    exit_composer_shown: bool = false,
    /// 清理未确认（CleanupFailed 等），禁止再次提交，只允许退出并检查。
    poisoned: bool = false,
    /// 是否需要重绘，由事件与按键置位。
    dirty: bool = true,
    /// Ordinary body repaints coalesce on this cadence, measured from the start
    /// of the previous draw. It is a scheduling parameter, not a latency budget.
    last_draw_ms: u64 = 0,
    body_updates: u8 = 0,
    last_body_draw: enum { none, cheap, costly } = .none,
    /// Keyboard input pending an actual fresh draw. Cleared only when that draw
    /// is staged, so input preempts the ordinary cadence without ever cutting an
    /// already-started frame or a pending geometry/resize turn.
    urgent_draw: bool = false,
    /// Genuine input/content, unlike an animation pulse.
    display_changed: bool = true,
    /// Geometry is unproven: inhibit animation and staging until real input or
    /// content calls requestDraw. There is no timer and no automatic repair.
    resize_waiting: bool = false,
    /// UI接收状态：用于计时/忙碌标记，不显示常驻mode文字。
    mode: ?r.State = null,
    /// A compaction notice is currently waiting for its result.
    compaction_active: bool = false,
    compaction_status_id: ?u64 = null,
    /// 仅必要的错误、设置和隔离提示使用临时hint。
    notice: ForegroundNotice = .{},
    /// 切换思考档位后的短暂确认：在输入框百分比位置显示新档位，5 秒后自动恢复。
    effort_flash: ?struct { level: shared.ReasoningEffort, until_ms: u64 } = null,
    /// Actual-state advisory publication receipts, never draw receipts. Null
    /// means the fault is clear, so a cleared fault that recurs is reported
    /// again. Settings advisories instead carry producer occurrence IDs.
    settings_error_seen: ?anyerror = null,
    log_error_seen: ?anyerror = null,
    checkpoint_error_seen: ?anyerror = null,
    title_error_seen: ?anyerror = null,
    // Client advisories and owner settings have independent sequence spaces.
    settings_notice_seen: [2]?u64 = .{ null, null },
    /// A local foreground task was announced to the owner and its joined
    /// release is still owed. Exactly one release follows one begin.
    task_owned: bool = false,
    /// Foreground terminal detail that could not be published yet. Retried at
    /// the same idle safe point; only a proven append clears it.
    terminal_notice_pending: ?TerminalNotice = null,
    /// UI receipt clock and bounded statistics; never read worker-owned timing.
    clock_ms: u64 = 0,
    /// Local wait for the first output of a live request.
    response_wait_started_ms: ?u64 = null,
    /// Frame-counted phase for the one fast animation slot: the running tool
    /// band (40ms) or the streaming model label (TPS-driven interval). A late
    /// frame advances once, never by the elapsed number of steps.
    fast_step: u64 = 0,
    fast_next_ms: u64 = 0,
    display: shared.State = .{},
    active_tool: ?struct { id: u64, tool_number: u64, caption: presentation.Caption, started_ms: u64, display_key: ?p.ToolDisplayKey = null } = null,
    applying_history: bool = false,
    /// This view published the restored-conversation transcript banner. Its
    /// paired restore outcome / owner advisory stays suppressed even if
    /// the banner is evicted; ownership resets with the rest of the view.
    history_notice_shown: bool = false,
    /// Mutable display-only tool rows; never released as immutable transcript.
    tool_views: tool_views_module.Views = .{},
    // The live tool window owns its records until rollover or replacement.
    stage_ids: [tool_window]u64 = undefined,
    stage_reports: tool_stage.Reports = .{},
    stage_highlight: ?struct { id: u64, detail: tool_stage.Highlight } = null,
    stage_len: usize = 0,
    /// Shared canonical FIFO remains the fallback for restored/legacy events.
    tool_calls: shared.tools.Queue = .{},
    /// 上一次终态用于失败详情和cleanup安全检查，不显示统计栏。
    last_terminal: ?r.Terminal = null,
    /// 后台任务描述与结果；只在 submit 中赋值。
    job: task.Job,
    /// 后台 worker 的 future；非 null 表示任务已启动，complete 时 await。
    future: ?Io.Future(void) = null,
    /// 当前任务的提示词副本，由 Ui 持有到任务结束。
    prompt: ?[]const u8 = null,
    startup: ?StartupLine = null,
    // Transient welcome rows never become a transcript or an input-history row.
    welcome_enabled: bool = false,
    ssh_entry: bool = false,
    welcome_login: ?welcome_view.Login = null,
    frame_welcome_rows: usize = 0,
    tail_welcome_rows: usize = 0,
    /// 待写出帧所在的 arena，帧全部写完后释放。
    frame_arena: ?std.heap.ArenaAllocator = null,
    frame_spare: ?std.heap.ArenaAllocator = null,
    frame_cacheable: bool = false,
    frame_records: []FrameRecord = &.{},
    /// Independent bounded copies, never borrowed Record.lines. Only complete
    /// writes publish the candidate as a reusable acknowledged tail snapshot.
    frame_tail_snapshot: ?tail_frame.Snapshot = null,
    tail_snapshot: ?tail_frame.Snapshot = null,
    frame_native_tail: bool = false,
    tail_native: bool = false,
    menu_history: ?tail_frame.MenuHistory = null,
    frame_menu_history: ?tail_frame.MenuHistory = null,
    frame_sparse: bool = false,
    /// Display requests, not messages. Only a complete frame consumes them.
    idle_breaks: u16 = 0,
    frame_idle_breaks: u16 = 0,
    frame_idle_prefix_end: usize = 0,
    /// A notice published after an idle Enter must not be hidden by that
    /// Enter's later (possibly already staged) compact-composer ACK.
    idle_notice_barrier: bool = false,
    compact_composer: bool = false,
    compact_hint_hash: u64 = 0,
    /// Last fully ACKed footer hint. Idle release may compact only while the
    /// currently visible hint is still that ACKed one.
    tail_hint_hash: u64 = 0,
    frame_hint_hash: u64 = 0,
    // Before idle Enter releases native rows, ACK a frame without transient
    // confirmation; the flash must never become prompt history.
    tail_effort_hint: bool = false,
    frame_effort_hint: bool = false,
    /// A normal Enter behind display-only breaks waits for their ACK, never
    /// until the next task completes. Move the editor (no allocation) so typing
    /// in the following read batch belongs to the next draft, not this submit.
    deferred_submit: ?struct { editor: input.Editor, pasted: bool, command_mode: bool, owner: SubmitOwner } = null,
    /// 待输出的完整帧；可能分多次 write，由 frame_offset 记录进度。
    frame: []const u8 = "",
    frame_offset: usize = 0,
    /// 该帧绘制时展示的审批 id；写完后才成为 displayed_permission。
    frame_permission: ?u64 = null,
    frame_height: usize = 0,
    frame_cursor_rows_up: usize = 0,
    frame_composer_rows: usize = 1,
    frame_task_rows: usize = 0,
    frame_activity_extra: usize = 0,
    frame_size: terminal_module.Size = .{ .columns = 0, .rows = 0 },
    /// Rows borrowed from ACKed transcript rows for an overlay in this frame.
    frame_borrow_rows: usize = 0,
    /// Temporary menu/editor footprint above the ordinary one-row projection.
    /// Staged and published only with the matching coordinate proof.
    frame_menu_extra: usize = 0,
    tail_menu_extra: usize = 0,
    frame_expand_editor: bool = false,
    frame_fresh: bool = false,
    /// Requeue a real update interrupted before ACK; never requeue a pure pulse.
    frame_changed: bool = false,
    frame_clear_end: usize = 0,
    frame_divider: ?DividerCut = null,
    /// A resize may interrupt even an escape sequence in the reclaim prefix.
    resize_rescue: []const u8 = "",
    tail_height: usize = 0,
    /// True only while the ACKed tail is proven to end at the physical bottom.
    /// Promoted by a fresh complete frame whose footprint fills the screen and
    /// dropped by any resize or abandoned tail. Delete-line/erase optimizations
    /// below the owned footprint require it; a floating tail uses row rewrites.
    tail_bottom: bool = false,
    /// Natural layout owns an ACKed footprint relative to the cursor, even
    /// before its end has reached the physical bottom.
    natural_flow: bool = false,
    tail_relative: bool = false,
    frame_relative: bool = false,
    tail_end_floor: usize = 0,
    frame_end_floor: usize = 0,
    /// Staged proof for `tail_bottom`; promoted only by finishFrame's ACK.
    frame_bottom: bool = false,
    /// Published only by a complete ACK, relative to the tail's bottom row.
    tail_cursor_rows_up: usize = 0,
    tail_composer_rows: usize = 1,
    /// Published with the rest of the tail geometry only after a fresh ACK.
    tail_task_rows: usize = 0,
    tail_activity_extra: usize = 0,
    tail_size: terminal_module.Size = .{ .columns = 0, .rows = 0 },
    abandon_tail: bool = false,
    /// Unwrapped suffix that can be replaced relative to the cursor once.
    /// Carries no snapshot, absolute position or input acknowledgement.
    resize_rows: usize = 0,
    resize_widths: [@import("../core/display_limits.zig").max_terminal_rows]u16 = undefined,
    /// 最近一次读取的终端尺寸。
    size: terminal_module.Size = .{ .columns = 0, .rows = 0 },
    /// Valid only until the first output byte or any geometry change.
    entry_origin: ?terminal_module.Entry = null,

    // Native startup rows above the first frame: never records, popup loans
    // or delivery ACKs. After the first byte, finish the same sequence even
    // if resize discards the following frame.
    const StartupLine = struct {
        const begin = "\r\n" ++ theme.reset ++ "\x1b[K" ++ theme.muted;
        const longest = "Mode: foreground";
        owner: @import("../app/cli.zig").WorkerOwner,
        ssh: ?struct { plain: []u8, buffer: []u8 } = null,
        bytes: [longest.len * (begin.len + 1) + theme.reset.len]u8 = undefined,
        len: usize = 0,
        sent: usize = 0,
        rows: usize = 0,
        // Byte progress survives reflow; evidence that this line borders the
        // live tail does not. A later anchor must never recreate that evidence.
        adjacent: bool = true,
        frame_leaves_line: bool = false,

        fn init(owner: @import("../app/cli.zig").WorkerOwner, columns: usize) StartupLine {
            var line: StartupLine = .{ .owner = owner };
            line.fit(columns);
            return line;
        }

        fn mode(line: *const StartupLine) []const u8 {
            return if (line.owner == .daemon) "Mode: daemon" else longest;
        }

        fn initSsh(a: std.mem.Allocator, owner: @import("../app/cli.zig").WorkerOwner, columns: usize, welcome: SshWelcome) !StartupLine {
            var line: StartupLine = .{ .owner = owner };
            var source: Io.Writer.Allocating = .init(a);
            defer source.deinit();
            try source.writer.print("Connected to Thin via SSH\nClient IP: {s}\nProject: ", .{welcome.peer orelse "unknown"});
            if (directories.textSafe(welcome.project) and std.mem.findScalar(u8, welcome.project, '\\') == null) {
                try source.writer.writeAll(welcome.project);
            } else for (welcome.project) |b| {
                if (b >= 0x20 and b < 0x7f and b != '\\') try source.writer.writeByte(b) else try source.writer.print("\\x{x:0>2}", .{b});
            }
            try source.writer.print("\n{s}", .{line.mode()});
            const plain = try source.toOwnedSlice();
            errdefer a.free(plain);
            // Worst case: one row per ASCII cell; a non-ASCII byte in a glyph
            // too wide for a row can take four escaped cells. Refit cannot fail.
            var worst = plain.len;
            for (plain) |b| if (b >= 0x80) {
                worst += 3;
            };
            line.ssh = .{ .plain = plain, .buffer = try a.alloc(u8, worst * (begin.len + 1) + theme.reset.len) };
            line.fit(columns);
            return line;
        }

        pub fn releaseWelcome(line: *StartupLine, a: std.mem.Allocator) void {
            if (line.ssh) |ssh| {
                a.free(ssh.buffer);
                a.free(ssh.plain);
                line.ssh = null;
            }
        }

        pub fn buffer(line: *StartupLine) []u8 {
            return if (line.ssh) |ssh| ssh.buffer else &line.bytes;
        }

        pub fn fit(line: *StartupLine, columns: usize) void {
            std.debug.assert(line.sent == 0);
            var out = Io.Writer.fixed(line.buffer());
            const width = @max(1, columns -| 1);
            var rows = std.mem.splitScalar(u8, if (line.ssh) |ssh| ssh.plain else line.mode(), '\n');
            line.rows = 0;
            while (rows.next()) |row| {
                line.beginRow(&out);
                var used: usize = 0;
                var i: usize = 0;
                while (i < row.len) {
                    const glyph = text.nextCluster(row, i, used);
                    if (glyph.width <= width) {
                        line.appendCells(&out, &used, width, row[i..glyph.end], glyph.width);
                    } else {
                        // Preserve even a glyph that cannot fit on a whole row.
                        const hex = "0123456789abcdef";
                        for (row[i..glyph.end]) |b| {
                            if (b < 0x80) line.appendCells(&out, &used, width, &.{b}, 1) else for ([4]u8{ '\\', 'x', hex[b >> 4], hex[b & 15] }) |digit|
                                line.appendCells(&out, &used, width, &.{digit}, 1);
                        }
                    }
                    i = glyph.end;
                }
            }
            out.writeAll(theme.reset) catch unreachable;
            line.len = out.end;
        }

        fn beginRow(line: *StartupLine, out: *Io.Writer) void {
            out.writeAll(begin) catch unreachable;
            line.rows += 1;
        }

        fn appendCells(line: *StartupLine, out: *Io.Writer, used: *usize, width: usize, bytes: []const u8, cells: usize) void {
            if (used.* + cells > width) {
                line.beginRow(out);
                used.* = 0;
            }
            out.writeAll(bytes) catch unreachable;
            used.* += cells;
        }

        pub fn flush(line: *StartupLine, sink: anytype) !bool {
            if (line.sent < line.len) line.sent += try sink.write(line.buffer()[line.sent..line.len]);
            return line.sent == line.len;
        }

        // Ctrl-D before any frame: only finish a native sequence already on
        // the wire. Its suffix is immutable across resize; it owns no frame ACK.
        pub fn drainStarted(line: *StartupLine, io: Io, sink: anytype) !void {
            if (line.sent == 0 or line.sent == line.len) return;
            const start = Io.Clock.awake.now(io);
            for (0..128) |_| {
                if (interrupt.signal() != 0 or start.untilNow(io, .awake).toMilliseconds() >= 200) return;
                if (try line.flush(sink)) return;
                try sink.wait(true, 2);
            }
        }
    };

    /// 释放 Ui 持有的全部资源。顺序很重要：先关 bridge 并取消任务，再等待 worker 结束，否则 worker 可能仍在访问 Ui 字段。
    fn deinit(self: *Ui) void {
        quick_ui.reset(self);
        // Remote sessions: release this view/control only. Never send a task
        // cancel from teardown; the backend keeps running and saves state.
        if (self.connection.session_client) |client| client.detach();
        // 关闭 bridge 并发出取消，让后台任务尽快退出。
        self.bridge.close();
        self.cancel.cancel();
        // 必须等待 worker 结束，否则它可能仍在访问 Ui 的字段。
        if (self.future) |*future| future.await(self.io);
        self.endTaskOwnership();
        self.detachInbox();
        self.inbox.deinit();
        if (self.prompt) |prompt| self.allocator.free(prompt);
        self.clearPermission();
        self.clearActiveTool();
        self.clearToolCaptions();
        self.tool_calls.deinit(self.allocator);
        self.tool_views.deinit(self.allocator);
        if (self.startup) |*line| line.releaseWelcome(self.allocator);
        self.observed_tasks.release(self.allocator);
        self.discardFrameRecords(self.frame_records);
        self.frame_records = &.{};
        if (self.frame_arena) |*arena| arena.deinit();
        if (self.frame_spare) |*arena| arena.deinit();
        if (self.frame_tail_snapshot) |*snapshot| snapshot.deinit();
        if (self.tail_snapshot) |*snapshot| snapshot.deinit();
        if (self.menu_history) |*history| history.deinit();
        if (self.frame_menu_history) |*history| history.deinit();
        for (self.records.items) |*record| record.deinit(self.allocator);
        self.records.deinit(self.allocator);
        self.stage_reports.clear(self.allocator);
        self.record_index.deinit(self.allocator);
        self.delivery_fences.deinit(self.allocator);
        self.closeProviderPicker();
        self.codex_callback.deinit();
        self.secret.deinit();
        self.closeModelPicker();
        self.closeJobs();
        self.closeResumePicker();
        self.clearResumePending();
        self.parser.secretMode(false);
        self.wipeEditor();
        self.editor.deinit();
        self.discardDeferredSubmit();
        self.input_history.deinit(self.allocator);
        settings_module.dropSettingsDraft(self);
        if (self.notice_owned) |owned| self.allocator.free(owned);
        self.deferred_notices.clear(self.allocator);
        for (self.async_pending.items()) |*pending| pending.deinit(self.allocator);
        self.discardWithdrawn();
    }

    pub fn discardWithdrawn(self: *Ui) void {
        if (self.withdrawn_draft) |bytes| {
            std.crypto.secureZero(u8, bytes);
            self.allocator.free(bytes);
            self.withdrawn_draft = null;
        }
    }

    // ---- Remote session adapter -------------------------------------------------
    // Local foreground ownership stays exactly as before. When Connection carries
    // a session_client, tasks/Inbox/approvals belong to the backend: the UI
    // submits, acknowledges and renders, and never dereferences a Runtime.

    pub fn remote(self: *const Ui) ?session_client.Client {
        return self.connection.session_client;
    }

    pub const manageFailure = requests_module.manageFailure;
    const actionFailure = requests_module.actionFailure;
    pub const describeError = requests_module.describeError;
    pub const hasAsync = requests_module.hasAsync;
    pub const presentationWaiting = requests_module.presentationWaiting;
    pub const normalAsyncPending = requests_module.normalAsyncPending;
    pub const blocksSubmit = requests_module.blocksSubmit;
    const asyncFailureKind = requests_module.asyncFailureKind;
    pub const beginAsync = requests_module.beginAsync;
    const adoptEditorOwned = requests_module.adoptEditorOwned;
    pub const activateStop = requests_module.activateStop;
    const pumpAsync = requests_module.pumpAsync;
    pub const publishNotice = requests_module.publishNotice;
    pub const loginReceipt = requests_module.loginReceipt;

    /// Cosmetic staging only; task snapshots never classify committed events.
    pub fn commandKind(self: *const Ui) bool {
        if (self.applying_history) return false;
        if (self.remote() != null) return self.remote_kind == .command;
        return self.job.kind == .command;
    }

    pub fn taskKind(self: *const Ui) session_client.TaskKind {
        return if (self.remote() != null) self.remote_kind else switch (self.job.kind) {
            inline else => |kind| @field(session_client.TaskKind, @tagName(kind)),
        };
    }

    /// Queue state for rendering and the open/enter stop confirmation. Remote
    /// counts come from the owner snapshot; local counts from the UI-owned Inbox.
    pub fn queueSnapshot(self: *Ui) inbox_module.Snapshot {
        const client = self.remote() orelse return self.inbox.snapshot();
        const snapshot = client.snapshot();
        var mirror = inbox_module.Snapshot{
            .revision = snapshot.queue_revision,
            .steering = snapshot.steering,
            .follow_up = snapshot.follow_up,
            .newest_id = snapshot.newest_id,
            .newest_bytes = snapshot.newest_bytes,
            .confirming = self.stop_open,
            .active = snapshot.busy,
            .epoch = snapshot.control_epoch,
        };
        const shown = @min(snapshot.previews.len, @min(mirror.previews.len, session_client.max_previews));
        for (snapshot.previews[0..shown], 0..) |preview, index| {
            var entry = &mirror.previews[index];
            entry.id = preview.id;
            entry.kind = preview.kind;
            var n = @min(entry.bytes.len, preview.text.len);
            while (n < preview.text.len and n > 0 and preview.text[n] & 0xc0 == 0x80) n -= 1;
            @memcpy(entry.bytes[0..n], preview.text[0..n]);
            entry.len = n;
            mirror.preview_count += 1;
        }
        return mirror;
    }

    /// Startup attach: adopt the owner epoch and any already-running task.
    fn adoptRemoteSession(self: *Ui, client: session_client.Client) void {
        const snapshot = client.snapshot();
        self.remote_epoch = snapshot.control_epoch;
        self.remote_observed_busy = snapshot.busy;
        self.remote_kind = snapshot.task_kind;
        notices_module.baselineSuggestionNotice(self);
        self.seedRemoteInputHistory(snapshot);
        if (snapshot.busy) {
            self.welcome_enabled = false;
            self.busy = true;
            self.mode = snapshot.mode orelse .calling_model;
            self.setNotice(.quiet, "Attached; task is running");
        } else if (snapshot.attached) {
            self.setNotice(.quiet, "Ready");
        }
    }

    /// Apply an owned remote event directly while its payload is alive. Only
    /// the terminal uses the Bridge completion path.
    fn pumpRemote(self: *Ui) !void {
        // A first submit, quick question or login can create the worker.
        if (self.remote_epoch == 0 and self.quick != null and self.quick.?.ticket != null) return;
        // Adopt that first epoch from the accepted receipt, not an earlier poll.
        // A switch receipt owns adoption and the current draft; two different
        // workers can publish the same epoch. Don't poll the candidate early.
        if (self.hasAsync(.submit) or self.hasAsync(.switch_session) or self.hasAsync(.change_directory) or (self.codex_opening and self.codex_from_launcher)) return;
        const client = self.remote() orelse return;
        var snapshot = client.snapshot();
        if (snapshot.control_epoch != self.remote_epoch) {
            try self.resetSessionView(snapshot);
            notices_module.showSavedCommands(self);
            snapshot = client.snapshot();
        }
        self.retryDeliveryAck();
        if (self.terminal_delivery != null) return;
        if (self.bridgeEmpty()) {
            const delivered = replay_module.pollRemote(client, self.allocator) catch |err| blk: {
                self.setNotice(.warning, self.describeError(err));
                self.requestDraw();
                break :blk null;
            };
            if (delivered) |value| {
                var item = value;
                defer item.deinit();
                self.inject_epoch = item.epoch;
                self.adoptReplayHistory(&item);
                if (self.replay_refused and (item.history_replay or item.history_display_reset)) return;
                if (item.event == .finished and !item.event.finished.archived_summary) {
                    const host = self.bridge.host();
                    host.emit_fn(host.context, item.event, self.cancel) catch |err| {
                        self.setNotice(.warning, "Display update missed. Reconnect to sync.");
                        self.requestDraw();
                        return err;
                    };
                    self.replayed_terminal = item.history_replay or item.terminal_predates_watch;
                    if (item.delivery_sequence != 0) self.terminal_delivery = .{ .epoch = item.delivery_epoch, .sequence = item.delivery_sequence };
                } else {
                    // A receipt from an unrelated local event must never name
                    // this live event's record.
                    self.delivery_receipt = null;
                    if (item.history_replay) {
                        try self.applyHistoryItem(&item);
                    } else try self.applyNumberedEvent(item.event, item.display_truncated, item.canonical_complete, item.tool_ordinal);
                    // 0 means "single raw event"; a coalesced item keeps the full
                    // first..last interval so no interior raw sequence is lost.
                    const first = if (item.delivery_first_sequence == 0)
                        item.delivery_sequence
                    else
                        item.delivery_first_sequence;
                    delivery_module.admitDeliverySpan(self, item.delivery_epoch, first, item.delivery_sequence);
                }
            }
        }
        // A snapshot can already say idle while its earlier live events are
        // still queued. Do not count those pending events as idle samples.
        const current = client.snapshot();
        if (current.busy or (!client.buffered() and self.bridgeEmpty())) {
            // A legacy history page can end without a saved terminal.
            if (!current.busy and !self.busy and self.bridge.terminal == null and current.available and current.control_epoch == self.remote_epoch)
                events_module.resolveAnswer(self, .final);
            self.adoptRemoteActivity(current);
        }
    }

    const admitDelivery = delivery_module.admitDelivery;
    const pushDeliveryFence = delivery_module.pushDeliveryFence;
    pub const unenqueuedFenceCount = delivery_module.unenqueuedFenceCount;
    pub const retryDeliveryAck = delivery_module.retryDeliveryAck;
    pub const toolsPending = delivery_module.toolsPending;
    pub const displayBackpressured = delivery_module.displayBackpressured;

    /// Drain at most the existing per-tick event budget. The first poll may
    /// fetch one page; subsequent polls only consume buffered items.
    fn pumpDisplay(self: *Ui) !void {
        self.retryDeliveryAck();
        if (self.terminal_notice_pending != null) return;
        for (0..64) |index| {
            // A remote terminal must settle before this batch polls the item that
            // follows it: finished(task 1) plus state/text(task 2) can share one
            // read, and the next task must not be closed as task 1's residue.
            if (self.remote() != null) {
                try self.finishReadyTask();
                if (self.terminal_notice_pending != null) break;
                if (self.terminal_delivery) |delivery| {
                    if (self.bridge.terminal != null) break;
                    self.terminal_delivery = null;
                    // A terminal event has no record of its own: its result rows
                    // are proven by the next complete frame, not by leftovers.
                    self.delivery_receipt = null;
                    self.admitDelivery(delivery.epoch, delivery.sequence);
                    self.requestDraw();
                }
            }
            if (self.displayBackpressured()) {
                // Uncover the stream; only its ordinary fresh-frame proof can
                // release this pressure. Do not poll past the admission bound.
                if (self.jobs != null) navigation_module.displaceJobs(self);
                break;
            }
            if (index == 0 or (if (self.remote()) |client| client.buffered() else false))
                try self.pumpRemote();
            if (self.bridge.pop()) |value| {
                var item = value;
                defer item.deinit();
                try self.event(item);
            } else if (self.remote()) |client| {
                // Direct remote events still consume budget.
                if (!client.buffered()) break;
            } else break;
        }
    }

    const seedRemoteInputHistory = replay_module.seedRemoteInputHistory;
    const applyHistoryItem = replay_module.applyHistoryItem;
    const adoptReplayHistory = replay_module.adoptReplayHistory;
    pub const bridgeEmpty = replay_module.bridgeEmpty;
    pub const remoteSynchronizing = replay_module.remoteSynchronizing;
    const adoptRemoteActivity = replay_module.adoptRemoteActivity;
    pub const resetSessionView = replay_module.resetSessionView;

    fn replaceNoticeStorage(self: *Ui, value: []u8) void {
        if (self.notice_owned) |old| {
            self.retireNotice(); // Its caption might borrow old until this point.
            self.allocator.free(old);
        }
        self.notice_owned = value;
    }

    pub fn adoptNotice(self: *Ui, kind: NoticeKind, value: []u8) void {
        self.replaceNoticeStorage(value);
        self.setNotice(kind, value);
    }

    pub const closeJobs = navigation_module.closeJobs;
    pub const clearResumePending = navigation_module.clearResumePending;
    pub const closeResumePicker = navigation_module.closeResumePicker;
    pub const revokeResumeChoice = navigation_module.revokeResumeChoice;
    const flushDeferredResume = navigation_module.flushDeferredResume;
    const openResumeRequest = navigation_module.openResumeRequest;
    pub const resumeKey = navigation_module.resumeKey;
    const applyManage = navigation_module.applyManage;
    pub const acceptManage = navigation_module.acceptManage;

    /// A user decision, explicit revocation, or terminal retires this exact request.
    pub fn settlePermissionDelivery(self: *Ui, id: u64, epoch: u64) void {
        for (self.delivery_fences.items) |*fence| {
            if (fence.permission_epoch == epoch and fence.permission_id == id) fence.proven = true;
        }
    }

    pub fn invalidatePermissionFrame(self: *Ui) void {
        self.displayed_permission = null;
        self.displayed_permission_choice = null;
        self.frame_permission = null;
        self.frame_permission_choice = null;
    }

    /// 释放当前审批的描述并清空审批状态（包括已显示的审批 id/choice）。
    pub fn clearPermission(self: *Ui) void {
        if (self.permission) |permission| {
            // An approval can disappear between reads, even halfway through its
            // opening marker. Never deliver its continuation to the composer.
            if (!self.parser.secret) self.parser.abandonPaste();
            self.allocator.free(permission.description);
        }
        self.permission = null;
        self.invalidatePermissionFrame();
    }

    pub fn add(self: *Ui, kind: Kind, data: []const u8) !usize {
        return self.addRecord(kind, data);
    }

    fn retiresToolStage(self: *const Ui, kind: Kind) bool {
        return switch (kind) {
            .command_input => true,
            .user, .quick, .notice => !self.busy and !self.applying_history,
            else => false,
        };
    }

    pub fn addRecord(self: *Ui, kind: Kind, data: []const u8) !usize {
        // Prepare every fallible part before publishing an id.
        // A failed body allocation owns no display row.
        try self.reserveRecord();
        var prepared = Record{ .kind = kind };
        errdefer prepared.deinit(self.allocator);
        if (kind == .reasoning) try prepared.attachTail(self.allocator, @max(1, self.size.columns -| 1));
        try prepared.append(self.allocator, data);

        // Replayed steering can arrive after an idle snapshot. Preserve
        // the reports before publishing a row that retires the live calls.
        if (self.retiresToolStage(kind)) self.retainPhaseReports();
        self.records.appendAssumeCapacity(prepared);
        const index = self.records.items.len - 1;
        self.registerRecord(index) catch |err| {
            // Still unpublished: do not retarget fences or remove id zero.
            _ = self.records.pop();
            return err;
        };
        if (kind.localTranscript()) {
            self.compact_composer = false;
            if (self.idle_breaks != 0 or self.frame_idle_breaks != 0) self.idle_notice_barrier = true;
        }
        self.requestDraw();
        // Publishing can retire the tool window preceding this record.
        return self.records.items.len - 1;
    }

    pub fn removeRecord(self: *Ui, index: usize) void {
        // A record that is intentionally replaced never keeps an unprovable
        // identity: its fences stay ordered but wait for a fresh frame of the
        // replacement instead of fabricating stale/ABA proof.
        delivery_module.retargetDeliveryFences(self, self.records.items[index].id);
        self.forgetRecord(index);
        var removed = self.records.orderedRemove(index);
        removed.deinit(self.allocator);
        if (self.draft) |i| self.draft = if (i == index) null else if (i > index) i - 1 else i;
        if (self.reasoning) |i| self.reasoning = if (i == index) null else if (i > index) i - 1 else i;
        if (index < self.live_start) self.resetRecordScan();
    }

    pub fn discardReasoning(self: *Ui) void {
        self.removeRecord(self.reasoning orelse return);
    }

    pub const clearActiveTool = tools_module.clearActiveTool;
    pub const clearToolCaptions = tools_module.clearToolCaptions;
    pub const captureToolCaptions = tools_module.captureToolCaptions;
    pub const executionCaption = tools_module.executionCaption;
    pub const clearToolStage = tools_module.clearToolStage;

    /// The final answer is still a reversible draft. Insert the reports
    /// ahead of it so a paged answer or history replay emits them just once.
    pub fn retainPhaseReports(self: *Ui) void {
        if (self.stage_reports.rows.items.len == 0) return;
        self.reserveRecord() catch return;
        const index = self.draft orelse self.records.items.len;
        self.records.insertAssumeCapacity(index, .{
            .kind = .phase_reports,
            .saved_reports = self.stage_reports.takeRows(self.allocator),
        });
        if (index < self.live_start) self.resetRecordScan();
        for (self.records.items[index + 1 ..], index + 1..) |record, shifted|
            self.record_index.getPtr(record.id).?.* = shifted;
        if (self.draft) |*i| i.* += 1;
        if (self.reasoning) |*i| if (i.* >= index) {
            i.* += 1;
        };
        self.registerRecord(index) catch unreachable; // reserveRecord covered both containers.
        self.requestDraw();
    }

    pub const stageCount = tools_module.stageCount;
    pub const toolCompleted = tools_module.toolCompleted;
    pub const localCommandOutput = tools_module.localCommandOutput;
    const pendingCommand = tools_module.pendingCommand;
    pub const waitingCommand = tools_module.waitingCommand;

    /// Each producer assignment starts a new occurrence even if its text is
    /// unchanged. Observing/drawing an occurrence never renews its receipt.
    pub fn setNotice(self: *Ui, kind: NoticeKind, message: []const u8) void {
        self.retireNotice();
        self.notice = .{ .kind = kind, .text = message, .event = self.notice.event +% 1 };
    }

    fn retireNotice(self: *Ui) void {
        if (self.notice.kind.surface() == .transcript and self.notice.delivery != .published) {
            if (notices_module.appendSafePoint(self)) self.publishCurrentNotice();
            if (self.notice.delivery != .published) self.deferred_notices.push(self.allocator, self.notice) catch {
                // No allocation is required to remember the gap. Do not let later
                // notices pass it; report it once after the retained prefix.
                self.deferred_notices.gap = true;
            };
        }
        self.notice = .{ .event = self.notice.event };
    }

    pub fn persistentNotice(self: *Ui) bool {
        return self.notice.kind.surface() == .hint and switch (self.notice.kind) {
            .confirm_stop => self.stop_open,
            .queue_conflict => !self.queueOwnerMatches(),
            .settings_title => self.settings_open and self.settings_value_picker != null,
            .settings_hint => self.settings_open and (self.settings_value_picker != null or self.proxy_address_open),
            .pasted_draft => self.editor_pasted,
            .secret_hint, .secret_empty => self.secret_mode,
            .callback_hint => self.codex_open,
            .approval_hint => self.permission != null,
            else => true,
        };
    }

    pub fn hint(self: *Ui, a: std.mem.Allocator, state: Connection.State) ![]const u8 {
        const persistent = self.persistentNotice();
        const zh = self.connection.display.chinese;
        if (self.secret_quarantine) return if (zh) "Esc 关闭" else "Esc closes";
        if (self.secret_mode) return if (persistent) self.notice.text else "";
        if (!self.stop_open) {
            if (self.permission) |permission| {
                if (permission.clipped) return if (zh) "预览不完整，只能按 Esc 拒绝" else Copy.clipped_approval;
                if (self.notice.kind == .approval_hint) return self.notice.text;
                if (self.size.rows >= 12 and zh) return "方向键选择 · Enter 确认 · Esc 拒绝";
                if (self.size.rows >= 12) return if (self.size.chromeColumns() >= 63)
                    "Approval required · Arrows select · Enter confirms · Esc denies"
                else
                    "Enter confirms · Esc denies";
            }
        }
        if (self.settings_open) {
            if (settings_module.settingsPasteField(self)) |field| if (field.lossy.*) return settings_module.invalid_menu_paste_hint;
            if (self.proxy_address_open and !settings_module.addressFits(self, self.size.chromeColumns())) return Copy.widen_address;
            if (self.settings_value_picker) |picker| {
                const title = settingsValueTitle(picker.key);
                if (persistent and self.notice.kind != .settings_title) return std.fmt.allocPrint(a, "{s}: {s}", .{ title, self.notice.text });
                return title;
            }
            return if (persistent) self.notice.text else "";
        }
        if (self.provider_open) {
            if (persistent) return self.notice.text;
            return if (self.provider_choices.aliases.len != 0) (if (self.connection.display.chinese) "Enter 移除本地凭据，Esc 取消" else "Enter removes the local credential. Esc cancels.") else "";
        }
        if (self.jobs != null and self.permission == null and !self.stop_open) return "";
        if (self.model_picker) |*picker| {
            if (picker.query.paste_lossy) return settings_module.invalid_menu_paste_hint;
            if (persistent) return self.notice.text;
            if (state.model_providers.len == 0) {
                const setup = setupHint(state) orelse missingSetupHint(state);
                if (zh) return if (setup == .login) "使用 /login 登录当前服务商" else "先用 /login 登录，再用 /model 选择模型";
                return if (setup == .login) selected_login_hint else "Use /login first, then /model.";
            }
            return "";
        }
        if (self.commandMenuVisible()) return if (self.directory_menu != null and persistent) self.notice.text else "";
        return self.idleHint(state).render(a);
    }

    const IdleHint = struct {
        notice: []const u8 = "",
        pending_effort: ?[]const u8 = null,

        pub fn present(self: IdleHint) bool {
            return self.notice.len != 0 or self.pending_effort != null;
        }
        fn render(self: IdleHint, a: std.mem.Allocator) ![]const u8 {
            if (self.pending_effort) |effort| return std.fmt.allocPrint(a, "Default thinking: {s} (pending)", .{effort});
            return self.notice;
        }
    };

    pub fn idleHint(self: *Ui, state: Connection.State) IdleHint {
        var notice: []const u8 = if (self.persistentNotice()) self.notice.text else "";
        if (notice.len == 0 and self.permission == null and !self.stop_open and self.observed_refresh.origin == .manual and self.observed_refresh.phase != .finished)
            notice = self.observed_refresh.message();
        if (notice.len == 0 and requests_module.freshWelcome(self)) {
            if (self.welcome_login) |login| {
                if (login.provider() != null) notice = Copy.pick_model else if (configured(state)) notice = "Send a message to connect";
            } else if (!configured(state) and state.model.len == 0 and state.model_providers.len != 0 and setupHint(state) == null) {
                notice = SetupHint.select.text();
            }
        }
        var suppress_setup = false;
        if (notice.len == 0 and !configured(state)) {
            const setup = setupHint(state) orelse if (state.settings_notice == null or state.model.len == 0) missingSetupHint(state) else null;
            if (setup) |cause| {
                const owner: ?SettingsNotice.Event = if (state.settings_notice) |n| n.event else null;
                suppress_setup = self.notice.delivery == .published and self.notice.rejected_setup == cause and std.meta.eql(self.notice.rejected_owner, owner);
                if (!suppress_setup) notice = cause.text();
            }
        }
        if (notice.len == 0 and !suppress_setup and self.remote() != null and !state.available) notice = "Daemon connection unavailable; exit and reconnect";
        // Background activity is rendered in the separate activity row below,
        // not mixed into the actionable notice line.
        // Give actionable notices priority. A pending preference and an
        // unknown capability are two projections of the same condition.
        if (self.connection.display.chinese) {
            for (std.meta.tags(SetupHint)) |setup| {
                if (std.mem.eql(u8, notice, setup.text())) return .{ .notice = switch (setup) {
                    .select => "使用 /model 选择模型",
                    .login => "使用 /login 登录当前服务商",
                    .model => "当前模型不可用，请使用 /model 切换",
                    .unconfigured => "先用 /login 登录，再用 /model 选择模型",
                } };
            }
            if (std.mem.eql(u8, notice, "Send a message to connect")) return .{ .notice = "发送消息以连接" };
        }
        if (notice.len != 0) return .{ .notice = notice };
        if (state.settings_notice) |warning| {
            if (warning.kind == .capability_pending) {
                const width = self.size.chromeColumns();
                if (self.connection.display.chinese) return .{ .notice = "思考档位尚未生效" };
                if (warning.text.len <= width) return .{ .notice = warning.text };
                return .{ .notice = if (width >= Copy.thinking_short.len) Copy.thinking_short else Copy.thinking_compact };
            }
        }
        if (state.pending_default_effort) |effort| return .{ .pending_effort = effort.name() orelse "unknown" };
        return .{};
    }

    const appendDraft = events_module.appendDraft;
    const replaceCommitted = events_module.replaceCommitted;
    pub const event = events_module.event;
    const applyEvent = events_module.applyEvent;
    pub const applyNumberedEvent = events_module.applyNumberedEvent;

    fn canDisconnectBusy(self: *Ui) bool {
        return self.busy and self.remote() != null and self.terminal.remote and !self.remoteSynchronizing() and
            self.composerMounted() and self.editor.bytes.items.len == 0 and !self.editor.paste_lossy and
            !self.command_mode and !self.jobs_displaced and self.resume_picker == null and self.resume_pending == null and
            !self.codex_open and !self.codex_opening and !self.codex_quarantine and !self.hasAsync(.open_stop) and !self.hasAsync(.release_stop);
    }

    pub fn clearDisconnect(self: *Ui) void {
        if (self.disconnect == null) return;
        self.disconnect = null;
        self.requestDraw();
    }

    pub fn refreshDisconnect(self: *Ui) void {
        if (self.disconnect) |d| if (self.clock_ms >= d.until_ms or self.task_epoch != d.task_epoch or !self.canDisconnectBusy()) self.clearDisconnect();
    }

    pub fn quitEmptyComposer(self: *Ui) void {
        std.debug.assert(self.editor.bytes.items.len == 0);
        if (self.busy) {
            if (!self.canDisconnectBusy()) return;
            self.refreshDisconnect();
            if (self.disconnect) |d| {
                if (!d.shown) return;
                self.clearDisconnect();
                self.ctrl_d_exit = true; // Release the SSH view, never cancel its daemon-owned task.
                self.parser.stop_feed = true;
            } else self.disconnect = .{ .until_ms = self.clock_ms +| 1000, .task_epoch = self.task_epoch };
            return;
        }
        if (self.future != null or self.deferred_submit != null or self.command_mode or
            self.resume_pending != null or self.presentationWaiting() or self.remoteSynchronizing()) return;
        const queue = self.queueSnapshot();
        if (queue.active or queue.steering != 0 or queue.follow_up != 0) return;
        self.ctrl_d_exit = true;
        self.parser.stop_feed = true;
    }
    pub fn exitAuthorized(self: *const Ui) bool {
        return self.ctrl_d_exit or interrupt.signal() != 0;
    }
    pub fn settingsIdle(self: *const Ui) bool {
        return !self.busy and !self.remoteSynchronizing() and self.future == null and self.permission == null and !self.poisoned and
            !self.exitAuthorized() and !self.secret_mode and !self.secret_quarantine and !self.codex_open and
            !self.codex_opening and !self.codex_quarantine and !self.parser.pasted;
    }
    /// No worker can still publish after its Future was joined. Check borrowed
    /// Bridge items as well as the queue, without reset's cancellation side effects.
    pub fn idleEnter(self: *Ui) bool {
        if (self.deferred_submit != null or self.presentationWaiting() or !self.settingsIdle() or self.parser.batch_paste or
            self.parser.escape_len != 0 or self.parser.utf8_len != 0 or self.stop_open or
            self.settings_open or self.provider_open or self.model_picker != null or
            self.command_mode or self.mode != null or self.active_tool != null or self.draft != null or
            self.size.columns < 9 or self.size.rows < 7 or
            std.mem.trim(u8, self.editor.bytes.items, " \t\r\n").len != 0) return false;
        const queue = self.inbox.snapshot();
        if (queue.steering != 0 or queue.follow_up != 0) return false;
        const bridge = self.bridge.status();
        return bridge.drained and !bridge.pending and !bridge.terminal;
    }

    pub const suggestionFrame = menus_module.suggestionFrame;
    pub const closeModelPicker = menus_module.closeModelPicker;
    pub const refreshCommandMenu = menus_module.refreshCommandMenu;
    pub const directoryEditing = menus_module.directoryEditing;
    pub const commandMenuVisible = menus_module.commandMenuVisible;
    pub const closeCommandMenu = menus_module.closeCommandMenu;
    pub const backToCommands = menus_module.backToCommands;

    const openSettingsModel = settings_module.openSettingsModel;
    pub const settingsModelOpen = settings_module.settingsModelOpen;
    const beginProxyPicker = settings_module.beginProxyPicker;
    pub const closeSettingsMenu = settings_module.closeSettingsMenu;
    pub const openSettingsMenu = settings_module.openSettingsMenu;
    const settingsValueTitle = settings_module.settingsValueTitle;
    const openSettingsValue = settings_module.openSettingsValue;
    const saveProxyAddress = settings_module.saveProxyAddress;
    pub const settingsKey = settings_module.settingsKey;

    pub const closeProviderPicker = login_module.closeProviderPicker;
    pub const openLogoutPicker = login_module.openLogoutPicker;
    pub const openProviderPicker = login_module.openProviderPicker;
    const startCodexLogin = login_module.startCodexLogin;
    const cancelCodexLogin = login_module.cancelCodexLogin;
    pub const observeCodexLogin = login_module.observeCodexLogin;
    pub fn enteringWorkspace(self: *const Ui) bool {
        return self.secret_provider == .bailian and self.login_workspace == null;
    }
    pub const beginSecret = login_module.beginSecret;
    pub const providerKey = login_module.providerKey;
    pub const openModelPicker = login_module.openModelPicker;
    pub const selectModel = login_module.selectModel;
    pub const cycleEffort = login_module.cycleEffort;
    const expireEffortFlash = login_module.expireEffortFlash;
    pub const modelKey = login_module.modelKey;

    pub const submit = submission_module.submit;
    pub const startPrompt = submission_module.startPrompt;
    const startHistoryTask = submission_module.startHistoryTask;
    const remoteStart = submission_module.remoteStart;

    pub const dropHistoryDraft = queue_module.dropHistoryDraft;
    pub const navigateInput = queue_module.navigateInput;
    pub const detachInbox = queue_module.detachInbox;
    pub const queueOwnerMatches = queue_module.queueOwnerMatches;
    pub const enqueueDraft = queue_module.enqueueDraft;
    const dispatchNext = queue_module.dispatchNext;
    pub const stopIdentity = queue_module.stopIdentity;
    pub const stopKey = queue_module.stopKey;
    pub const openStop = queue_module.openStop;
    const requestCancel = queue_module.requestCancel;

    pub const wipeEditor = keys_module.wipeEditor;
    pub const endSecret = keys_module.endSecret;
    const secretKey = keys_module.secretKey;
    const decidePermission = keys_module.decidePermission;
    const permissionKey = keys_module.permissionKey;
    const feedInput = keys_module.feedInput;
    pub const key = keys_module.key;

    pub const observeRefresh = notices_module.observeRefresh;
    const pollMetadata = notices_module.pollMetadata;
    pub const terminalNotice = notices_module.terminalNotice;
    pub const recordSlash = notices_module.recordSlash;
    const appendSavedCommands = notices_module.appendSavedCommands;
    pub const appendNotice = notices_module.appendNotice;
    const pollBackgroundCompletion = notices_module.pollBackgroundCompletion;
    pub const beginTaskOwnership = notices_module.beginTaskOwnership;
    pub const endTaskOwnership = notices_module.endTaskOwnership;
    const queueTerminalNotice = notices_module.queueTerminalNotice;
    const retryTerminalNotice = notices_module.retryTerminalNotice;
    pub const publishCurrentNotice = notices_module.publishCurrentNotice;
    const observeReports = notices_module.observeReports;
    const observeAdvisories = notices_module.observeAdvisories;

    /// 判断是否有任务可以收尾。远端终态由本线程经 Bridge 交付，本地 busy 只是
    /// 视图：两个任务之间它可能已经为 false，所以不能把真实 terminal 留在
    /// Bridge 里等一个永远不会再出现的 busy 周期。本地任务仍需 busy 且
    /// job.done 才 join，保持 acquire/release 配对。
    fn finishReadyTask(self: *Ui) !void {
        if (self.terminal_notice_pending != null) return;
        if (self.remote() != null) {
            // The terminal event is produced and consumed on this thread; no
            // cross-thread race is involved.
            if (self.bridge.terminal != null) try self.complete();
        } else if (self.busy and self.job.done.load(.acquire)) {
            try self.complete();
        }
    }

    /// 收尾已结束的后台任务：等待 worker、排空剩余事件、记录终态并更新状态。
    fn complete(self: *Ui) !void {
        const is_remote = self.remote() != null;
        if (self.future) |*future| {
            future.await(self.io);
            self.future = null;
            if (!is_remote and self.task_owned and !self.cancel.isRequested() and
                !self.exitAuthorized() and self.deferred_submit == null)
            {
                if (self.job.result()) |terminal| {
                    if (terminal.status == .success) {
                        if (self.connection.prompt_succeeded_fn) |notify| {
                            if (self.job.suggestionQuestion()) |question| notify(self.connection.context, question);
                        }
                    }
                } else |_| {}
            }
        }
        // The producer can finish after our per-tick drain limit. Once joined,
        // at most one bounded queue remains; consume it before accepting Submit.
        while (true) {
            if (self.displayBackpressured()) break;
            var item = self.bridge.pop() orelse break;
            defer item.deinit();
            try self.event(item);
        }
        if (!self.bridgeEmpty()) return;
        // A stop can win while the joined task is still draining. Reconcile
        // the local Job result before releasing its owner; the local Bridge
        // terminal below is only a delivery mirror, not separate authority.
        if (!is_remote) if (self.job.terminal) |*terminal| {
            if (terminal.retry_available) self.job.runtime.reconcileJoinedRetry(terminal, self.cancel);
        };
        self.endTaskOwnership();
        self.detachInbox();
        self.clearDisconnect(); // A busy owner snapshot can span this terminal and the next task.
        self.busy = false;
        self.remote_idle_ticks = 0;

        // 取走 bridge 中记录的终止信息，避免残留到下一次运行。
        const bridge_terminal = self.bridge.takeTerminal();
        if (bridge_terminal != null or !is_remote) {
            if (self.permission) |permission| self.settlePermissionDelivery(permission.id, permission.epoch);
        }
        self.clearPermission();
        if (self.prompt) |prompt| self.allocator.free(prompt);
        self.prompt = null;
        // Remote terminal events are injected through the display Bridge; the
        // local path keeps its joined Job result. No terminal means no result.
        self.last_terminal = if (is_remote)
            (bridge_terminal orelse {
                replay_module.settleRemoteIdle(self);
                return;
            })
        else
            try self.job.result();
        // Shared state applies owner-produced terminal context after join.
        self.display.finish(self.last_terminal.?);
        const result = self.last_terminal.?;
        // A delivered success is the only completion signal. Busy snapshots
        // can span multiple turns, and replay must never ring for old work.
        if (self.connection.completion_bell and !self.replayed_terminal and result.status == .success and !self.exitAuthorized())
            self.pending_bells += 1;
        // A live success can skip generating entirely (route selection failed).
        // Its following ordered warning is not the pre-attach baseline.
        if (self.suggestion_notice_floor == null and !self.replayed_terminal and (self.taskKind() == .prompt or self.taskKind() == .review) and result.status == .success)
            self.suggestion_notice_floor = 0;
        tools_module.finishToolRows(self, result.status);

        // 清理失败或无法安全继续时进入 poisoned，禁止再次提交。
        self.poisoned = if (result.detail) |detail| detail == error.CleanupFailed or detail == error.UnsafeToContinue else false;
        self.setNotice(.quiet, terminalNotice(result));
        // Foreground terminal detail is delivered once into the conversation;
        // the neutral footer never keeps failed/paused/canceled history.
        if (!(self.replayed_terminal and result.status == .success and result.hide_replay_summary))
            self.queueTerminalNotice(result);
        self.replayed_terminal = false;

        // A truncated or canceled stream still has to drain its final window.
        if (self.draft) |i| {
            self.records.items[i].interrupted = true;
            if (self.records.items[i].stream) |stream| stream.finish() catch |err| {
                self.setNotice(.warning, self.describeError(err));
            };
        }
        self.discardReasoning();
        self.draft = null;
        self.clearToolCaptions();
        events_module.settleInterruptedCompaction(self);
        self.mode = null;
        // The owner can still report this task busy after delivering its
        // terminal. Keep the composer busy instead of painting an idle prompt
        // that the next stale snapshot would immediately re-busy; ordered owner
        // idle releases it, and an ordered state event adopts the next task.
        const owner_busy = if (self.remote()) |client| client.snapshot().busy else false;
        self.remote_terminal_wait = owner_busy;
        if (owner_busy) {
            self.busy = true;
            self.remote_observed_busy = true;
            self.remote_idle_ticks = 0;
        }
        self.requestDraw();
    }

    pub fn submitOwner(self: *const Ui) SubmitOwner {
        if (self.remote()) |client| {
            const state = client.snapshot();
            return .{ .runtime = null, .session = state.session_id, .epoch = state.control_epoch };
        }
        const state = self.connection.current();
        return .{ .runtime = state.runtime, .session = state.session_id, .epoch = state.control_epoch };
    }

    pub fn discardDeferredSubmit(self: *Ui) void {
        if (self.deferred_submit) |*pending| {
            std.crypto.secureZero(u8, pending.editor.bytes.allocatedSlice());
            pending.editor.deinit();
            self.deferred_submit = null;
        }
    }

    fn flushDeferredSubmit(self: *Ui) !void {
        const pending = self.deferred_submit orelse return;
        // A candidate projection is not a committed switch. Settle admission
        // first so a failed/no-op switch doesn't consume the old intention.
        if (self.blocksSubmit()) return;
        if (!std.meta.eql(pending.owner, self.submitOwner()) or (self.remote() != null and pending.owner.epoch != self.remote_epoch)) {
            self.discardDeferredSubmit();
            return;
        }
        if (self.idle_breaks != 0 or self.frame.len != 0 or self.exitAuthorized() or self.busy or
            self.resume_picker != null or self.resume_pending != null) return;
        // The parked Enter already passed input admission. Its editor keeps
        // paste/loss provenance; the live decoder belongs to the next draft,
        // including any split paste marker. Replay outside that input feed.
        const draft_parser = self.parser;
        self.parser = .{ .standalone_enter = true }; // The parked submission already passed this check.
        defer self.parser = draft_parser;
        const draft = self.editor;
        const pasted = self.editor_pasted;
        const command_mode = self.command_mode;
        self.deferred_submit = null;
        self.editor = pending.editor;
        self.editor_pasted = pending.pasted;
        self.command_mode = pending.command_mode;
        defer {
            self.wipeEditor();
            self.editor.deinit();
            self.editor = draft;
            self.editor_pasted = pasted;
            self.command_mode = command_mode;
        }
        try self.submit();
        self.requestDraw();
    }

    pub fn requestBodyDraw(self: *Ui) void {
        // Never delay a menu, state change or other non-body event that
        // already requested a frame. The first token also keeps normal cadence.
        const updates = if (!self.display_changed or self.body_updates != 0) self.body_updates +| 1 else 0;
        self.requestDraw();
        self.body_updates = updates;
    }

    pub fn requestDraw(self: *Ui) void {
        self.body_updates = 0;
        self.display_changed = true;
        self.resize_waiting = false;
        self.dirty = true;
    }

    /// Display progress of already-accepted content. It needs another frame but
    /// is not new input: it must not resurrect a screen whose geometry just
    /// changed, and it must not keep a resize-hold open.
    pub fn requestProgressDraw(self: *Ui) void {
        self.dirty = true;
    }

    pub fn registerRecord(self: *Ui, index: usize) !void {
        try self.record_index.ensureUnusedCapacity(self.allocator, 1);
        const id = self.next_record_id;
        self.next_record_id += 1;
        self.records.items[index].id = id;
        self.record_index.putAssumeCapacityNoClobber(id, index);
        // Includes locally/remote-accepted prompts which publish a prepared
        // user record directly rather than traversing addRecord.
        if (self.retiresToolStage(self.records.items[index].kind)) self.clearToolStage();
    }

    fn forgetRecord(self: *Ui, index: usize) void {
        _ = self.record_index.remove(self.records.items[index].id);
        for (self.records.items[index + 1 ..], index..) |record, shifted| {
            self.record_index.getPtr(record.id).?.* = shifted;
        }
    }

    /// Reserve every capacity a future record publication needs, so accepting an
    /// event can never fail after the receipt has already been consumed.
    pub fn reserveRecord(self: *Ui) !void {
        // Reserve for the caller's own publication plus one nesting level, so an
        // intervening display record can never consume a pending reservation.
        try self.records.ensureUnusedCapacity(self.allocator, 2);
        try self.record_index.ensureUnusedCapacity(self.allocator, 2);
    }

    pub fn controlsPending(self: *const Ui) bool {
        return self.resize_rescue.len != 0 or self.pending_title.len != 0;
    }

    pub fn drawReady(self: *const Ui) bool {
        return self.dirty and !self.resize_waiting and self.frame.len == 0 and !self.controlsPending();
    }

    /// Advance the draw scan past released output and released reasoning rows.
    /// A live reasoning row stays at the tail head so removing it does not
    /// reset the scan. This is O(records advanced) over a session, not
    /// O(history) per frame.
    pub fn recordScan(self: *Ui) struct { start: usize, previous_kind: ?Kind, previous_gap: bool } {
        while (self.live_start < self.records.items.len) {
            const index = self.live_start;
            const record = &self.records.items[index];
            if (record.kind == .reasoning) {
                // A released reasoning row is history; a live one stays at the
                // tail head so removing it does not reset the whole scan.
                if (!record.output) break;
                self.live_start += 1;
                continue;
            }
            if ((record.output or record.resume_divider == .printed) and self.draft != index) {
                self.live_previous_kind = record.kind;
                self.live_previous_gap = record.ends_with_gap;
                self.live_start += 1;
                continue;
            }
            break;
        }
        return .{ .start = self.live_start, .previous_kind = self.live_previous_kind, .previous_gap = self.live_previous_gap };
    }

    pub fn resetRecordScan(self: *Ui) void {
        self.live_start = 0;
        self.live_previous_kind = null;
        self.live_previous_gap = false;
    }

    fn drawIntervalMs(self: *const Ui) u16 {
        // A second delta must not move a cheap local frame's deadline.
        // Retain the slower cadence for expensive layouts and SSH transport.
        if (self.body_updates < 2) return draw_interval_ms;
        if (self.last_body_draw == .costly) return 16;
        return if (self.terminal.remote) 12 else draw_interval_ms;
    }

    /// Pi-style ordinary display cadence: at most one fresh body frame per
    /// interval, counted from the previous draw's start so the draw's own cost is
    /// already used. Urgent input bypasses it; an unproven geometry waits for
    /// real input/content and never enters here by timer.
    fn drawDue(self: *const Ui) bool {
        if (!self.drawReady()) return false;
        if (self.urgent_draw) return true;
        return self.clock_ms -| self.last_draw_ms >= self.drawIntervalMs();
    }

    /// A quiet UI has no draw, animation, or local completion to poll. Input and
    /// worker wakeups are fd-driven, so only real timer deadlines should shorten
    /// the wait.
    fn idlePolling(self: *const Ui) bool {
        return !self.dirty and !self.busy and self.future == null and !self.presentationWaiting() and
            !self.remoteSynchronizing() and self.mode == null and self.active_tool == null and
            self.deferred_submit == null and self.terminal_notice_pending == null and !self.resize_waiting;
    }

    /// Base wait before cadence/animation alignment. Idle sleeps are longer but
    /// still capped by parser Escape expiry and the effort-flash deadline.
    fn baseWaitMs(self: *const Ui) u16 {
        if (!self.idlePolling()) return 16;
        var wait: u16 = idle_poll_ms;
        if (self.quick) |live| {
            if (!live.finished and live.ticket == null) wait = @intCast(@min(wait, @max(1, live.next_poll -| self.clock_ms)));
        }
        if (self.parser.escape_len != 0) {
            const remaining = (self.last_input_ms +| escape_expiry_ms) -| self.clock_ms;
            if (remaining < @as(u64, wait)) wait = @intCast(@max(1, remaining));
        }
        if (self.effort_flash) |flash| {
            const remaining = flash.until_ms -| self.clock_ms;
            if (remaining < @as(u64, wait)) wait = @intCast(@max(1, remaining));
        }
        return wait;
    }

    /// Remaining wait for a throttled dirty frame: the rest of the interval, not
    /// a fresh full interval after work that already happened.
    fn cadenceWaitMs(self: *const Ui) u16 {
        const elapsed = self.clock_ms -| self.last_draw_ms;
        return @intCast(@max(1, self.drawIntervalMs() -| elapsed));
    }

    pub fn idleBreaksDrawable(self: *const Ui) bool {
        return self.jobs == null and self.idle_breaks != 0 and self.size.columns >= 9 and self.size.rows >= 7 and
            self.permission == null and !self.stop_open and !self.settings_open and !self.provider_open and
            self.model_picker == null and !self.secret_mode and !self.secret_quarantine and
            !self.busy and !self.presentationWaiting() and !self.remoteSynchronizing() and self.mode == null and self.active_tool == null;
    }

    /// The dedicated animation slot. The running tool band owns it first;
    /// otherwise the streaming model label does. Unlike the wall-time spinner
    /// and tint, both owners step the same frame-counted phase
    /// once per due frame, so a late loop slows the motion instead of skipping.
    fn fastInterval(self: *const Ui) ?u64 {
        if (self.active_tool != null) return if (self.jobs == null or self.jobs_tool_visible) flow_interval_ms else null;
        if (!self.composerMounted() or !self.workingOnTask()) return null;
        const view = self.display.view(self.clock_ms);
        if (!view.streaming) return null;
        return activity.labelInterval(view.live_tps_tenths);
    }

    /// Composer/work states shared by the prompt and the fast animation slot.
    pub fn workingOnTask(self: *const Ui) bool {
        return self.busy or self.presentationWaiting() or self.remoteSynchronizing() or self.mode != null or self.active_tool != null;
    }

    /// The streaming label lives in the composer. Modal owners hide it, so
    /// animating behind them would only stage frames nobody can see.
    pub fn composerMounted(self: *const Ui) bool {
        return self.jobs == null and self.permission == null and !self.stop_open and !self.secret_mode and !self.secret_quarantine and
            !self.settings_open and !self.provider_open and self.model_picker == null;
    }

    /// Foreground indicators are independent of the background status row.
    fn animationActive(self: *const Ui) bool {
        // An approval replaces the composer with a full, non-sparse preview.
        // Its contents redraw on input and events, never on a composer tick.
        if (self.permission != null) return false;
        return self.workingOnTask() and (self.jobs == null or (self.active_tool != null and self.jobs_tool_visible));
    }

    /// Only a fully displayed footer can schedule its next color or time change.
    fn activityClockWaitMs(self: *const Ui) ?u64 {
        const interval = self.activity_wait_ms orelse return null;
        if (!self.frame_fresh or self.frame.len != 0 or !notices_module.taskAreaMounted(self)) return null;
        return interval -| (self.clock_ms -| self.last_draw_ms);
    }

    // Holding a color needs no extra frame. The composer and moving band
    // still have their own deadlines between fades.
    fn tintWaitMs(self: *const Ui, at_ms: u64) u16 {
        const pulse = pulse_interval_ms - @as(u16, @intCast(at_ms % pulse_interval_ms));
        const active = self.active_tool orelse return pulse;
        return @min(pulse, theme.dotWaitMs(theme.dotElapsed(at_ms, active.started_ms)));
    }

    fn animate(self: *Ui) void {
        if (self.resize_waiting) return;
        if (self.activityClockWaitMs() == 0) self.dirty = true;
        if (!self.animationActive()) return;
        if (!self.connection.display.animations) {
            if (self.active_tool != null and self.clock_ms / 1000 != self.last_draw_ms / 1000) self.dirty = true;
            return;
        }
        const spinner_due = self.clock_ms / activity.spinner_interval_ms != self.last_draw_ms / activity.spinner_interval_ms;
        const pulse_due = self.clock_ms -| self.last_draw_ms >= self.tintWaitMs(self.last_draw_ms);
        // The dedicated slot advances at most one column or shade after a stall.
        const fast_interval = self.fastInterval();
        const fast_due = fast_interval != null and self.clock_ms >= self.fast_next_ms;
        if (!spinner_due and !pulse_due and !fast_due) return;
        if (fast_due) {
            self.fast_step +|= 1;
            // After the first step, paint the band on every other dot tick.
            // A late poll must not start a second, offset repaint schedule.
            const tick = if (self.active_tool != null) self.clock_ms - self.clock_ms % theme.dot_interval_ms else self.clock_ms;
            self.fast_next_ms = tick +| fast_interval.?;
        }
        // Queue previews share the sparse tail with the visible composer.
        // A changing prompt leaves the queued text in its existing cells.
        self.dirty = true;
    }

    // A normal draw carries its own title. Between draws, including while a
    // static panel is open, send only the OSC without repainting the body.
    fn animateTitle(self: *Ui) void {
        if (!self.busy or self.dirty or self.frame.len != 0 or self.controlsPending()) return;
        self.pending_title = self.title.advance(self.clock_ms);
    }

    /// 主事件循环：有界消费、处理按键，然后绘制最新状态；仅动画自身限频。
    /// 已开始的帧仍完整写完并 ACK，不丢弃部分帧或清除原生 scrollback。
    fn loop(self: *Ui) !u8 {
        var buffer: [4096]u8 = undefined;
        defer std.crypto.secureZero(u8, &buffer);
        while (true) {
            self.clock_ms = @intCast(@max(0, Io.Clock.awake.now(self.io).toMilliseconds()));
            self.animate();
            // 档位确认到期后自动恢复为上下文百分比，不必等下一次按键。
            // 空闲等待由 baseWaitMs 的档位 deadline 收紧，到期后无需额外唤醒。
            self.expireEffortFlash();
            self.pumpAsync();
            // Both local and remote output share the bounded event budget;
            // buffered remote deltas must not wait one terminal tick apiece.
            try self.pumpDisplay();
            try quick_ui.pump(self);
            self.pollBackgroundCompletion();

            // acquire 与 worker 的 release 配对，确保读到任务结果。
            try self.finishReadyTask();
            self.observeAdvisories();
            self.retryTerminalNotice();

            // 收到信号（如 SIGINT）：转为退出请求并取消任务。A remote task is
            // owned by the backend, so a frontend signal only detaches.
            if (interrupt.signal() != 0) {
                if (self.remote() == null) self.cancel.cancel();
            }

            // 任务结束后才真正退出；远程前端最后一次 ACK 后即可离开。
            if (self.exitAuthorized() and (!self.busy or self.remote() != null)) {
                try self.drainExit();
                return if (interrupt.signal() != 0) 128 + interrupt.signal() else 0;
            }

            queue_module.refreshStop(self);
            self.pollMetadata();
            self.observeCodexLogin();
            const dimensions = self.terminal.sizeOr(self.size);
            self.resize(dimensions);

            // 读取终端输入交给 parser；n == 0 表示本轮无输入。
            self.refreshDisconnect();
            const n = try self.terminal.read(&buffer);
            if (n > 0) {
                defer std.crypto.secureZero(u8, &buffer);
                self.last_input_ms = self.clock_ms;
                try self.feedInput(buffer[0..n]);
            } else if (self.clock_ms -| self.last_input_ms >= escape_expiry_ms) {
                try self.parser.expireEscape(.{ .context = self, .emit_fn = key });
            }

            // Join/drain happens above; current input/exit always wins over
            // dispatch. No await or host emission while holding Inbox locks.
            try self.flushDeferredSubmit();
            if (!self.exitAuthorized() and self.idle_breaks == 0 and self.deferred_submit == null) try self.dispatchNext();
            queue_module.refreshStop(self);

            // 分段写出待输出的帧：终端可能只接受部分字节，剩余部分在下一轮继续。
            self.animateTitle();
            if (!self.initialExitWithoutFrame() and (self.controlsPending() or self.frame_offset < self.frame.len)) {
                try self.writeFrame();
            }
            self.flushDeferredResume();

            // Draw latest state on the ordinary cadence, but preserve the
            // input/geometry turn before its first write. Already-buffered keys
            // must not gain authority from a frame they could not have seen;
            // urgent input waits only for a frame that has already started.
            // Cadence starts when the draw can actually run, not at the loop's
            // earlier clock sample before pumping/input/output work.
            self.clock_ms = @intCast(@max(0, Io.Clock.awake.now(self.io).toMilliseconds()));
            const staged = !self.initialExitWithoutFrame() and self.drawDue();
            if (staged) {
                const body = self.body_updates != 0;
                if (p.stream_probe) |probe| probe.beginDraw();
                try self.draw();
                if (p.stream_probe) |probe| probe.endDraw(self);
                self.last_body_draw = if (!body) .none else if (Io.Clock.awake.now(self.io).toMilliseconds() >= self.last_draw_ms +| 4) .costly else .cheap;
                self.dirty = false;
                self.urgent_draw = false;
            }

            // A local staged frame already needs another input/geometry turn
            // immediately. The SSH wait also pumps its transport. A partial
            // write still goes through the normal writable-fd wait below.
            if (staged and !self.terminal.remote) continue;
            var wait_ms = self.nextWaitMs(staged);
            const batch = self.bodyWait(&wait_ms);
            if (batch) |flag| flag.store(true, .release);
            defer if (batch) |flag| flag.store(false, .release);
            try self.terminal.wait(self.frame.len != 0 or self.controlsPending(), wait_ms);
        }
    }

    // An active draft can receive more deltas before its next drawable
    // frame. Sleep once to that deadline, including after a full write.
    // Only live text may share it. Input and control still wake immediately.
    fn bodyWait(self: *const Ui, wait_ms: *u16) ?*std.atomic.Value(bool) {
        if (wait_ms.* == 0 or self.terminal.remote or self.urgent_draw or self.resize_waiting or
            self.frame.len != 0 or self.controlsPending() or self.last_body_draw == .costly) return null;
        if (self.body_updates == 0 and (self.dirty or self.last_body_draw != .cheap or self.draft == null)) return null;
        const actions = self.connection.async_actions orelse return null;
        const flag = actions.body_wait orelse return null;
        const remaining = draw_interval_ms -| (self.clock_ms -| self.last_draw_ms);
        if (remaining == 0) return null;
        wait_ms.* = @min(wait_ms.*, remaining);
        return flag;
    }

    fn nextWaitMs(self: *const Ui, staged: bool) u16 {
        // A newly staged frame always takes one more input/geometry turn
        // before its first write. No queue probe can change that deadline.
        if (staged) return 0;
        const bridge = self.bridge.status();
        // Both pumpDisplay and finishReadyTask pause behind an unpublished
        // terminal notice. Retry it on the active timer or on real input.
        const buffered = self.terminal_notice_pending == null and (bridge.terminal or bridge.queued or if (self.remote()) |client|
            !self.hasAsync(.submit) and !self.hasAsync(.change_directory) and client.buffered()
        else
            false);
        if (buffered) {
            // pumpDisplay cannot consume another item until the current
            // frame advances. Wait for its deadline or writable fd instead
            // of spinning on the same queue head. Input remains pollable.
            const pending_frame = self.frame.len != 0 or self.controlsPending() or
                (self.drawReady() and !self.drawDue());
            if (!pending_frame or !self.displayBackpressured()) return 0;
        }

        // A partially written frame waits for output readiness. Only a new
        // drawable frame needs coalescing and animation deadlines.
        if (self.frame.len != 0 or self.controlsPending()) return self.baseWaitMs();
        var wait = if (self.dirty and !self.urgent_draw) self.cadenceWaitMs() else self.baseWaitMs();
        if (self.busy and !self.dirty) {
            if (self.title.spinner) |spin| wait = @intCast(@min(wait, spin.next_ms -| self.clock_ms));
        }
        if (self.resize_waiting) return wait;
        if (!self.dirty) {
            if (self.todo_panel.hide_at) |end| wait = @intCast(@min(wait, @max(1, end -| self.clock_ms)));
            if (self.activityClockWaitMs()) |remaining| wait = @intCast(@min(wait, @max(1, remaining)));
        }
        if (!self.animationActive() or !self.connection.display.animations) return wait;
        if (self.fastInterval()) |interval| {
            const remaining = self.fast_next_ms -| self.clock_ms;
            wait = @min(wait, @as(u16, @intCast(@max(1, @min(remaining, interval)))));
        }
        wait = @min(wait, activity.spinnerWaitMs(self.clock_ms, activity.spinner_interval_ms));
        return @min(wait, self.tintWaitMs(self.clock_ms));
    }

    const resize = frames_module.resize;
    pub const discardFrameRecords = frames_module.discardFrameRecords;
    pub const discardResizedFrame = frames_module.discardResizedFrame;
    const writeFrame = frames_module.writeFrame;
    const didWriteFrame = frames_module.didWriteFrame;
    const frame_cache_limit = frames_module.frame_cache_limit;
    const finishFrame = frames_module.finishFrame;
    const exitQuota = frames_module.exitQuota;
    const initialExitWithoutFrame = frames_module.initialExitWithoutFrame;
    const drainExit = frames_module.drainExit;

    pub const approvalFits = draw_module.approvalFits;
    pub const wallSeconds = draw_module.wallSeconds;
    pub const prepareComposer = draw_module.prepareComposer;
    const NativeRow = draw_module.NativeRow;
    const drawTailBody = draw_module.drawTailBody;
    pub const draw = draw_module.draw;
};

/// Resolve every staged record's display proof once the frame's real tail crop
/// is known. `shift` moves the record coordinates into the final mutable tail
/// (borrowed ACKed rows are prepended); `visible_from` is the first tail row the
/// layout actually painted. Rows above it were cropped or replaced by a modal,
/// and frozen prefix rows are always in native scrollback by construction.
pub fn resolveDeliveryCoverage(entries: []FrameRecord, shift: usize, visible_from: usize, reasoning_shown: bool) void {
    for (entries) |*entry| {
        if (entry.reasoning) {
            // A rolling thinking window is complete for ACK purposes as soon as
            // its newest rows are the ones on screen.
            entry.visible_complete = reasoning_shown;
            entry.visible_source_end = 0;
            continue;
        }
        if (entry.metadata_staged and entry.tail_line_start + shift < visible_from)
            entry.metadata_staged = false;
        if (entry.visible_complete) continue;
        if (entry.tail_rows != 0 and entry.tail_line_start + shift >= visible_from) {
            entry.visible_complete = true;
            entry.visible_source_end = entry.stream_full_end;
        } else if (entry.stream_full_end != 0) {
            entry.visible_source_end = entry.stream_prefix_end;
        }
    }
}

/// 输入行的显示副本：Tab 固定展开为四个空格，测宽、裁剪与输出共用；不修改提交字节。
/// Prefill text for the proxy address editor; empty means no endpoint exists.
pub fn endpointText(buffer: []u8, state: Connection.State) []const u8 {
    const address = state.proxy_address orelse return "";
    if (state.proxy_port == 0) return address;
    if (std.mem.findScalar(u8, address, ':') != null)
        return std.fmt.bufPrint(buffer, "[{s}]:{d}", .{ address, state.proxy_port }) catch address;
    return std.fmt.bufPrint(buffer, "{s}:{d}", .{ address, state.proxy_port }) catch address;
}

// 测试用 Ui 构造器：使用 testing allocator，运行时与终端字段为 undefined（测试中不会访问）。

// Ordinary one-shot successes live in the display transcript, not the footer.
// Keep the wording assertions on that record so an actionable footer can
// still own errors, approvals and pending queue state at the same time.

// Prior shell output with the cursor left on the physical bottom row, so the
// floating composer starts where a real terminal prompt stopped. No text
// reflow or native-viewport position is inferred from this fixture.

// Absolute row whose cells start with `prefix`; popup rows are only guaranteed
// to be adjacent and above the composer, not to sit at a fixed screen row.

// Check actual retained rows, including user output pushed into scrollback.

// Shared plain renderer reference: the exact Writer settings the bounded tail
// uses, so a live tail can be compared byte-for-byte at a given width.

// Compare physical glyph bytes while allowing equivalent SGR boundaries at a
// streaming checkpoint. Frame bytes themselves are checked separately below.

// Test fixture: commit real canonical rows through complete frames so the
// ACKed above rows are physically on the replay screen and the live tail is
// reduced to a compact footer. Returns each marker exactly once on screen.

// 验证：任务完成时 complete 会先排空 bridge 中残留的事件，canonical 内容覆盖草稿，最终结果不丢失。

// 验证：即使字节未超过 bridge 预算，超高的审批预览也会被截断，并且只能拒绝。

// 验证：审批必须与屏幕上真正显示的请求一致，且粘贴内容不能批准。

// 验证：粘贴内容中嵌入的结束标记不能伪造一次“允许”。

// 验证：canonical 推理内容保留显式的显示截断标记。

// ---- Remote adapter focused tests -------------------------------------------
// A fake backend proves UI-side ownership rules without sockets, daemon code or
// a real Runtime: the client owns tasks/queues/approvals, and the UI only
// submits, acknowledges and renders.
