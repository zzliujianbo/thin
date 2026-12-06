//! Pure UI-side remote session interface. No daemon, socket, Runtime or JSON
//! dependency: a client adapter (owned by the CLI/host backend) implements this
//! vtable and the TUI treats it as the sole owner of tasks, queues, approvals
//! and checkpoints. Every call is synchronous and must copy borrowed text
//! before returning; nothing here holds a Runtime pointer or a process-local
//! callback across the boundary.
//!
//! Wire-safety rules for the adapter:
//! - `r.Event` values are constructed locally from typed protocol fields; raw
//!   `anyerror` values never cross the wire. Use `Failure` for the wire and
//!   `Terminal.toRuntime` to build the typed terminal event.
//! - `r.Event.permission.interrupt` is a process-local Inbox pointer and is
//!   always cleared by `ownEvent`; adapters must not populate it.
//! - The submitted prompt is rendered once by the TUI after `submit` succeeds.
//!   The backend must not echo it as `user_committed`; that event is reserved
//!   for queued steering/follow-up text the worker actually commits.
//! - `poll` hands ownership to the caller; the TUI applies non-terminal events
//!   directly while the item is alive and routes only finished through the local
//!   Bridge completion path, then frees the item.
const std = @import("std");
const r = @import("../core/runtime.zig");
const p = @import("../core/protocol.zig");
const inbox = @import("../core/inbox.zig");

pub const TaskKind = enum { prompt, compact, command };
pub const QueueKind = inbox.Kind;
// Coalescing quantum only; individual owned events are never clipped to it.
pub const max_item_bytes = 64 * 1024;
pub const max_previews = 3;

/// Shared display wording. Restore identity is carried separately by the owner.
const prior_tools = "prior tools are NOT rerun";
pub const restored_notice = "Conversation restored; " ++ prior_tools;

const Storage = []align(@alignOf(p.Block)) u8;

pub const Failure = @import("../core/session_failure.zig").Failure;

/// Typed terminal result. Status plus a wire code plus provider metadata; no
/// pointer, no raw error value and no local usage borrow.
pub const Terminal = struct {
    status: r.Status = .failed,
    failure: Failure = .other,
    model_failure: ?p.FailureKind = null,
    http_status: ?u16 = null,
    /// 原始失败原因（提供方原文或本地错误名），原样展示，不翻译。
    failure_message: [r.failure_message_max]u8 = @splat(0),
    failure_message_len: u16 = 0,
    usage: r.UsageTotals = .{},
    context: ?r.ContextSnapshot = null,
    duration_ms: ?u64 = null,
    tool_calls: u32 = 0,
    files_edited: u32 = 0,

    pub fn toRuntime(self: Terminal) r.Terminal {
        var terminal: r.Terminal = .{
            .status = self.status,
            .detail = if (self.status == .success) null else self.failure.toError(),
            .model_failure = self.model_failure,
            .http_status = self.http_status,
            .usage = self.usage,
            .context_snapshot = self.context,
            .duration_ms = self.duration_ms,
            .tool_calls = self.tool_calls,
            .files_edited = self.files_edited,
        };
        terminal.setFailureText(self.failure_message[0..@min(self.failure_message_len, self.failure_message.len)]);
        return terminal;
    }
};

/// One polled display event with independently owned storage. The TUI applies
/// non-terminal events directly while this item lives; finished alone goes
/// through the local Bridge terminal/completion path.
pub const Item = struct {
    /// Control epoch the event belongs to. Stale events are still displayed but
    /// their approval ids cannot authorize a newer controller epoch.
    epoch: u64 = 0,
    /// Live delivery watermark; zero denotes a non-live item.
    delivery_sequence: u64 = 0,
    /// First raw stream position represented by this item's payload. Zero means
    /// a single event or a fallback where `delivery_sequence` is the first too.
    /// After coalescing it is the OLDEST hidden/raw event, so selective ACK can
    /// prove the whole span instead of leaving phantom sequences retained.
    delivery_first_sequence: u64 = 0,
    delivery_epoch: u64 = 0,
    event: r.Event,
    tool_ordinal: ?u64 = null,
    display_truncated: bool = false,
    canonical_complete: bool = true,
    /// Local adapter metadata only: this item came from an owned history page,
    /// not from the live delta stream. It is never a Runtime or wire event
    /// field, and the TUI decides what a replay means for its own history.
    history_replay: bool = false,
    /// A retained finished event at or before this watch's initial snapshot.
    /// Still a sequenced delivery, but today's account is not its completion-time account.
    terminal_predates_watch: bool = false,
    /// Local adapter metadata only: the first item of a history snapshot that
    /// replaces the previous page, so a consumer can reset before replaying.
    history_reset: bool = false,
    /// An authoritative streamed baseline replaces the transcript. A baseline
    /// frozen before an accepted local submit must not erase its newly shown row.
    history_display_reset: bool = false,
    storage: Storage,
    allocator: std.mem.Allocator,

    /// Append a still-unconsumed live body run. No event is dropped: only the
    /// obsolete intermediate boundaries disappear. Ownership stays exclusive,
    /// growth is amortized and bounded, and allocation failure leaves both
    /// items intact. History, truncation and semantic barriers never merge.
    pub fn appendText(self: *Item, next: *const Item, byte_limit: usize) !bool {
        if (self.epoch != next.epoch or self.delivery_epoch != next.delivery_epoch or
            (self.delivery_sequence == 0) != (next.delivery_sequence == 0) or
            self.history_replay or next.history_replay or
            self.history_reset or next.history_reset or self.history_display_reset or next.history_display_reset or
            self.display_truncated or next.display_truncated or !self.canonical_complete or !next.canonical_complete or
            std.meta.activeTag(self.event) != std.meta.activeTag(next.event)) return false;
        const live = self.delivery_sequence != 0;
        if (live) {
            // A merged payload represents ONE contiguous raw interval. Gaps and
            // overlaps are refused conservatively instead of inventing coverage.
            const first_next = if (next.delivery_first_sequence != 0) next.delivery_first_sequence else next.delivery_sequence;
            if (first_next != self.delivery_sequence +% 1) return false;
        }
        const left = switch (self.event) {
            .text => |bytes| bytes,
            .reasoning => |bytes| bytes,
            else => return false,
        };
        const right = switch (next.event) {
            .text => |bytes| bytes,
            .reasoning => |bytes| bytes,
            else => unreachable,
        };
        // A held CR spans two raw events: merging them would let one display
        // target swallow the earlier event's sequence and hide the boundary
        // from selective ACK proof. Both sides must stay individually ownable.
        if (std.mem.indexOfScalar(u8, left, '\r') != null or std.mem.indexOfScalar(u8, right, '\r') != null) return false;
        const limit = byte_limit;
        if (left.len > limit or right.len > limit - left.len) return false;
        const len = left.len + right.len;
        if (len > self.storage.len) {
            const doubled = std.math.mul(usize, self.storage.len, 2) catch len;
            const capacity = @min(limit, @max(len, @max(256, doubled)));
            self.storage = try self.allocator.realloc(self.storage, capacity);
        }
        @memcpy(self.storage[left.len..len], right);
        switch (self.event) {
            .text => self.event = .{ .text = self.storage[0..len] },
            .reasoning => self.event = .{ .reasoning = self.storage[0..len] },
            else => unreachable,
        }
        if (live) {
            // Materialize the span start before the newest position replaces the
            // left sequence; otherwise the merged item would claim to begin at
            // its end and hide every raw event in between.
            if (self.delivery_first_sequence == 0) self.delivery_first_sequence = self.delivery_sequence;
        }
        self.delivery_sequence = next.delivery_sequence;
        return true;
    }

    pub fn deinit(self: *Item) void {
        self.allocator.free(self.storage);
        self.* = undefined;
    }
};

/// Caller-owned deep copy of one typed event. Adapters build an
/// `r.Event` from their own typed snapshot/delta and call this before returning
/// it from `poll`; thereafter no backend memory is borrowed. The local history
/// markers stay false here: only an adapter that read an owned history page
/// sets them on the items it produced.
pub fn ownEvent(a: std.mem.Allocator, epoch: u64, event: r.Event) !Item {
    var measure = Copy{};
    _ = measure.event(event);
    if (measure.overflow) return error.OutOfMemory;
    const storage = try a.alignedAlloc(u8, .of(p.Block), measure.used);
    errdefer a.free(storage);
    var copy = Copy{ .storage = storage };
    const owned = copy.event(event);
    return .{
        .epoch = epoch,
        .event = owned,
        .storage = storage,
        .display_truncated = copy.clipped,
        .allocator = a,
    };
}

const Copy = struct {
    storage: ?Storage = null,
    used: usize = 0,
    overflow: bool = false,
    clipped: bool = false,

    fn text(self: *Copy, src: []const u8) []const u8 {
        const start = self.used;
        self.used = std.math.add(usize, self.used, src.len) catch {
            self.overflow = true;
            return "";
        };
        if (self.storage) |buf| {
            @memcpy(buf[start..][0..src.len], src);
            return buf[start..][0..src.len];
        }
        return "";
    }

    fn field(self: *Copy, src: ?@import("../core/tool_preview.zig").Field) ?@import("../core/tool_preview.zig").Field {
        const value = src orelse return null;
        const before = self.used;
        const copied = self.text(value.text);
        return .{ .text = copied, .truncated = value.truncated or self.used - before < value.text.len };
    }

    fn block(self: *Copy, b: p.Block) p.Block {
        return switch (b) {
            .text => |s| .{ .text = self.text(s) },
            .reasoning => |s| .{ .reasoning = self.text(s) },
            .tool_call => |c| .{ .tool_call = .{ .id = self.text(c.id), .name = self.text(c.name), .arguments = self.text(c.arguments), .item_id = if (c.item_id) |s| self.text(s) else null } },
            .tool_result => |v| blk: {
                var c = v;
                c.call_id = self.text(v.call_id);
                c.text = self.text(v.text);
                break :blk .{ .tool_result = c };
            },
        };
    }

    fn event(self: *Copy, e: r.Event) r.Event {
        return switch (e) {
            .text => |s| .{ .text = self.text(s) },
            .reasoning => |s| .{ .reasoning = self.text(s) },
            .user_committed => |v| .{ .user_committed = .{ .id = v.id, .text = self.text(v.text) } },
            .tool_preview => |v| .{ .tool_preview = .{ .index = v.index, .arguments = self.text(v.arguments), .write_file = v.write_file, .argument_bytes = v.argument_bytes } },
            .tool_view => |v| blk: {
                var c = v;
                c.name = self.text(v.name);
                c.fields.path = self.field(v.fields.path);
                c.fields.command = self.field(v.fields.command);
                c.fields.action = self.field(v.fields.action);
                c.fields.topic = self.field(v.fields.topic);
                break :blk .{ .tool_view = c };
            },
            .batch_progress => |v| blk: {
                var c = v;
                const caption = @import("../util/batch_display.zig").caption(v.command);
                c.command = self.text(caption.command.slice());
                self.clipped = caption.clipped;
                break :blk .{ .batch_progress = c };
            },
            // Never carry a process-local Inbox pointer across the boundary.
            .permission => |v| .{ .permission = .{ .id = v.id, .tool_name = self.text(v.tool_name), .description = self.text(v.description) } },
            .tool_started => |v| blk: {
                var c = v;
                c.name = self.text(v.name);
                break :blk .{ .tool_started = c };
            },
            .tool_result => |v| blk: {
                var c = v;
                c.name = self.text(v.name);
                c.result.text = self.text(v.result.text);
                break :blk .{ .tool_result = c };
            },
            // The raw failure name is a wire slice; copy it with the event.
            .compaction_failed => |v| .{ .compaction_failed = .{ .err = v.err, .name = self.text(v.name) } },
            // Terminal values stay fixed and owned; never borrow from a
            // decoded JSON arena or coalesce as a body delta.
            .background_completed => |terminal| .{ .background_completed = terminal },
            .assistant_committed => |blocks| blk: {
                const n = blocks.len;
                self.used = std.math.mul(usize, n, @sizeOf(p.Block)) catch {
                    self.overflow = true;
                    break :blk .{ .assistant_committed = &.{} };
                };
                var dst: []p.Block = &.{};
                if (self.storage) |buf| dst = @as([*]p.Block, @ptrCast(buf.ptr))[0..n];
                for (blocks[0..n], 0..) |b, i| {
                    const cloned = self.block(b);
                    if (self.storage != null) dst[i] = cloned;
                }
                break :blk .{ .assistant_committed = dst };
            },
            else => e,
        };
    }
};

pub const QueuePreview = struct {
    id: u64 = 0,
    kind: QueueKind = .steering,
    text: []const u8 = "",
};

/// Borrowed owner snapshot. Every slice is client-owned and valid until the
/// adapter documents otherwise (normally until the next snapshot update); the
/// TUI copies what it keeps. No Runtime, socket or callback lives here.
pub const Snapshot = struct {
    background: @import("../core/background_status.zig").View = .{},
    tasks: @import("../core/subagent_status.zig").View = .{},
    suggestion: @import("../core/suggestion.zig").View = .{},
    available: bool = false,
    attached: bool = false,
    busy: bool = false,
    mode: ?r.State = null,
    task_kind: TaskKind = .prompt,
    session_id: ?[32]u8 = null,
    launcher_dir: ?[]const u8 = null,
    control_epoch: u64 = 0,
    queue_revision: u64 = 0,
    steering: usize = 0,
    follow_up: usize = 0,
    newest_id: ?u64 = null,
    newest_bytes: usize = 0,
    previews: []const QueuePreview = &.{},
    /// Startup user prompts for input recall; bounded by the owner and valid
    /// until the next snapshot rebuild.
    input_history: []const []const u8 = &.{},
};

pub const SavedSession = @import("../core/session_metadata.zig").SavedSession;

/// Only the project path is borrowed for the duration of `manage`.
pub const ResumeTarget = struct {
    id: [32]u8,
    project: ?[]const u8 = null,
    /// Display only. The full (project, id) remains the lookup key.
    title: @import("../core/session_metadata.zig").Title = .{},

    pub fn boundary(self: *const ResumeTarget, a: std.mem.Allocator) ![]u8 {
        if (self.title.len == 0) return std.fmt.allocPrint(a, "Restored session: {s}; " ++ prior_tools, .{&self.id});
        return std.fmt.allocPrint(a, "Restored session: {s} [{s}]; " ++ prior_tools, .{ self.title.text(), &self.id });
    }
};

pub const Manage = union(enum) {
    saved_sessions: void,
    background_jobs: void,
    new_session: void,
    change_directory: []const u8,
    @"resume": ResumeTarget,
};

/// Management result. `notice` is allocated with the allocator passed
/// to `manage` and freed by `Outcome.deinit`. `switched` asks the TUI to clear
/// the old display/approval/queue/input-history state and adopt the new epoch;
pub const Outcome = struct {
    restored: bool = false,
    notice: ?[]u8 = null,
    saved_sessions: ?[]SavedSession = null,
    background_jobs: ?[]@import("../core/background_status.zig").Job = null,
    switched: bool = false,

    pub fn deinit(self: *Outcome, a: std.mem.Allocator) void {
        if (self.notice) |value| a.free(value);
        if (self.saved_sessions) |value| @import("../core/session_metadata.zig").freeSavedSessions(a, value);
        if (self.background_jobs) |jobs| a.free(jobs);
        self.* = undefined;
    }
};

pub const VTable = struct {
    /// Stable address owned by the adapter; re-read every loop tick.
    snapshot_fn: *const fn (*anyopaque) *const Snapshot,
    /// Copy `text` before returning. Rejects while another task owns the session.
    submit_fn: *const fn (*anyopaque, u64, TaskKind, []const u8) anyerror!void,
    /// Next display event, or null. Ownership passes to the caller.
    poll_fn: *const fn (*anyopaque, std.mem.Allocator) anyerror!?Item,
    /// True only when poll can consume locally buffered data (an owned item or
    /// complete received frame), without socket I/O. Pure, nonblocking; lets the
    /// UI drain a bounded batch independently of the receive task.
    buffered_fn: ?*const fn (*anyopaque) bool = null,
    /// Nonblocking admission of an epoch-bound delivery prefix watermark.
    acknowledge_fn: ?*const fn (*anyopaque, u64, u64) anyerror!void = null,
    /// Nonblocking admission of one already-displayed inclusive range.
    /// `first == 0` is the prefix `[0, last]`. A missing callback stays
    /// Unsupported: it is never replaced by a cumulative ACK across a hole.
    acknowledge_range_fn: ?*const fn (*anyopaque, u64, u64, u64) anyerror!void = null,
    /// Cancel the current task only; the connection itself stays attached.
    cancel_fn: *const fn (*anyopaque, u64) anyerror!void,
    /// Cancel the current task and clear the pending queue for `revision`.
    cancel_clear_fn: *const fn (*anyopaque, u64, u64) anyerror!void,
    /// Suspend (`active=true`) or resume automatic claims while a local stop or
    /// approval modal owns the decision. Optional so unrelated adapters and
    /// fixtures keep compiling; without it the owner barrier stays local-only.
    set_confirming_fn: ?*const fn (*anyopaque, u64, bool) anyerror!void = null,
    /// Answer one approval id in the control epoch it was displayed in.
    approve_fn: *const fn (*anyopaque, u64, u64, r.Decision) anyerror!void,
    /// Queue steering/follow-up text for this epoch.
    enqueue_fn: *const fn (*anyopaque, u64, QueueKind, []const u8) anyerror!void,
    /// Withdraw one pending queue entry into caller-owned text, or null when it
    /// was already consumed.
    withdraw_fn: *const fn (*anyopaque, std.mem.Allocator, u64, u64) anyerror!?[]u8,
    /// Run a session-management request; the adapter owns path validation,
    /// attach/takeover epochs and close confirmation needs.
    manage_fn: *const fn (*anyopaque, std.mem.Allocator, Manage) anyerror!Outcome,
    /// Release this view/control without canceling the task. Called once when
    /// the TUI exits or the connection ends; must not fail or block forever.
    detach_fn: *const fn (*anyopaque) void,
};

pub const Client = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub fn snapshot(self: Client) *const Snapshot {
        return self.vtable.snapshot_fn(self.context);
    }
    pub fn submit(self: Client, epoch: u64, kind: TaskKind, text: []const u8) !void {
        try self.vtable.submit_fn(self.context, epoch, kind, text);
    }
    pub fn poll(self: Client, a: std.mem.Allocator) !?Item {
        return self.vtable.poll_fn(self.context, a);
    }
    pub fn buffered(self: Client) bool {
        const ready = self.vtable.buffered_fn orelse return false;
        return ready(self.context);
    }
    pub fn acknowledge(self: Client, epoch: u64, sequence: u64) !void {
        if (sequence == 0) return;
        if (self.vtable.acknowledge_range_fn) |range| {
            try range(self.context, epoch, 0, sequence);
            return;
        }
        const ack = self.vtable.acknowledge_fn orelse return error.Unsupported;
        try ack(self.context, epoch, sequence);
    }
    pub fn acknowledgeRange(self: Client, epoch: u64, first: u64, last: u64) !void {
        if (last == 0) return;
        if (first != 0 and first > last) return error.InvalidInput;
        const range = self.vtable.acknowledge_range_fn orelse return error.Unsupported;
        try range(self.context, epoch, first, last);
    }
    pub fn cancel(self: Client, epoch: u64) !void {
        try self.vtable.cancel_fn(self.context, epoch);
    }
    pub fn cancelClear(self: Client, epoch: u64, revision: u64) !void {
        try self.vtable.cancel_clear_fn(self.context, epoch, revision);
    }
    pub fn setConfirming(self: Client, epoch: u64, active: bool) !void {
        const set = self.vtable.set_confirming_fn orelse return error.Unsupported;
        try set(self.context, epoch, active);
    }
    pub fn approve(self: Client, epoch: u64, permission_id: u64, decision: r.Decision) !void {
        try self.vtable.approve_fn(self.context, epoch, permission_id, decision);
    }
    pub fn enqueue(self: Client, epoch: u64, kind: QueueKind, text: []const u8) !void {
        try self.vtable.enqueue_fn(self.context, epoch, kind, text);
    }
    pub fn withdraw(self: Client, a: std.mem.Allocator, epoch: u64, id: u64) !?[]u8 {
        return self.vtable.withdraw_fn(self.context, a, epoch, id);
    }
    pub fn manage(self: Client, a: std.mem.Allocator, request: Manage) !Outcome {
        return self.vtable.manage_fn(self.context, a, request);
    }
    pub fn detach(self: Client) void {
        self.vtable.detach_fn(self.context);
    }
};

/// Static text for this call's local error identity, never peer-supplied text.
pub fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.DefaultModelUnavailable, error.DefaultProviderUnavailable => "Model unavailable",
        error.UnknownModelContext => "Model context size is unknown",
        error.UnknownModelProtocol => "Model protocol is unknown",
        error.UnknownModelOutputCapacity => "Model output capacity is unknown",
        error.InvalidBudget, error.InvalidReasoningMap, error.IncompatibleModelProtocol, error.IncompatibleReasoningProtocol, error.UnsupportedAnthropicReasoning, error.ProviderEndpointMismatch => "Model configuration is incompatible",
        error.UnsupportedReasoningEffort, error.InvalidReasoningEffort => "Reasoning effort is not supported for this model",
        error.AuthStoreBusy => "Settings are locked; try again",
        error.AuthVersionConflict => "Settings changed; reload before retrying",
        error.ProviderNameConflict => "Provider alias already in use",
        error.AmbiguousProvider => "Multiple provider aliases match",
        error.ConfigurationUnavailable => "Cannot load settings; check config.json and its permissions",
        error.ProjectNotWritable => "Cannot create session files in project directory",
        error.InvalidCheckpoint, error.InvalidResumeLength, error.InvalidResumeMagic, error.InvalidResumeSelection, error.InvalidJson => "Invalid session checkpoint",
        error.InvalidResumeVersion, error.UnsupportedVersion => "Unsupported session checkpoint version",
        error.UnsafeResumeFile, error.CheckpointUnreadable => "Cannot read session checkpoint",
        error.ResumeReadOnly, error.ReadOnlyFileSystem => "Session storage is read-only",
        error.AccessDenied, error.PermissionDenied => "Permission denied",
        else => @errorName(err),
    };
}
