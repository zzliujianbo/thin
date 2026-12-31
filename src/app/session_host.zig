//! SessionHost: the single owner of one live Thin session.
//!
//! One process hosts exactly one `Session` (App + Runtime). The host owns the
//! display `Bridge`, the current `task.Job` and its `Future`, the only task
//! `Cancellation`, the `Inbox`, the controller epoch, approval routing,
//! submit-receipt deduplication and bounded display event/history rings.
//!
//! Threading contract:
//! - Every Session/App/Runtime/Inbox call happens on the host owner thread
//!   (the worker main loop). `dispatch` is called only from that thread.
//! - The Runtime producer thread only talks to the Bridge (existing contract).
//! - `pump` admits Bridge items only while bounded unacknowledged live
//!   retention has room. The owner continues polling controls while a slow or
//!   absent viewer backpressures the Runtime. IPC never reads live slices.
//! - Connection EOF revokes its controller epoch and pending browser login.
//!   It never cancels the conversation task or closes the Bridge.
//!
//! Wire semantics are documented in `.pi/daemon-backend-api.md`.

const std = @import("std");
const input_text = @import("../util/input_text.zig");
const session_events = @import("session_events.zig");
const Ring = session_events.Ring;
const LiveRing = session_events.LiveRing;
const Draft = session_events.Draft;
const DraftMark = session_events.DraftMark;
const DraftCut = session_events.DraftCut;
const firstSeqAfter = session_events.firstSeqAfter;

const r = @import("../core/runtime.zig");
const p = @import("../core/protocol.zig");
const checkpoint = @import("../core/checkpoint.zig");
const task = @import("../core/task.zig");
const inbox_mod = @import("../core/inbox.zig");
const settings_preferences = @import("../core/settings.zig");
const providers = @import("../core/providers.zig");
const ids = @import("session_id.zig");
const cli = @import("cli.zig");
const cfg = @import("../core/config.zig");
const fs = @import("../platform/filesystem.zig");
const resume_store = @import("resume_store.zig");

const Session = @import("session.zig").Session;
const bridge_mod = @import("../ui/bridge.zig");
const Bridge = bridge_mod.Bridge;
const tui = @import("../ui/tui.zig");

const activity = @import("../presentation/activity.zig");
const protocol = @import("../daemon/protocol.zig");
const codex_login = @import("../core/codex_login.zig");
const background_status = @import("../core/background_status.zig");

const Io = std.Io;

/// The anonymous `Job.kind` enum has no public declaration; recover its type.
pub const Owner = cli.WorkerOwner;

pub const Options = struct {
    /// Fixed project root for this worker; never changes after startup.
    project: []const u8,
    /// Authoritative session id (new session or resumed session).
    id: ids.Id,
    /// Resume an existing checkpoint of `id` instead of starting empty.
    @"resume": ?ids.Id = null,
    /// Read an old selection into a new empty session (same id as `id`).
    restore_selection: ?ids.Id = null,
    auto_refresh_models: bool = false,
    setup_only: bool = false,
    quota_fetch: ?@import("quota_refresh.zig").Fetch = null,
    owner: Owner = .daemon,
};

// ---------------------------------------------------------------------------
// Bounded display rings
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// Task bookkeeping
// ---------------------------------------------------------------------------

const Task = struct {
    job: *task.Job,
    future: std.Io.Future(void),
    joined: bool = false,
    id: u64,
    kind: protocol.TaskKind,
    /// Owned prompt; `job.prompt` borrows it and it outlives the join.
    prompt: []u8,
};

const ledger = @import("submission_ledger.zig");
const submitDigest = ledger.submitDigest;

const Controller = struct {
    epoch: u64,
    connection: u64,
    delivered: u64 = 0,
    /// The pending approval id displayed to this controller, if any.
    permission: ?u64 = null,
    /// Highest canonical position this controller's own direct submit already
    /// rendered locally. History-only rows at or below it are never echoed back
    /// to the same viewer; a later controller starts at zero and sees them.
    suppressed_history_through: u64 = 0,
};

/// Decision result of one dispatch call: the encoded frame plus nothing else.
/// All state changes are already committed when the frame is returned.
const dispatch_retry_initial_ms: u64 = 250;
const dispatch_retry_max_ms: u64 = 5_000;

pub const SessionHost = struct {
    allocator: std.mem.Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    project: []u8,
    owner: Owner,

    session: Session,
    connection: tui.Connection,
    bridge: Bridge,
    inbox: r.Inbox,
    /// The only task cancellation. Never a parent of any client token.
    cancel: p.Cancellation,

    task: ?Task = null,
    task_seq: u64 = 0,
    phase: ?r.State = null,
    context: ?r.ContextSnapshot = null,
    partial_text: Draft,
    partial_reasoning: Draft,
    /// Cumulative draft lengths after each text/reasoning event of the current
    /// (uncommitted) run, ordered by position. A fresh-viewer baseline uses
    /// this to cut its synthetic draft exactly at the ordered cutoff, so
    /// retained live deltas are not duplicated and retired ones are not lost.
    draft_marks: std.ArrayList(DraftMark) = .empty,
    /// False once a mark was dropped: the exact cut is unknown, so the baseline
    /// omits the draft and reports shortened history instead of guessing.
    draft_marks_exact: bool = true,

    events: LiveRing,
    history: Ring,
    // The first page of a cold checkpoint is available before any live
    // producer starts. It can travel in the baseline without a display ACK.
    startup_history_through: u64 = 0,
    /// Offset of the first ephemeral row in the current task's replay window.
    /// Ordered copies repair selective ACK holes; they are never checkpoints.
    batch_history_start: ?usize = null,
    tool_ordinals: @import("display_ordinals.zig").Ordinals = .{},
    /// User prompts retained for input recall, independent of display replay.
    /// Seeded from the restored checkpoint and appended on live submissions.
    input_history: std.ArrayList([]u8) = .empty,
    input_history_bytes: usize = 0,
    /// Tests only: lower the baseline byte budget; production uses the transport max.
    test_history_budget: ?usize = null,
    pending_event: ?struct { item: bridge_mod.Item, json: []u8 } = null,
    /// Bounded retry after a queued task fails to start; not a queue state.
    dispatch_retry_at_ms: u64 = 0,
    dispatch_retry_delay_ms: u64 = dispatch_retry_initial_ms,
    pending_terminal: ?r.Terminal = null,
    next_seq: u64 = 1,
    /// Display-only identity for canonical user rows; never authority.
    next_user_id: u64 = 0,

    epoch_seq: u64 = 0,
    controller: ?Controller = null,
    /// Cached pending approval id (Bridge remains authoritative).
    pending_permission: ?u64 = null,
    /// Owned copy of the pending approval detail. A reconnecting viewer must
    /// see the real tool and description before deciding; an empty placeholder
    /// is never replayed as if it were the original request.
    pending_name: ?[]u8 = null,
    pending_desc: ?[]u8 = null,

    submissions: ledger.Ledger = .{},

    closing: bool = false,
    saved_on_shutdown: bool = false,
    fatal: ?anyerror = null,
    reset_failed: ?anyerror = null,
    /// Owner-only non-event changes, consumed by read-only subscriptions.
    view_revision: u64 = 0,
    // Setup has no watch. A change since its last settings/poll reply needs
    // one settings publication; worker subscriptions use view_revision only.
    setup_quota_dirty: bool = false,

    pub fn init(a: std.mem.Allocator, io: Io, environ: *const std.process.Environ.Map, options: Options) !*SessionHost {
        if (!ids.valid(options.id)) return error.InvalidArguments;
        // Only a resume is required to keep its own identity. A restored
        // selection deliberately reads an OLD source id into a NEW session id.
        if (options.@"resume") |resume_id| if (!std.mem.eql(u8, &resume_id, &options.id)) return error.InvalidArguments;
        if (options.@"resume" != null and options.restore_selection != null) return error.InvalidArguments;

        const project = try a.dupe(u8, options.project);
        errdefer a.free(project);

        // Allocate the stable host first: the Runtime stores a permanent Host
        // pointer, so the Bridge must exist before Session.init binds it.
        const host = try a.create(SessionHost);
        errdefer a.destroy(host);
        host.* = .{
            .allocator = a,
            .io = io,
            .environ = environ,
            .project = project,
            .owner = options.owner,
            .session = undefined,
            .connection = undefined,
            .bridge = undefined,
            .inbox = .{},
            .cancel = .{},
            .events = .{ .allocator = a },
            .history = .{ .allocator = a },
            .partial_text = .{ .allocator = a },
            .partial_reasoning = .{ .allocator = a },
        };
        host.bridge = Bridge.init(a, io, &host.cancel);
        errdefer host.bridge.deinit();

        // Prove single-owner startup before creating a new session, and KEEP the
        // lease for the whole session lifetime. A transient check would let a
        // second worker activate between the probe and the first save.
        var preflight: ?resume_store.Lease = null;
        defer if (preflight) |*lease| lease.deinit();
        if (options.@"resume" == null) {
            var root = try fs.Root.open(a, io, project);
            defer root.deinit();
            preflight = resume_store.Lease.create(&root, options.id) catch |err| switch (err) {
                error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem, error.FileSystemError, error.NotDir, error.UnsafeLogDirectory, error.UnsafeLogIgnore => return error.ProjectNotWritable,
                else => return err,
            };
        }

        var source: Session.StartupSource = .other;
        host.session = Session.initWithOptions(a, io, environ, project, host.bridge.host(), .{
            .session_id = options.id,
            .resume_session = options.@"resume",
            .require_writable_resume = true,
            .restore_selection = options.restore_selection,
            .auto_refresh_models = options.auto_refresh_models,
            .setup_only = options.setup_only,
            .quota_fetch = options.quota_fetch,
            .startup_source = &source,
        }) catch |err| return classifyStartup(source, err);
        errdefer host.session.deinit();
        if (host.session.resume_lease == null) {
            // Transfer the already-held write lease to the Session so the first
            // checkpoint save reuses it instead of racing for the same inode.
            host.session.resume_lease = preflight;
            preflight = null;
        }
        host.connection = host.session.connection();
        host.attachInbox();
        host.context = host.connection.current().initial_context;
        // Startup-only canonical history: this is the single safe point before
        // any producer exists. It is copied into the owned display ring so a
        // remote frontend sees restored checkpoints without ever reading live
        // Runtime slices, native replay or configuration.
        if (host.connection.initial_history_fn) |history| host.seedHistory(history(host.connection.context), host.session.displayStats(), host.session.turnStats());
        host.startup_history_through = host.startupHistoryThrough();
        return host;
    }

    /// Classify at the source, never from the triggering command. Restoring a
    /// valid archive can still fail on a malformed global configuration.
    fn classifyStartup(source: Session.StartupSource, err: anyerror) anyerror {
        switch (err) {
            error.OutOfMemory, error.Canceled, error.Cancelled, error.SystemResources => return err,
            else => {},
        }
        return switch (source) {
            .settings => if (err == error.AuthStoreBusy) err else error.ConfigurationUnavailable,
            .checkpoint_format => switch (err) {
                error.InvalidResumeLength, error.InvalidResumeMagic, error.InvalidResumeVersion, error.InvalidResumeSelection, error.InvalidJson, error.UnsupportedVersion => err,
                else => error.InvalidCheckpoint,
            },
            .checkpoint_file => switch (err) {
                error.ResumeNotFound, error.SelectionNotFound, error.UnsafeResumeFile, error.InvalidResumeLength, error.ReadOnlyFileSystem, error.SessionInUse => err,
                else => error.CheckpointUnreadable,
            },
            .other => err,
        };
    }

    /// Runtime owns a pointer to this stable Inbox for its whole lifetime.
    fn attachInbox(self: *SessionHost) void {
        if (self.session.app) |app| {
            app.runtime.inbox = &self.inbox;
        }
    }

    /// Reload callbacks and display context at an owner-thread idle safe point.
    fn refreshConnection(self: *SessionHost) void {
        // A task may exist before busy is set or after it is cleared; only the
        // joined/cleared task guarantees that Runtime fields are safe to read.
        if (self.task != null) return;
        if (self.session.app) |app| if (app.runtime.busy.load(.acquire)) return;
        self.connection = self.session.connection();
        self.attachInbox();
        self.context = if (self.session.app) |app|
            app.runtime.contextSnapshot()
        else
            self.connection.current().initial_context;
    }

    fn now(self: *SessionHost) u64 {
        const value = Io.Clock.awake.now(self.io).toMilliseconds();
        return if (value < 0) 0 else @intCast(value);
    }

    // -----------------------------------------------------------------------
    // Bridge pump
    // -----------------------------------------------------------------------

    /// Admit one completion only after its full encoded event is retained.
    /// The Session is the sole consumer and peek/take are owner-thread calls;
    /// no second producer touches the Runtime Bridge. On allocation failure or
    /// backpressure the queue head and stream sequence remain unchanged.
    const Admission = enum { admitted, empty, unavailable };

    /// Retain the exact copied completion before retiring its source job.
    /// Another job may finish after peek; never take an unspecified head.
    fn admitBackgroundCompletion(self: *SessionHost, source: anytype) Admission {
        const terminal = source.peekBackgroundCompletion() orelse return .empty;
        const event: r.Event = .{ .background_completed = terminal };
        const json = protocol.encodeEventMeta(self.allocator, event, .{}) catch return .unavailable;
        self.commitObserved(event, json) catch |err| {
            self.allocator.free(json);
            if (err != error.OutOfMemory) self.fatal = err;
            return .unavailable;
        };
        source.takeBackgroundCompletion(terminal.id);
        return .admitted;
    }

    /// Give already queued Bridge events priority, but don't wait for the
    /// foreground task to finish before publishing an independent completion.
    pub fn pump(self: *SessionHost, now_ms: u64) void {
        while (true) {
            if (self.pending_event == null) {
                const item = self.bridge.pop() orelse break;
                if (p.stream_probe) |probe| if (item.event == .text) probe.mark(.owner, item.event.text);
                const meta = protocol.EventMeta{ .tool_ordinal = self.tool_ordinals.observe(item.event), .truncated = item.display_truncated, .canonical_complete = item.canonical_complete };
                const json = protocol.encodeEventMeta(self.allocator, item.event, meta) catch |err| {
                    var owned = item;
                    owned.deinit();
                    self.fatal = err;
                    return;
                };
                self.pending_event = .{ .item = item, .json = json };
            }
            const pending = &self.pending_event.?;
            self.commitObserved(pending.item.event, pending.json) catch |err| {
                self.fatal = err;
                return;
            };
            pending.item.deinit();
            self.pending_event = null;
        }
        self.reapTask();
        self.session.pollSuggestions();
        if (!self.closing and self.session.pollQuota()) {
            self.view_revision +%= 1;
            self.setup_quota_dirty = self.session.setup_only;
        }
        if (self.pending_terminal == null and self.pending_event == null) {
            for (0..64) |_| {
                if (self.admitBackgroundCompletion(&self.session) != .admitted) break;
            }
        }
        // A completed login may reload configuration only after the primary
        // owner has fully joined, not merely after runtime.busy went false.
        if (self.task == null) _ = self.session.pollCodexLogin() catch false;
        self.dispatchNext(now_ms);
    }

    /// Start one accepted queued (steering/follow-up) message when this host is
    /// idle. Mirrors the local TUI lease transaction: claim, start, commit; a
    /// failed start restores the entry and backs off so nothing is silently
    /// dropped or replayed. Remote clients never launch jobs.
    fn dispatchNext(self: *SessionHost, now_ms: u64) void {
        if (self.closing or self.fatal != null or now_ms < self.dispatch_retry_at_ms) return;
        if (self.task != null or self.pending_event != null or self.pending_terminal != null) return;
        if (self.session.readyApp() == null or self.session.read_only) return;
        if (self.session.app) |app| if (app.runtime.busy.load(.acquire) or app.runtime.poisoned) return;
        const lease = self.inbox.claimNext() orelse {
            self.dispatch_retry_at_ms = 0;
            self.dispatch_retry_delay_ms = dispatch_retry_initial_ms;
            return;
        };
        _ = self.startTask(.prompt, lease.text) catch {
            self.inbox.restore(lease);
            self.dispatch_retry_at_ms = now_ms +| self.dispatch_retry_delay_ms;
            self.dispatch_retry_delay_ms = @min(self.dispatch_retry_delay_ms * 2, dispatch_retry_max_ms);
            return;
        };
        if (self.inbox.commit(lease)) |value| {
            var entry = value;
            // Queued input was never rendered by a direct submit, so publish
            // exactly one canonical user row for live/remote views.
            self.noteQueuedUser(entry.id, entry.text);
            entry.deinit();
            self.dispatch_retry_at_ms = 0;
            self.dispatch_retry_delay_ms = dispatch_retry_initial_ms;
        } else {
            self.inbox.restore(lease);
            self.dispatch_retry_at_ms = now_ms +| self.dispatch_retry_delay_ms;
            self.dispatch_retry_delay_ms = @min(self.dispatch_retry_delay_ms * 2, dispatch_retry_max_ms);
        }
    }

    /// Canonical history row for a queued/steering message actually committed by
    /// the Runtime (also delivered live, exactly once).
    fn noteQueuedUser(self: *SessionHost, id: u64, text: []const u8) void {
        self.appendInputHistory(text);
        const meta = protocol.EventMeta{ .tool_ordinal = self.tool_ordinals.last };
        const event: r.Event = .{ .user_committed = .{ .id = id, .text = text } };
        const seq = self.takeSeq();
        const encoded = protocol.encodeEventMeta(self.allocator, event, meta) catch |err| {
            self.fatal = err;
            return;
        };
        self.events.push(seq, encoded) catch |err| {
            self.allocator.free(encoded);
            self.fatal = err;
            return;
        };
        self.pushHistory(seq, event, meta);
    }

    /// Directly submitted text was already shown by the submitting frontend, so
    /// it is recorded in canonical history only: no event echo, no duplicate UI
    /// row. Runtime does not emit user_committed for the initial append.
    fn noteSubmittedUser(self: *SessionHost, text: []const u8) u64 {
        self.appendInputHistory(text);
        self.next_user_id +%= 1;
        if (self.next_user_id == 0) self.next_user_id = 1;
        const meta = protocol.EventMeta{ .tool_ordinal = self.tool_ordinals.last };
        const event: r.Event = .{ .user_committed = .{ .id = self.next_user_id, .text = text } };
        const seq = self.takeSeq();
        self.pushHistory(seq, event, meta);
        return seq;
    }

    fn pushHistory(self: *SessionHost, seq: u64, event: r.Event, meta: protocol.EventMeta) void {
        const copy = protocol.encodeEventMeta(self.allocator, event, meta) catch |err| {
            self.fatal = err;
            return;
        };
        self.history.pushEvent(seq, copy, event) catch |err| {
            self.allocator.free(copy);
            self.fatal = err;
        };
    }

    fn observe(self: *SessionHost, event: r.Event, display_truncated: bool, canonical_complete: bool) void {
        const meta = protocol.EventMeta{ .tool_ordinal = self.tool_ordinals.observe(event), .truncated = display_truncated, .canonical_complete = canonical_complete };
        const encoded = protocol.encodeEventMeta(self.allocator, event, meta) catch |err| {
            self.fatal = err;
            return;
        };
        self.commitObserved(event, encoded) catch |err| {
            self.allocator.free(encoded);
            self.fatal = err;
        };
    }

    /// Exact draft boundary for the ordered cutoff. See `DraftMark`.
    fn recordDraftMark(self: *SessionHost, seq: u64) void {
        self.draft_marks.append(self.allocator, .{
            .seq = seq,
            .text = self.partial_text.buf.items.len,
            .reasoning = self.partial_reasoning.buf.items.len,
        }) catch |err| {
            self.draft_marks_exact = false;
            self.draft_marks.clearRetainingCapacity();
            self.fatal = err;
        };
    }

    fn resetDraftMarks(self: *SessionHost) void {
        self.draft_marks.clearRetainingCapacity();
        self.draft_marks_exact = true;
    }

    /// Keep one floor mark at or below the contiguous watermark plus every mark
    /// above it; a baseline can only cut at or after that floor.
    fn pruneDraftMarks(self: *SessionHost) void {
        const marks = self.draft_marks.items;
        var drop: usize = 0;
        while (drop + 1 < marks.len and marks[drop + 1].seq <= self.events.reclaimed_through) : (drop += 1) {}
        if (drop != 0) {
            std.mem.copyForwards(DraftMark, marks[0 .. marks.len - drop], marks[drop..]);
            self.draft_marks.items.len = marks.len - drop;
        }
    }

    /// Cumulative draft lengths at `cutoff`, or null when an overflow made the
    /// exact boundary unknown.
    fn draftCut(self: *const SessionHost, cutoff: u64) ?DraftCut {
        if (!self.draft_marks_exact) return null;
        var text: usize = 0;
        var reasoning: usize = 0;
        for (self.draft_marks.items) |mark| {
            if (mark.seq > cutoff) break;
            text = mark.text;
            reasoning = mark.reasoning;
        }
        return .{ .text = text, .reasoning = reasoning };
    }

    fn commitObserved(self: *SessionHost, event: r.Event, encoded: []u8) !void {
        const seq = self.next_seq;
        try self.events.push(seq, encoded);
        self.events.items.items[self.events.items.items.len - 1].batch_row = event == .batch_progress;
        _ = self.takeSeq();
        // Body deltas already travel on the ordered event stream. Re-encoding
        // an otherwise unchanged snapshot after every chunk creates barriers
        // between appendable text runs and adds needless work at both ends.
        switch (event) {
            // The background count is sampled by watchStamp independently of
            // this retained notification (including when admission must retry).
            .text, .reasoning, .batch_progress, .background_completed, .retry_progress => {},
            else => self.view_revision +%= 1,
        }
        switch (event) {
            .state => |phase| self.phase = phase,
            .context_snapshot => |snapshot| self.context = snapshot,
            .permission => |permission| self.setPending(permission.id, permission.tool_name, permission.description),
            .permission_cleared => |id| {
                if (self.pending_permission == id) self.clearPending();
            },
            .text => |bytes| self.partial_text.append(bytes) catch |err| {
                self.fatal = err;
            },
            .reasoning => |bytes| self.partial_reasoning.append(bytes) catch |err| {
                self.fatal = err;
            },
            .assistant_committed => {
                self.partial_text.reset();
                self.partial_reasoning.reset();
            },
            .tool_started, .finished => {
                self.partial_text.reset();
                self.partial_reasoning.reset();
            },
            // UI-only completion: never changes the primary task, draft,
            // approval state or model-visible history.
            .background_completed => {},
            .usage => |usage| {
                if (self.context) |snapshot| {
                    const total = usage.value.total();
                    self.context = .{ .tokens = total orelse 0, .limit = snapshot.limit, .known = total != null, .estimated = total orelse snapshot.estimated };
                }
            },
            else => {},
        }
        switch (event) {
            .text, .reasoning => self.recordDraftMark(seq),
            .assistant_committed, .tool_started, .finished => self.resetDraftMarks(),
            else => {},
        }

        // Stored events carry no controller epoch: the page decides which view
        // epoch an event is displayed under. Replaying old history after a
        // takeover must not look like a stale control epoch.
        defer if (event == .finished) self.clearBatchHistory();
        if (event == .batch_progress or canonicalForHistory(event)) {
            // A cut canonical array (block limit) stays marked incomplete, so
            // the remote TUI never treats it as the final answer.
            const copy = self.allocator.dupe(u8, encoded) catch |err| {
                self.fatal = err;
                return;
            };
            self.history.pushEvent(seq, copy, event) catch |err| {
                self.allocator.free(copy);
                self.fatal = err;
                return;
            };
            if (event == .batch_progress) {
                const index = self.history.items.items.len - 1;
                self.history.items.items[index].batch_row = true;
                if (self.batch_history_start == null) self.batch_history_start = index;
            }
        }
    }

    /// Drop only the current task's ephemeral history copies. Outstanding
    /// live entries remain ordered until the viewer acknowledges them.
    fn clearBatchHistory(self: *SessionHost) void {
        var keep = self.batch_history_start orelse return;
        for (self.history.items.items[keep..]) |entry| {
            if (entry.batch_row) {
                self.allocator.free(entry.json);
            } else {
                self.history.items.items[keep] = entry;
                keep += 1;
            }
        }
        self.history.items.items.len = keep;
        self.batch_history_start = null;
    }

    /// Owned copy of the approval detail plus id. The Bridge stays the
    /// authority for whether this id can still be answered.
    fn setPending(self: *SessionHost, id: u64, tool_name: []const u8, description: []const u8) void {
        self.clearPending();
        self.pending_permission = id;
        self.pending_name = self.allocator.dupe(u8, tool_name) catch null;
        self.pending_desc = self.allocator.dupe(u8, description) catch null;
        if (self.pending_name == null or self.pending_desc == null) {
            // Without the real detail a reconnect cannot show what it approves.
            self.clearPending();
            self.fatal = error.OutOfMemory;
        }
    }

    fn clearPending(self: *SessionHost) void {
        if (self.pending_name) |value| self.allocator.free(value);
        if (self.pending_desc) |value| self.allocator.free(value);
        self.pending_name = null;
        self.pending_desc = null;
        self.pending_permission = null;
    }

    fn takeSeq(self: *SessionHost) u64 {
        const seq = self.next_seq;
        self.next_seq +%= 1;
        if (self.next_seq == 0) self.next_seq = 1;
        return seq;
    }

    fn reapTask(self: *SessionHost) void {
        if (self.task == null) return;
        const owned = &self.task.?;
        if (!owned.job.done.load(.acquire)) return;

        if (self.pending_terminal == null) {
            if (!owned.joined) {
                owned.future.await(self.io);
                owned.joined = true;
            }
            // Last events may have been enqueued between pump's empty pop and
            // the producer setting done. Deliver them BEFORE finished/reset.
            if (self.bridge.hasQueued()) return;
            self.pending_terminal = self.bridge.takeTerminal() orelse (owned.job.result() catch |err| r.Terminal{ .status = .failed, .detail = err });
        }
        owned.job.runtime.reconcileJoinedRetry(&self.pending_terminal.?, &self.cancel);
        const terminal = self.pending_terminal.?;
        const json = protocol.encodeEventMeta(self.allocator, .{ .finished = terminal }, .{}) catch |err| {
            self.fatal = err;
            return;
        };
        // A completion is an ordered transcript event, not synthetic idle state.
        // The same sequence belongs to history or the next live page at any cutoff.
        self.commitObserved(.{ .finished = terminal }, json) catch |err| {
            self.allocator.free(json);
            self.fatal = err;
            return;
        };
        self.pending_terminal = null;
        self.phase = null;
        self.clearPending();
        if (terminal.detail) |detail| if (detail == error.CleanupFailed) {
            self.fatal = error.CleanupFailed;
        };
        if (self.session.app) |app| if (app.runtime.poisoned) {
            self.fatal = error.UnsafeToContinue;
        };

        if (terminal.status == .success and !self.closing and self.fatal == null and !self.cancel.isRequested()) {
            if (owned.job.suggestionQuestion()) |question| self.session.promptSucceeded(question);
        }
        self.session.finishOwnerTask();
        self.allocator.free(owned.prompt);
        self.allocator.destroy(owned.job);
        self.task = null;
        // Reuse the bridge for the next task. Bridge.reset refuses while any
        // emit/authorize call is still active or an item is outstanding; the
        // join above plus the full drain make that transient. Retry next pump.
        self.bridge.reset() catch |err| {
            self.reset_failed = err;
            return;
        };
        self.reset_failed = null;
    }

    const max_input_history_entries: usize = 256;
    const max_input_history_bytes: usize = 1024 * 1024;

    /// Keep a bounded user prompt list for input recall. This is deliberately
    /// independent of the display-history byte window: a    /// resumed frontend must still be able to recall prompts whose tool rows
    /// were too old to replay.
    fn appendInputHistory(self: *SessionHost, text: []const u8) void {
        if (text.len == 0 or text.len > max_input_history_bytes or
            std.mem.findScalar(u8, text, 0) != null or !std.unicode.utf8ValidateSlice(text))
            return;
        if (!input_text.historyPrompt(text)) return;
        if (self.input_history.items.len >= max_input_history_entries) {
            const oldest = self.input_history.orderedRemove(0);
            self.input_history_bytes -|= oldest.len;
            self.allocator.free(oldest);
        }
        while (self.input_history.items.len != 0 and self.input_history_bytes + text.len > max_input_history_bytes) {
            const oldest = self.input_history.orderedRemove(0);
            self.input_history_bytes -|= oldest.len;
            self.allocator.free(oldest);
        }
        const owned = self.allocator.dupe(u8, text) catch return;
        self.input_history.append(self.allocator, owned) catch {
            self.allocator.free(owned);
            return;
        };
        self.input_history_bytes += owned.len;
    }

    const ReplayedOperations = struct {
        const FileOps = @import("../util/line_stats.zig").FileOps;
        files: FileOps = .{},
        successes: u32 = 0,
        possible_starts: u32 = 0,

        fn observe(self: *@This(), name: []const u8, result: p.ToolResult) void {
            if (result.denied) return;
            const interruption = if (result.is_error) p.ToolResult.interruptionText(result.text) else null;
            if (interruption == .skipped or interruption == .not_started) return;
            // Preparation errors also produce a receipt, without starting a
            // tool. An error alone cannot establish which boundary failed.
            self.possible_starts +|= 1;
            if (result.is_error or result.canceled) return;
            self.successes +|= 1;
            self.files.noteSuccess(name);
        }

        fn counts(self: @This(), starts: u32, compacted_prefix: bool) FileOps {
            if (starts < self.successes or starts > self.possible_starts) return .{};
            // Only the first retained turn can straddle a compaction cut.
            // Extra receipts there could conceal missing earlier operations.
            if (compacted_prefix and starts != self.possible_starts) return .{};
            return self.files;
        }
    };

    /// Convert startup canonical messages into owned display rows. Native
    /// replay, configuration and credentials never cross this conversion.
    fn seedHistory(self: *SessionHost, messages: []const p.Message, stats: []const checkpoint.ToolStat, turns: []const checkpoint.TurnStat) void {
        const recovery = if (self.session.app) |app| app.runtime.savedRecovery() else null;
        var user_id: u64 = 0;
        var tool_id: u64 = 0;
        var ordinal: u64 = 0;
        var text_buf = std.ArrayList(u8).empty;
        defer text_buf.deinit(self.allocator);
        var turn: usize = 0;
        var operations: ReplayedOperations = .{};
        const compacted = @import("../core/context.zig").hasSummaryPrefix(messages);
        for (0..messages.len + 1) |index| {
            // Inclusive: zero-message turns, consecutive completions at the
            // same boundary, and a final completion after the last message.
            while (turn < turns.len and turns[turn].after_messages == index) : (turn += 1) {
                const saved = turns[turn];
                const resumable = turn + 1 == turns.len and index == messages.len and saved.status == .failed and
                    !self.session.read_only and recovery != null and recovery != .unavailable;
                if (!self.seedEvent(.{
                    .finished = .{
                        .status = saved.status,
                        .archived_summary = true,
                        .retry_available = resumable,
                        .connection_lost = resumable and recovery == .connection_lost,
                        .files_edited = saved.files_edited,
                        .file_ops = operations.counts(saved.tool_calls, compacted and turn == 0),
                        .metrics = saved.metrics orelse .{},
                        .tool_calls = saved.tool_calls,
                        .duration_ms = saved.duration_ms,
                    },
                }, null)) return;
                ordinal = 0;
                operations = .{};
            }
            if (index == messages.len) break;
            // Only a measured interval can distinguish steering from the next
            // ordinary user turn. The preceding end alone cannot prove a start
            // (old checkpoints, or a missed terminal statistic).
            const start = if (turn < turns.len) turns[turn].before_messages else null;
            if (start == index) ordinal = 0; // /retry has no opening user message.
            const message = messages[index];
            switch (message.role) {
                .context => continue,
                .user => {
                    if (message.origin == .review_instruction) {
                        ordinal = 0;
                        continue;
                    }
                    if (start == null or index < start.?) ordinal = 0; // Unattributed history: legacy per-user replay.
                    text_buf.clearRetainingCapacity();
                    for (message.blocks) |block| {
                        const text = switch (block) {
                            .text => |value| value,
                            else => continue,
                        };
                        if (text_buf.items.len != 0) text_buf.append(self.allocator, '\n') catch |err| {
                            self.fatal = err;
                            return;
                        };
                        text_buf.appendSlice(self.allocator, text) catch |err| {
                            self.fatal = err;
                            return;
                        };
                    }
                    if (text_buf.items.len == 0) continue;
                    user_id +%= 1;
                    if (user_id == 0) user_id = 1;
                    if (!self.seedEvent(.{ .user_committed = .{ .id = user_id, .text = text_buf.items } }, ordinal)) return;
                    self.appendInputHistory(text_buf.items);
                },
                .assistant => {
                    if (message.blocks.len == 0) continue;
                    if (!self.seedEvent(.{ .assistant_committed = message.displayBlocks() }, null)) return;
                },
                // One saved result becomes one tool_result row. Replaying it as
                // assistant text would drop the tool line entirely, because only
                // text blocks reach the transcript. Args are already seeded by
                // the preceding assistant tool_call, so captions stay exact.
                .tool => for (message.blocks) |block| switch (block) {
                    .tool_result => |result| {
                        tool_id +%= 1;
                        if (tool_id == 0) tool_id = 1;
                        const call = seededToolCall(messages, index, result.call_id);
                        // Only attribute results with a known turn boundary.
                        // Never infer counts from prose, ordinals or paths.
                        if (start != null and index >= start.?) {
                            if (call) |c| operations.observe(c.name, result);
                        }
                        const panel = if (call) |c| r.panelToolKind(c.name) else null;
                        // Panel successes are already represented by the task view.
                        // A child failure still needs a notice, without an ordinal.
                        if (panel == .todo or (panel != null and !result.is_error and !result.denied and !result.canceled)) continue;
                        const batch = @import("../util/batch_display.zig");
                        const project_batch = if (call) |c| message.origin != .local_command and (batch.isBatchCall(self.allocator, c) catch |err| {
                            self.fatal = err;
                            return;
                        }) else false;
                        const safe = if (project_batch) batch.project(self.allocator, result.text) catch |err| {
                            self.fatal = err;
                            return;
                        } else null;
                        defer if (safe) |bytes| self.allocator.free(bytes);
                        if (panel == null) ordinal += 1;
                        if (!self.seedEvent(.{ .tool_result = .{
                            .id = tool_id,
                            .name = if (call) |c| c.name else "",
                            .local = message.origin == .local_command,
                            .result = .{
                                .text = safe orelse result.text,
                                .is_error = result.is_error,
                                .denied = result.denied,
                                .canceled = result.canceled,
                                .truncated = result.truncated,
                                .file_stats = seededFileStats(stats, result.call_id),
                                .duration_ms = if (project_batch) result.batch_duration_ms else null,
                            },
                        } }, if (panel == null) ordinal else null)) return;
                    },
                    else => {},
                },
            }
        }
    }

    // Called once before live delivery. Admission waits for the baseline;
    // include a bounded prefix so the first draw has conversation rows.
    // Leave room for synthetic state and page through the rest in order.
    fn startupHistoryThrough(self: *const SessionHost) u64 {
        var through: u64 = 0;
        var remaining: usize = protocol.max_response / 2;
        const entries = self.history.items.items;
        for (entries[0..@min(entries.len, protocol.max_events)]) |entry| {
            const need = entry.json.len + 1 + protocol.Out.summaryHintSize(true);
            if (need > remaining) break;
            remaining -= need;
            through = entry.seq;
        }
        return through;
    }

    /// The paired historical call, only for display projection.
    fn seededToolCall(messages: []const p.Message, index: usize, call_id: []const u8) ?p.ToolCall {
        for (messages[0..index]) |prior| for (prior.blocks) |candidate| {
            if (candidate == .tool_call and std.mem.eql(u8, candidate.tool_call.id, call_id)) return candidate.tool_call;
        };
        return null;
    }

    /// Saved `~M +A -D` counters for one call, or null when the history carries
    /// none. Display only: a stale id never becomes a row.
    fn seededFileStats(stats: []const checkpoint.ToolStat, call_id: []const u8) ?@import("../util/line_stats.zig").File {
        for (stats) |stat| {
            if (!std.mem.eql(u8, stat.call_id, call_id)) continue;
            if (stat.added == 0 and stat.removed == 0) return null;
            return .{ .changes = .{ .modified = stat.modified, .added = stat.added, .removed = stat.removed } };
        }
        return null;
    }

    fn seedEvent(self: *SessionHost, event: r.Event, ordinal: ?u64) bool {
        const meta = protocol.EventMeta{ .tool_ordinal = ordinal, .truncated = false, .canonical_complete = true };
        const seq = self.takeSeq();
        const encoded = protocol.encodeEventMeta(self.allocator, event, meta) catch |err| {
            self.fatal = err;
            return false;
        };
        self.history.pushEvent(seq, encoded, event) catch |err| {
            self.allocator.free(encoded);
            self.fatal = err;
            return false;
        };
        return true;
    }

    fn canonicalForHistory(event: r.Event) bool {
        return switch (event) {
            .user_committed, .assistant_committed, .tool_started, .tool_result, .fallback, .compacted, .compaction_failed, .compaction_skipped, .finished => true,
            else => false,
        };
    }

    // -----------------------------------------------------------------------
    // Controller epoch
    // -----------------------------------------------------------------------

    fn controllerFor(self: *SessionHost, connection_id: u64) ?*Controller {
        // Capture the payload by pointer so this returns the real field address
        // instead of a temporary copy.
        if (self.controller) |*controller| {
            if (controller.connection != connection_id) return null;
            return controller;
        }
        return null;
    }

    fn requireControl(self: *SessionHost, connection_id: u64, epoch: u64) !void {
        const controller = self.controllerFor(connection_id) orelse return error.StaleControl;
        if (controller.epoch != epoch) return error.StaleControl;
    }

    /// A view was revoked (EOF or explicit detach). Never touches the task.
    pub fn disconnected(self: *SessionHost, connection_id: u64) void {
        if (self.controller) |controller| {
            if (controller.connection != connection_id) return;
            self.session.retireControllerFeedback();
            self.session.closeQuick();
            // The private browser rendezvous belongs to this control epoch.
            // A replacement controller must never complete its predecessor's login.
            const login = self.session.codexLoginView();
            if (login.status == .pending) self.session.cancelCodexLogin(login.generation) catch {};
            // An EOF must release the confirmation barrier: otherwise automatic
            // claims stay suspended with nobody left to confirm or resume.
            self.inbox.pauseClaims(false);
            self.controller = null;
        }
    }

    pub fn isClosing(self: *SessionHost) bool {
        return self.closing;
    }

    // -----------------------------------------------------------------------
    // Task lifecycle used by dispatch
    // -----------------------------------------------------------------------

    fn ensureIdle(self: *SessionHost) !void {
        if (self.task != null or self.pending_event != null or self.pending_terminal != null) return error.Busy;
        if (self.session.app) |app| if (app.runtime.busy.load(.acquire)) return error.Busy;
        if (self.reset_failed != null) return error.Busy;
    }

    fn startTask(self: *SessionHost, kind: protocol.TaskKind, text: []const u8) !u64 {
        try self.ensureIdle();
        if (self.fatal != null) return error.Unavailable;
        const app = self.session.readyApp() orelse return error.Unavailable;
        if (self.session.read_only) return error.Unavailable;
        if (kind == .retry) {
            if (text.len != 0) return error.InvalidInput;
            if (!app.runtime.canRetry()) return error.NoRetryAvailable;
        }
        // Refresh the observer/Inbox attachment at the idle safe point before
        // the Runtime worker exists for this task.
        self.refreshConnection();
        self.bridge.reset() catch return error.Busy;

        const prompt = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(prompt);
        const job = try self.allocator.create(task.Job);
        errdefer self.allocator.destroy(job);
        job.* = .{
            .runtime = &app.runtime,
            .cancel = &self.cancel,
            .prompt = prompt,
            .kind = kind.toRuntime(),
        };
        try self.session.beginOwnerTask();
        errdefer self.session.finishOwnerTask();
        const future = try std.Io.concurrent(self.io, task.Job.run, .{job});
        self.tool_ordinals = .{};
        self.task_seq +%= 1;
        if (self.task_seq == 0) self.task_seq = 1;
        self.task = .{ .job = job, .future = future, .id = self.task_seq, .kind = kind, .prompt = prompt };
        self.phase = .calling_model;
        return self.task_seq;
    }

    /// Cancel and join every owned task/job, then publish the final checkpoint.
    /// Idempotent; a second call after a successful shutdown returns immediately.
    pub fn shutdown(self: *SessionHost) !void {
        if (self.closing) return;
        self.session.closeCodexLogin();
        if (self.task) |*owned| {
            self.cancel.cancel();
            if (!owned.joined) owned.future.await(self.io);
            self.session.finishOwnerTask();
            _ = self.bridge.takeTerminal();
            self.allocator.free(owned.prompt);
            self.allocator.destroy(owned.job);
            self.task = null;
        }
        self.clearBatchHistory();
        // The task is joined. Instance-owned background commands are stopped
        // BEFORE any success reply/closing flag: BackgroundService.close
        // cancels all jobs and joins them, returning error.CleanupUnconfirmed
        // instead of panicking. Propagate it so the owner reports a failed
        // stop; App/session deinit may call deinit() again (no panic).
        self.session.closeQuota();
        self.session.closeSuggestions();
        if (self.session.app) |app| try app.background.close();
        // Join guarantees no producer remains; only now is Bridge.close safe.
        self.clearPending();
        self.releasePendingDelivery();
        self.bridge.close();
        var display_error: ?anyerror = null;
        while (self.bridge.pop()) |item| {
            var owned = item;
            defer owned.deinit();
            _ = &display_error;
        }
        self.saved_on_shutdown = self.session.saveOnExit() catch |err| blk: {
            self.fatal = self.fatal orelse err;
            break :blk false;
        };
        self.closing = true;
    }

    fn releasePendingDelivery(self: *SessionHost) void {
        if (self.pending_event) |*pending| {
            self.allocator.free(pending.json);
            pending.item.deinit();
            self.pending_event = null;
        }
        self.pending_terminal = null;
    }

    /// The owner thread released every worker: destroy in shutdown order.
    pub fn deinit(self: *SessionHost) void {
        const a = self.allocator;
        if (self.task) |*owned| {
            self.cancel.cancel();
            if (!owned.joined) owned.future.await(self.io);
            self.session.finishOwnerTask();
            a.free(owned.prompt);
            a.destroy(owned.job);
            self.task = null;
        }
        self.session.closeQuota();
        self.session.closeSuggestions();
        self.clearPending();
        self.releasePendingDelivery();
        self.bridge.deinit();
        self.inbox.deinit();
        self.partial_text.deinit();
        self.partial_reasoning.deinit();
        self.draft_marks.deinit(self.allocator);
        self.events.deinit();
        self.history.deinit();
        for (self.input_history.items) |text| a.free(text);
        self.input_history.deinit(self.allocator);
        self.session.deinit();
        a.free(self.project);
        a.destroy(self);
    }

    // -----------------------------------------------------------------------
    // Dispatch
    // -----------------------------------------------------------------------

    /// Handle exactly one parsed request on the owner thread and return the
    /// complete JSON response frame (allocated with `a`). Handler failures are
    /// encoded as error replies; only allocation failure propagates.
    pub fn dispatch(self: *SessionHost, a: std.mem.Allocator, request: *const protocol.Request, connection_id: u64, owner_authorized: bool) ![]u8 {
        // Pure observation: even pumping could admit a completion or dispatch
        // queued work. Listing reads the live registry directly instead.
        if (request.op == .background_jobs) return self.replyBackgroundJobs(a, request);
        if (request.op == .managed_sessions) return errorReply(a, request.id, error.Unsupported);
        if (request.op == .foreground_activity) {
            if (self.owner != .foreground) return errorReply(a, request.id, error.Unsupported);
            return self.replyActivity(a, request.id, .activity);
        }
        if (request.op == .snapshot and request.field("managed_summary") != null) {
            // Older workers reject the string before pump instead of falling
            // back to a regular snapshot or the title-bearing summary.
            const projection: ActivityProjection = switch (request.field("managed_summary").?) {
                .bool => |b| if (b) .summary else return errorReply(a, request.id, error.BadRequest),
                .string => |s| if (std.mem.eql(u8, s, "activity")) .activity else return errorReply(a, request.id, error.BadRequest),
                else => return errorReply(a, request.id, error.BadRequest),
            };
            if (!owner_authorized or self.owner != .daemon) return errorReply(a, request.id, error.Unavailable);
            return self.replyActivity(a, request.id, projection);
        }
        // Drain first so a reply reflects the current display state.
        self.pump(self.now());
        switch (request.op) {
            .hello, .snapshot, .events, .history, .settings, .ping, .watch, .ack, .poll_metadata, .quick => {},
            else => self.view_revision +%= 1,
        }
        return switch (request.op) {
            .hello => self.replyHello(a, request.id),
            .snapshot => self.replySnapshot(a, request, connection_id),
            .attach => self.handleAttach(a, request, connection_id),
            .detach => self.handleDetach(a, request, connection_id),
            .events => self.handleEvents(a, request, connection_id),
            .ack => self.handleAck(a, request, connection_id),
            .history => self.historyFrame(a, request.id, null, self.controllerFor(connection_id) != null),
            .background_jobs, .managed_sessions, .foreground_activity => unreachable,
            .submit => self.handleSubmit(a, request, connection_id),
            .cancel => self.handleCancel(a, request, connection_id),
            .cancel_clear => self.handleCancelClear(a, request, connection_id),
            .confirming => self.handleConfirming(a, request, connection_id),
            .approve => self.handleApprove(a, request, connection_id),
            .quick => self.handleQuick(a, request, connection_id),
            .enqueue => self.handleEnqueue(a, request, connection_id),
            .rename => blk: {
                self.requireIdleControl(request, connection_id) catch |err| return errorReply(a, request.id, err);
                const title = request.stringField("title", 256) catch |err| return errorReply(a, request.id, err);
                self.session.rename(title) catch |err| return errorReply(a, request.id, err);
                self.view_revision +%= 1;
                break :blk okReply(a, request.id);
            },
            .clear_todos => blk: {
                self.requireLiveControl(request, connection_id) catch |err| return errorReply(a, request.id, err);
                self.ensureIdle() catch |err| return errorReply(a, request.id, err);
                self.session.clearTodos() catch |err| return errorReply(a, request.id, err);
                self.view_revision +%= 1;
                break :blk okReply(a, request.id);
            },
            .withdraw => self.handleWithdraw(a, request, connection_id),
            .settings => self.replySettings(a, request.id),
            .model_select => self.handleModelSelect(a, request, connection_id),
            .effort => self.handleEffort(a, request, connection_id),
            .cycle_effort => self.handleCycleEffort(a, request, connection_id),
            .login => self.handleLogin(a, request, connection_id),
            .logout => self.handleLogout(a, request, connection_id),
            .preference => self.handlePreference(a, request, connection_id),
            .image_model, .suggestion_model => self.handleHelperModel(a, request, connection_id),
            .proxy_model => self.handleProxyModel(a, request, connection_id),
            .proxy_address => self.handleProxyAddress(a, request, connection_id),
            .refresh_models => self.handleRefresh(a, request, connection_id),
            .codex_login => self.handleCodexLogin(a, request, connection_id),
            .poll_metadata => self.handlePollMetadata(a, request, connection_id),
            .close => self.handleClose(a, request, connection_id),
            .shutdown => self.handleShutdown(a, request, owner_authorized),
            .ping => self.replyPing(a, request.id),
            .create, .list, .watch => errorReply(a, request.id, error.Unsupported),
        };
    }

    fn errorReply(a: std.mem.Allocator, id: u64, err: anyerror) ![]u8 {
        var out = protocol.Out.init(a);
        defer out.deinit();
        try out.failNamed(id, protocol.errorCode(err), @errorName(err));
        return out.finish();
    }

    fn okReply(a: std.mem.Allocator, id: u64) ![]u8 {
        var out = try protocol.Out.initOk(a, id);
        defer out.deinit();
        return out.finish();
    }

    fn replyHello(self: *SessionHost, a: std.mem.Allocator, id: u64) ![]u8 {
        var out = try protocol.Out.initOk(a, id);
        defer out.deinit();
        try out.field("session", self.session.session_id);
        try out.field("owner", @tagName(self.owner));
        try out.field("pid", std.c.getpid());
        try out.field("protocol", protocol.version);
        try out.field("watch", true);
        return out.finish();
    }

    const ActivityProjection = enum { activity, summary };

    /// Picker observations use only owner-thread state. Only the CLI summary
    /// also reads the atomically published archive title.
    fn replyActivity(self: *SessionHost, a: std.mem.Allocator, id: u64, projection: ActivityProjection) ![]u8 {
        const state: protocol.ManagedState = if (self.fatal != null or self.reset_failed != null or self.closing or self.session.read_only)
            .unknown
        else if (self.pending_permission != null)
            .waiting_approval
        else if (self.task != null)
            .running
        else
            .idle;
        var out = try protocol.Out.initOk(a, id);
        defer out.deinit();
        try out.field("session", self.session.session_id);
        try out.field("state", @tagName(state));
        try out.field("attached", self.controller != null);
        if (projection == .summary) {
            // Never read producer-owned Session.saved_title on the worker loop.
            const saved = resume_store.summary(&self.session.project_root, self.session.session_id) catch null;
            try out.field("title", if (saved) |s| s.title.text() else "");
        } else try out.field("project", self.project);
        return out.finish();
    }

    fn replyBackgroundJobs(self: *SessionHost, a: std.mem.Allocator, request: *const protocol.Request) ![]u8 {
        const before = request.optionalU64("before") catch return errorReply(a, request.id, error.BadRequest);
        const cursor: ?usize = if (before) |n| std.math.cast(usize, n) orelse return errorReply(a, request.id, error.BadRequest) else null;
        var out = try protocol.Out.initOk(a, request.id);
        defer out.deinit();
        try out.beginArray("jobs");
        var next: usize = 0;
        if (self.session.app) |app| {
            var it = app.background.running(cursor);
            for (0..protocol.jobs_per_page) |_| {
                const row = it.next() orelse break;
                try out.beginObjectElement();
                try protocol.encodeJobFields(&out, row);
                try out.endObject();
            }
            next = it.before;
        }
        try out.endArray();
        try out.field("next", next);
        return out.finish();
    }

    fn replyPing(self: *SessionHost, a: std.mem.Allocator, id: u64) ![]u8 {
        _ = self;
        var out = try protocol.Out.initOk(a, id);
        defer out.deinit();
        try out.field("pid", std.c.getpid());
        return out.finish();
    }

    /// Caller-owned projection storage. `queue` keeps the bytes the preview
    /// slices point at alive; `previews` receives the encoded preview structs.
    /// The returned `Snapshot` borrows both, so it must not outlive the caller
    /// frame that owns them.
    fn codexView(self: *SessionHost) codex_login.View {
        var view = self.session.codexLoginView();
        if (self.task != null and view.status == .succeeded) view.status = .pending;
        return view;
    }

    fn snapshotTruncated(self: *const SessionHost) bool {
        return self.fatal != null or self.reset_failed != null or self.partial_text.truncated or self.partial_reasoning.truncated;
    }

    fn snapshotFor(self: *SessionHost, connection_id: u64, queue: *const inbox_mod.Snapshot, previews: []protocol.QueuePreview) protocol.Snapshot {
        const state = self.connection.current();
        const is_controller = if (self.controllerFor(connection_id)) |controller| controller.epoch else 0;
        const count = @min(queue.preview_count, previews.len);
        for (queue.previews[0..count], 0..) |*preview, i| {
            previews[i] = .{ .id = preview.id, .kind = switch (preview.kind) {
                .steering => .steering,
                .follow_up => .follow_up,
            }, .text = preview.text() };
        }
        return .{
            .session = self.session.session_id,
            .label = null,
            .project = self.project,
            .owner = switch (self.owner) {
                .foreground => .foreground,
                .daemon => .daemon,
            },
            .busy = self.task != null,
            .phase = self.phase,
            .task = if (self.task) |value| value.id else 0,
            .task_kind = if (self.task) |value| value.kind else .prompt,
            .epoch = is_controller,
            .attached = self.controller != null,
            .pending_permission = self.pending_permission,
            .queue_revision = queue.revision,
            .steering = @intCast(@min(queue.steering, std.math.maxInt(u32))),
            .follow_up = @intCast(@min(queue.follow_up, std.math.maxInt(u32))),
            .newest_id = queue.newest_id,
            .newest_bytes = @intCast(queue.newest_bytes),
            .previews = previews[0..count],
            .context = self.context,
            .model = state.model,
            .provider = if (state.provider) |provider| provider.slug() else null,
            .codex_login = self.codexView(),
            .background = state.background,
            .tasks = state.tasks,
            .todos = state.todos,
            .suggestion = state.suggestion,
            .metadata_refresh = state.metadata_refresh,
            .recall = state.recall,
            .usage_totals = state.usage_totals,
            .log_error = state.log_error,
            .checkpoint_error = state.checkpoint_error,
            .title_error = state.title_error,
            .quota = state.quota,
            .quota_binding = self.session.quota_binding,
            .read_only = self.session.read_only,
            .truncated = self.snapshotTruncated(),
            .input_history = self.input_history.items,
        };
    }

    /// `snapshot` may carry `receipt:u64` to read the disposition of an earlier
    /// submission without resending it. The query is strictly read-only: it
    /// never starts, retries or cancels a task; an unknown or already evicted
    /// nonce reports `receipt_known=false` instead of pretending acceptance.
    fn replySnapshot(self: *SessionHost, a: std.mem.Allocator, request: *const protocol.Request, connection_id: u64) ![]u8 {
        var out = try protocol.Out.initOk(a, request.id);
        defer out.deinit();
        try out.field("through", self.next_seq -| 1);
        // Both stores live in this frame and stay valid through encoding: one
        // Inbox snapshot supplies the counts, the revision and the preview text.
        const queue = self.inbox.snapshot();
        var previews: [protocol.max_previews]protocol.QueuePreview = undefined;
        const snapshot = self.snapshotFor(connection_id, &queue, previews[0..]);
        try protocol.encodeSnapshot(&out, snapshot);
        const receipt_id = request.optionalU64("receipt") catch return errorReply(a, request.id, error.BadRequest);
        if (receipt_id) |id| {
            const known = self.submissions.find(id);
            try out.field("receipt_known", known != null);
            try out.field("receipt_accepted", if (known) |value| value.accepted else false);
            try out.field("receipt_task", if (known) |value| value.task else @as(u64, 0));
        }
        return out.finish();
    }

    fn handleAttach(self: *SessionHost, a: std.mem.Allocator, request: *const protocol.Request, connection_id: u64) ![]u8 {
        const write = request.boolField("write", true) catch return errorReply(a, request.id, error.BadRequest);
        const takeover = request.boolField("takeover", false) catch return errorReply(a, request.id, error.BadRequest);
        if (!write) {
            self.session.requestQuota();
            var out = try protocol.Out.initOk(a, request.id);
            defer out.deinit();
            try out.field("epoch", @as(u64, 0));
            return out.finish();
        }
        if (self.controller) |controller| {
            if (controller.connection != connection_id and !takeover) return errorReply(a, request.id, error.ControllerAttached);
        }
        // Replacing the controller (takeover or same-socket re-attach) retires
        // the previous epoch's confirmation barrier; it belongs to that owner.
        if (self.controller) |old| self.disconnected(old.connection);
        self.epoch_seq +%= 1;
        if (self.epoch_seq == 0) self.epoch_seq = 1;
        self.controller = .{ .epoch = self.epoch_seq, .connection = connection_id, .permission = self.pending_permission, .delivered = self.events.reclaimed_through };
        // The sole private setup attach already pumped the initial rebind.
        // Re-requesting here would revoke an in-flight Codex job unnecessarily.
        if (!self.session.setup_only) self.session.requestQuota();
        var out = try protocol.Out.initOk(a, request.id);
        defer out.deinit();
        try out.field("epoch", self.epoch_seq);
        return out.finish();
    }

    fn handleDetach(self: *SessionHost, a: std.mem.Allocator, request: *const protocol.Request, connection_id: u64) ![]u8 {
        const epoch = request.u64Field("epoch") catch return errorReply(a, request.id, error.BadRequest);
        if (self.controller) |controller| {
            if (controller.epoch == epoch and controller.connection == connection_id) {
                self.disconnected(connection_id);
            }
        }
        return okReply(a, request.id);
    }

    pub const WatchStamp = struct {
        sequence: u64,
        revision: u64,
        queue_revision: u64,
        task: u64,
        codex: codex_login.View,
        background: background_status.Stamp = .{},
        tasks_revision: u64 = 0,
        metadata_refresh: @import("../core/metadata_refresh.zig").Event = .{},
        suggestion: @import("../core/suggestion.zig").View = .{},
        recall: @import("../core/memory_recall.zig").Report = .{},
        usage_totals: @import("../core/session_usage.zig").Totals = .{},
        quota_binding: u64 = 0,
        log_error: ?anyerror = null,
        checkpoint_error: ?anyerror = null,
        title_error: ?anyerror = null,
        truncated: bool,

        pub fn eql(left: *const WatchStamp, right: WatchStamp) bool {
            // sequence is a coverage watermark, not a snapshot invalidation.
            return std.meta.eql(left.title_error, right.title_error) and std.meta.eql(left.log_error, right.log_error) and std.meta.eql(left.checkpoint_error, right.checkpoint_error) and left.truncated == right.truncated and left.quota_binding == right.quota_binding and std.meta.eql(left.usage_totals, right.usage_totals) and left.revision == right.revision and
                left.queue_revision == right.queue_revision and left.task == right.task and left.codex.eql(&right.codex) and std.meta.eql(left.background, right.background) and
                left.tasks_revision == right.tasks_revision and std.meta.eql(left.metadata_refresh, right.metadata_refresh) and
                left.recall.generation == right.recall.generation and
                left.suggestion.generation == right.suggestion.generation and left.suggestion.status == right.suggestion.status and
                left.suggestion.diagnostic == right.suggestion.diagnostic and
                std.mem.eql(u8, left.suggestion.text.slice(), right.suggestion.text.slice());
        }
    };

    /// A stream is a view of an EXISTING controller, never a way to acquire it.
    /// The worker must additionally bind the stream's kernel peer PID to the
    /// returned live control connection before exposing any controller state.
    pub fn watchOwner(self: *const SessionHost, epoch: u64) !u64 {
        const controller = self.controller orelse return error.StaleControl;
        if (epoch == 0 or controller.epoch != epoch) return error.StaleControl;
        return controller.connection;
    }

    fn watchBase(self: *const SessionHost) u64 {
        return @max(self.startup_history_through, self.events.reclaimed_through);
    }

    pub fn watchResume(self: *const SessionHost, epoch: u64, cursor: ?u64) !u64 {
        _ = try self.watchOwner(epoch);
        const controller = self.controller.?;
        const since = cursor orelse return self.watchBase();
        if (since < self.events.reclaimed_through or since > controller.delivered) return error.InvalidSequence;
        return since;
    }

    /// Called only after the worker successfully queues the complete page.
    pub fn watchOffered(self: *SessionHost, epoch: u64, through: u64) !void {
        _ = try self.watchOwner(epoch);
        if (through > self.next_seq -| 1) return error.InvalidSequence;
        self.controller.?.delivered = @max(self.controller.?.delivered, through);
    }

    fn handleAck(self: *SessionHost, a: std.mem.Allocator, request: *const protocol.Request, connection_id: u64) ![]u8 {
        const epoch = request.u64Field("epoch") catch return errorReply(a, request.id, error.BadRequest);
        const sequence = request.u64Field("sequence") catch return errorReply(a, request.id, error.BadRequest);
        const first = request.optionalU64("first") catch return errorReply(a, request.id, error.BadRequest);
        self.requireControl(connection_id, epoch) catch |err| return errorReply(a, request.id, err);
        const outcome = self.watchAcknowledgeRange(epoch, first orelse 0, sequence) catch |err| return errorReply(a, request.id, err);
        var out = try protocol.Out.initOk(a, request.id);
        defer out.deinit();
        try out.field("first", outcome.first);
        try out.field("sequence", outcome.sequence);
        try out.field("through", outcome.through);
        return out.finish();
    }

    pub const AckOutcome = struct { first: u64, sequence: u64, through: u64 };

    /// The only way a display position is retired. The worker calls this after
    /// it has validated that the frame arrived on a watch connection still
    /// bound to the live controller epoch and to the controller's kernel peer.
    /// The epoch re-check here is what makes a takeover invalidate ACKs from the
    /// replaced view; no new socket or credential stands in for that binding.
    /// Only positions inside the accepted range are removed; a retained hole
    /// keeps `through` behind it.
    pub fn watchAcknowledgeRange(self: *SessionHost, epoch: u64, first: u64, last: u64) !AckOutcome {
        _ = try self.watchOwner(epoch);
        try self.events.acknowledgeRange(epoch, epoch, first, last, self.controller.?.delivered);
        self.pruneDraftMarks();
        return .{ .first = first, .sequence = last, .through = self.events.reclaimed_through };
    }

    /// Cumulative prefix proof retained for existing viewers.
    pub fn watchAcknowledge(self: *SessionHost, epoch: u64, sequence: u64) !u64 {
        return (try self.watchAcknowledgeRange(epoch, 0, sequence)).through;
    }

    pub fn watchStamp(self: *SessionHost) WatchStamp {
        return .{
            .sequence = self.next_seq -| 1,
            .revision = self.view_revision,
            .queue_revision = self.inbox.currentRevision(),
            .task = if (self.task) |task_| task_.id else 0,
            .codex = self.codexView(),
            .background = self.session.backgroundView().stamp(),
            .tasks_revision = self.session.tasksView().revision,
            .suggestion = self.session.suggestionView(),
            .metadata_refresh = self.session.metadata_refresh,
            .truncated = self.snapshotTruncated(),
            .recall = self.session.recall,
            .usage_totals = self.session.usageTotals(),
            .log_error = self.session.journalError(),
            .checkpoint_error = self.session.checkpointError(),
            .title_error = self.session.titleError(),
            .quota_binding = self.session.quota_binding,
        };
    }

    /// No pumping/await between these two encoders at subscription admission:
    /// snapshot and baseline then describe the same display watermark. Each is
    /// independently bounded by max_response (not an oversized nested frame).
    pub fn watchSnapshot(self: *SessionHost, a: std.mem.Allocator, id: u64, epoch: u64, stamp: *WatchStamp) ![]u8 {
        const control_id = try self.watchOwner(epoch);
        var out = try protocol.Out.initOk(a, id);
        defer out.deinit();
        try out.field("stream", "snapshot");
        try out.field("epoch", epoch);
        try out.field("through", self.next_seq -| 1);
        const queue = self.inbox.snapshot();
        var previews: [protocol.max_previews]protocol.QueuePreview = undefined;
        var snapshot = self.snapshotFor(control_id, &queue, &previews);
        // Background jobs change asynchronously, even within one owner turn.
        stamp.background = snapshot.background.stamp();
        // current() samples the registry under lock. Stamp the precise rows
        // encoded, not an earlier sample taken before this call.
        stamp.tasks_revision = snapshot.tasks.revision;
        snapshot.suggestion = stamp.suggestion;
        snapshot.recall = stamp.recall;
        snapshot.usage_totals = stamp.usage_totals;
        snapshot.log_error = stamp.log_error;
        snapshot.checkpoint_error = stamp.checkpoint_error;
        snapshot.title_error = stamp.title_error;
        try protocol.encodeSnapshot(&out, snapshot);
        return try out.finish();
    }

    pub fn watchBaseline(self: *SessionHost, a: std.mem.Allocator, id: u64, epoch: u64) ![]u8 {
        _ = try self.watchOwner(epoch);
        return self.historyFrame(a, id, epoch, true);
    }

    pub const WatchPage = struct { frame: []u8, through: u64, background: background_status.Stamp, tasks_revision: u64 };

    /// Ordered union of retained live entries and canonical history rows in
    /// `(since, high]`. A shared position is emitted once, preferring the live
    /// entry. History-only positions (direct submits, canonical rows already
    /// ACKed out of the ring) therefore arrive in exact sequence order instead
    /// of being appended after later live deltas. Positions that exist nowhere
    /// any more are reported as incomplete rather than silently claimed as
    /// exact recovery. `first`/`sequence` of each entry is its absolute stream
    /// position, so the caller's monotonic cursor stays truthful.
    pub fn watchEvents(self: *SessionHost, a: std.mem.Allocator, id: u64, epoch: u64, since: u64) !?WatchPage {
        return self.watchEventsSince(a, id, epoch, since, null);
    }

    pub fn watchEventsSince(self: *SessionHost, a: std.mem.Allocator, id: u64, epoch: u64, since: u64, previous_activity: ?background_status.Stamp) !?WatchPage {
        return self.buildWatchPage(a, id, epoch, since, previous_activity, .payload);
    }

    /// Reserve the transport header in the page allocation. The JSON budget
    /// and cursor always refer to the payload, independent of framing.
    pub fn buildWatchPage(self: *SessionHost, a: std.mem.Allocator, id: u64, epoch: u64, since: u64, previous_activity: ?background_status.Stamp, framing: protocol.Framing) !?WatchPage {
        const control_id = try self.watchOwner(epoch);
        const high = self.next_seq -| 1;
        if (since > high or since < self.events.reclaimed_through) return error.StreamGap;
        if (since == high) return null;
        var out = protocol.Out.init(a);
        defer out.deinit();
        // A small text page fits without incremental growth.
        const prefix = @backingInt(framing);
        try out.buf.ensureTotalCapacity(a, 320 + prefix);
        try out.buf.appendNTimes(a, 0, prefix);
        try out.ok(id);
        try out.field("stream", "events");
        try out.field("epoch", epoch);
        try out.field("from", since);
        // Current activity is independent of event coverage. Carry it even on
        // partial pages so a continuous backlog cannot hide a completed job.
        const jobs = self.session.backgroundView();
        const background = jobs.stamp();
        // The first event page on each connection carries a complete activity
        // view. Later unchanged pages explicitly retain it (no O(rows) encode).
        if (previous_activity != null and std.meta.eql(previous_activity.?, background)) {
            try out.field("background", @as(?u8, null));
        } else try protocol.encodeBackgroundView(&out, jobs);
        const tasks = self.session.tasksView();
        try protocol.encodeTaskView(&out, tasks);
        try out.beginArray("events");
        const suppressed: u64 = if (self.controller) |controller|
            (if (controller.connection == control_id) controller.suppressed_history_through else 0)
        else
            0;
        var count: usize = 0;
        var through = since;
        var more = false;
        var incomplete = false;
        // Last position that was delivered or intentionally suppressed for this
        // viewer. A jump means content is gone (shortened context).
        var covered = since;
        const lives = self.events.items.items;
        var live_index = firstSeqAfter(lives, since);
        const rows = self.history.items.items;
        var row_index = firstSeqAfter(rows, since);
        const budget = if (protocol.max_response > response_reserve) protocol.max_response - response_reserve else 0;
        scan: while (true) {
            const live_seq: ?u64 = if (live_index < lives.len) lives[live_index].seq else null;
            while (row_index < rows.len and rows[row_index].seq <= covered) row_index += 1;
            const row_seq: ?u64 = if (row_index < rows.len) rows[row_index].seq else null;
            const history_only = row_seq != null and (live_seq == null or row_seq.? < live_seq.?);
            const entry = if (history_only) rows[row_index] else if (live_seq != null) lives[live_index] else break;
            const position = entry.seq;
            // A history-only row submitted by this controller is already
            // displayed locally. A shared position always uses the live row.
            if (position > covered + 1) incomplete = true;
            const suppressed_row = history_only and position <= suppressed;
            const hide_summary = row_seq == position and rows[row_index].hide_replay_summary;
            if (!suppressed_row and (count == protocol.max_events or
                !try out.historyElement(entry.json, position, hide_summary, if (count == 0) null else prefix + budget - 32)))
            {
                more = true;
                break :scan;
            }
            covered = position;
            if (!suppressed_row) {
                through = position;
                count += 1;
            }
            if (!history_only) live_index += 1;
            if (row_seq == position) row_index += 1;
        }
        if (more and count == 0) return error.FrameTooLarge;
        if (!more) {
            through = high;
            if (through > covered) incomplete = true;
        }
        try out.endArray();
        try out.field("through", through);
        try out.field("incomplete", incomplete);
        return .{ .frame = try out.finishPrefixed(framing), .through = through, .background = background, .tasks_revision = tasks.revision };
    }

    /// Reserved space for JSON framing, field names and the error path.
    const response_reserve: usize = 16 * 1024;

    fn handleEvents(self: *SessionHost, a: std.mem.Allocator, request: *const protocol.Request, connection_id: u64) ![]u8 {
        const show_batch = self.controllerFor(connection_id) != null;
        const since = request.u64Field("since") catch return errorReply(a, request.id, error.BadRequest);
        const requested_max = request.optionalU64("max") catch null;
        const maximum: usize = @intCast(@min(requested_max orelse @as(u64, protocol.max_events), @as(u64, protocol.max_events)));
        // Legacy polling remains an immediate bounded read. A wait_ms ceiling
        // is not a minimum delay; waiting for output belongs to the dedicated
        // watch socket, never a sleep inside the shared owner dispatch loop.

        var out = try protocol.Out.initOk(a, request.id);
        defer out.deinit();
        const oldest = self.events.oldestSeq();
        const reset = since != 0 and since < self.events.reclaimed_through;
        try out.field("reset", reset);
        try out.beginArray("events");
        const budget = if (protocol.max_response > response_reserve) protocol.max_response - response_reserve else 0;
        var used: usize = 0;
        var newest: u64 = since;
        var cut = false;
        if (!reset) {
            var taken: usize = 0;
            for (self.events.items.items) |entry| {
                if (entry.seq <= since) continue;
                if (entry.batch_row and !show_batch) {
                    newest = entry.seq;
                    continue;
                }
                if (taken >= maximum) {
                    cut = true;
                    break;
                }
                // Real encoded size, not the ring capacity: a single large tool
                // result must not push a legal frame over the transport bound.
                if (taken != 0 and used + entry.json.len + 1 > budget) {
                    cut = true;
                    break;
                }
                try out.element(entry.json);
                used += entry.json.len + 1;
                newest = entry.seq;
                taken += 1;
            }
        }
        try out.endArray();
        try out.field("base", if (oldest) |value| value else @as(u64, 0));
        try out.field("next", newest);
        try out.field("truncated", cut);
        return out.finish();
    }

    /// `base` is the last sequence already represented by this snapshot: the
    /// client sets its cursor to it, then asks for events with seq > base.
    /// Canonical rows are packed newest-first within the frame budget; older
    /// rows are omitted and reported through `truncated`.
    fn historyFrame(self: *SessionHost, a: std.mem.Allocator, id: u64, stream_epoch: ?u64, show_batch: bool) ![]u8 {
        const base: u64 = if (stream_epoch != null) self.watchBase() else self.next_seq -| 1;

        // Encode the current-state rows first: they must always fit, so their
        // exact size reserves space before the canonical window is chosen.
        var synthetic: [5]?[]u8 = @splat(null);
        defer for (&synthetic) |*item| if (item.*) |json| a.free(json);
        var synthetic_count: usize = 0;
        {
            var scratch = SyntheticWriter{ .a = a, .list = &synthetic, .count = &synthetic_count };
            // A streaming baseline is the ordered cutoff `base`; any live delta
            // after it is delivered by the merged events page, so the synthetic
            // draft must hold exactly the bytes retired at or before `base`.
            const cut: DraftCut = if (stream_epoch != null) self.draftCut(base) orelse DraftCut{ .text = 0, .reasoning = 0 } else .{
                .text = self.partial_text.buf.items.len,
                .reasoning = self.partial_reasoning.buf.items.len,
            };
            if (cut.text != 0) try scratch.addWith(.{ .text = self.partial_text.buf.items[0..cut.text] }, true, self.partial_text.truncated);
            if (cut.reasoning != 0) try scratch.addWith(.{ .reasoning = self.partial_reasoning.buf.items[0..cut.reasoning] }, true, self.partial_reasoning.truncated);
            if (self.phase) |phase| try scratch.add(.{ .state = phase }, true);
            if (self.context) |context| try scratch.add(.{ .context_snapshot = context }, true);
            // Replay the real owned approval detail, never an empty placeholder.
            if (self.pending_permission != null and self.pending_name != null and self.pending_desc != null) {
                try scratch.add(.{ .permission = .{ .id = self.pending_permission.?, .tool_name = self.pending_name.?, .description = self.pending_desc.? } }, true);
            }
        }
        const entries = self.history.items.items;
        var end = entries.len;
        if (stream_epoch != null) {
            // Only positions at or below the ordered cutoff belong to the
            // baseline: later canonical/history-only rows are delivered by the
            // merged events pages in exact sequence order.
            while (end > 0 and entries[end - 1].seq > base) end -= 1;
        }
        const draft_shortened = stream_epoch != null and self.draftCut(base) == null;

        var out = try protocol.Out.initOk(a, id);
        defer out.deinit();
        if (stream_epoch) |epoch| {
            try out.field("stream", "baseline");
            try out.field("epoch", epoch);
            try out.field("through", base);
        }
        try out.field("base", base);

        // Reserve the envelope, separators and synthetic rows before choosing
        // the canonical window. Keep the newest rows: they are what a fresh
        // terminal can draw, and `truncated` is an explicit incomplete notice.
        var used: usize = out.buf.items.len + 32;
        for (synthetic[0..synthetic_count]) |maybe| {
            if (maybe) |json| used +|= json.len + 1;
        }
        const default_budget = if (protocol.max_response > response_reserve) protocol.max_response - response_reserve else 0;
        const budget = self.test_history_budget orelse default_budget;
        var start = end;
        while (start > 0) {
            if (entries[start - 1].batch_row and !show_batch) {
                start -= 1;
                continue;
            }
            const entry = entries[start - 1];
            const need = entry.json.len + 1 + protocol.Out.summaryHintSize(entry.hide_replay_summary);
            if (used +| need > budget) break;
            used +|= need;
            start -= 1;
        }
        const truncated = start != 0 or self.partial_text.truncated or self.partial_reasoning.truncated or draft_shortened;

        try out.beginArray("entries");
        // Canonical blocks first, oldest to newest.
        for (entries[start..end]) |entry| {
            if (entry.batch_row and !show_batch) continue;
            _ = try out.historyElement(entry.json, null, entry.hide_replay_summary, null);
        }
        // Then the current in-progress state at `base`. These are synthetic and
        // are never inserted into the event ring, so events(since=base) cannot
        // duplicate them.
        for (synthetic[0..synthetic_count]) |maybe| if (maybe) |json| try out.element(json);
        try out.endArray();
        try out.field("truncated", truncated);
        return out.finish();
    }

    /// Owns the encoded synthetic history rows so their exact byte count can
    /// reserve room before canonical selection.
    const SyntheticWriter = struct {
        a: std.mem.Allocator,
        list: *[5]?[]u8,
        count: *usize,

        fn add(self: *SyntheticWriter, event: r.Event, enable: bool) !void {
            try self.addWith(event, enable, false);
        }

        fn addWith(self: *SyntheticWriter, event: r.Event, enable: bool, truncated: bool) !void {
            if (!enable) return;
            std.debug.assert(self.count.* < self.list.len);
            const meta = protocol.EventMeta{ .epoch = 0, .truncated = truncated, .canonical_complete = true };
            const json = try encodeSynthetic(self.a, event, meta);
            self.list[self.count.*] = json;
            self.count.* += 1;
        }
    };

    fn handleSubmit(self: *SessionHost, a: std.mem.Allocator, request: *const protocol.Request, connection_id: u64) ![]u8 {
        const epoch = request.u64Field("epoch") catch return errorReply(a, request.id, error.BadRequest);
        const receipt_id = request.u64Field("req") catch return errorReply(a, request.id, error.BadRequest);
        // Zero denotes an empty receipt slot; accepting it would disable replay
        // detection for a request whose acknowledgment was lost.
        if (receipt_id == 0) return errorReply(a, request.id, error.BadRequest);
        const kind = request.stringEnum(protocol.TaskKind, "kind") catch return errorReply(a, request.id, error.BadRequest);
        const text = request.stringField("text", null) catch |err| return errorReply(a, request.id, err);
        const digest = submitDigest(kind, text);

        self.requireControl(connection_id, epoch) catch |err| return errorReply(a, request.id, err);
        if (self.submissions.find(receipt_id)) |known| {
            // A nonce is only replayable for the exact same request. Reusing it
            // for other content must never look like an accepted submission.
            if (!known.matches(kind, digest)) {
                return errorReply(a, request.id, error.InvalidInput);
            }
            var out = try protocol.Out.initOk(a, request.id);
            defer out.deinit();
            try out.field("accepted", known.accepted);
            try out.field("task", known.task);
            try out.field("duplicate", true);
            return out.finish();
        }

        const accepted = self.startTask(kind, text) catch |err| {
            // Record the rejection so a client that lost the previous reply
            // cannot cause a second, different outcome on retry.
            self.submissions.record(receipt_id, kind, digest, false, 0);
            return errorReply(a, request.id, err);
        };
        self.submissions.record(receipt_id, kind, digest, true, accepted);
        // Direct input is shown by the submitting frontend already; only the
        // canonical history row is added (Runtime emits no user event for it).
        // The same viewer's ordered pages must not echo it back, while a new
        // controller still receives the canonical row in sequence order. A
        // review's user-visible input is the separately recorded slash command.
        if (kind == .prompt) {
            const seq = self.noteSubmittedUser(text);
            if (self.controller) |*controller| {
                if (controller.connection == connection_id) controller.suppressed_history_through = @max(controller.suppressed_history_through, seq);
            }
        }
        var out = try protocol.Out.initOk(a, request.id);
        defer out.deinit();
        try out.field("accepted", true);
        try out.field("through", self.next_seq -| 1);
        try out.field("task", accepted);
        try out.field("duplicate", false);
        return out.finish();
    }

    fn handleCancel(self: *SessionHost, a: std.mem.Allocator, request: *const protocol.Request, connection_id: u64) ![]u8 {
        const epoch = request.u64Field("epoch") catch return errorReply(a, request.id, error.BadRequest);
        self.requireControl(connection_id, epoch) catch |err| return errorReply(a, request.id, err);
        const canceled = self.task != null;
        if (canceled) self.cancel.cancel();
        var out = try protocol.Out.initOk(a, request.id);
        defer out.deinit();
        try out.field("canceled", canceled);
        return out.finish();
    }

    fn handleCancelClear(self: *SessionHost, a: std.mem.Allocator, request: *const protocol.Request, connection_id: u64) ![]u8 {
        const epoch = request.u64Field("epoch") catch return errorReply(a, request.id, error.BadRequest);
        const revision = request.u64Field("revision") catch return errorReply(a, request.id, error.BadRequest);
        self.requireControl(connection_id, epoch) catch |err| return errorReply(a, request.id, err);
        const canceled = self.inbox.cancelClear(revision, &self.cancel);
        if (canceled and self.task != null) self.cancel.cancel();
        var out = try protocol.Out.initOk(a, request.id);
        defer out.deinit();
        try out.field("canceled", canceled);
        return out.finish();
    }

    fn handleConfirming(self: *SessionHost, a: std.mem.Allocator, request: *const protocol.Request, connection_id: u64) ![]u8 {
        const epoch = request.u64Field("epoch") catch return errorReply(a, request.id, error.BadRequest);
        const active = request.boolField("active", false) catch return errorReply(a, request.id, error.BadRequest);
        self.requireControl(connection_id, epoch) catch |err| return errorReply(a, request.id, err);
        // Only the claim barrier moves: no task is paused, canceled or started.
        self.inbox.pauseClaims(active);
        // The real encoder (same as `snapshot`) guarantees the caller adopts the
        // revision produced by this change instead of trusting a local guess.
        return self.replySnapshot(a, request, connection_id);
    }

    fn handleApprove(self: *SessionHost, a: std.mem.Allocator, request: *const protocol.Request, connection_id: u64) ![]u8 {
        const epoch = request.u64Field("epoch") catch return errorReply(a, request.id, error.BadRequest);
        const permission_id = request.u64Field("permission_id") catch return errorReply(a, request.id, error.BadRequest);
        const allow = request.boolField("allow", false) catch return errorReply(a, request.id, error.BadRequest);
        self.requireControl(connection_id, epoch) catch |err| return errorReply(a, request.id, err);
        const decision: r.Decision = if (allow) .allow_once else .deny;
        // Bridge.decide is the authority: a stale id, a cleared request or a
        // cancelled task answers false and the tool is not executed.
        if (!self.bridge.decide(permission_id, decision)) return errorReply(a, request.id, error.PermissionExpired);
        return okReply(a, request.id);
    }

    // Kept out of the history ring and subscription snapshots. Only the
    // controller that started the request may read its transient stream.
    fn handleQuick(self: *SessionHost, a: std.mem.Allocator, request: *const protocol.Request, connection_id: u64) ![]u8 {
        const quick = @import("../core/quick.zig");
        self.requireLiveControl(request, connection_id) catch |err| return errorReply(a, request.id, err);
        const query: quick.Request = if (request.field("question") != null)
            .{ .start = .{
                .question = request.stringField("question", quick.max_question) catch |err| return errorReply(a, request.id, err),
                .context = request.stringField("context", quick.max_context) catch |err| return errorReply(a, request.id, err),
            } }
        else
            .{ .poll = std.math.cast(usize, request.u64Field("offset") catch return errorReply(a, request.id, error.BadRequest)) orelse return errorReply(a, request.id, error.BadRequest) };
        const run = self.connection.quick_fn orelse return errorReply(a, request.id, error.Unavailable);
        const reply = run(self.connection.context, a, query) catch |err| return errorReply(a, request.id, err);
        defer reply.deinit(a);
        var out = try protocol.Out.initOk(a, request.id);
        defer out.deinit();
        try out.field("status", @tagName(reply.status));
        try out.field("text", reply.text);
        return out.finish();
    }

    fn handleEnqueue(self: *SessionHost, a: std.mem.Allocator, request: *const protocol.Request, connection_id: u64) ![]u8 {
        const epoch = request.u64Field("epoch") catch return errorReply(a, request.id, error.BadRequest);
        const kind = request.stringEnum(protocol.QueueKind, "kind") catch return errorReply(a, request.id, error.BadRequest);
        const text = request.stringField("text", null) catch |err| return errorReply(a, request.id, err);
        self.requireControl(connection_id, epoch) catch |err| return errorReply(a, request.id, err);
        const queued = self.inbox.enqueue(self.allocator, kind.toInbox(), text) catch |err| return errorReply(a, request.id, err);
        var out = try protocol.Out.initOk(a, request.id);
        defer out.deinit();
        try out.field("queue", queued);
        return out.finish();
    }

    fn handleWithdraw(self: *SessionHost, a: std.mem.Allocator, request: *const protocol.Request, connection_id: u64) ![]u8 {
        const epoch = request.u64Field("epoch") catch return errorReply(a, request.id, error.BadRequest);
        const queue_id = request.u64Field("queue_id") catch return errorReply(a, request.id, error.BadRequest);
        self.requireControl(connection_id, epoch) catch |err| return errorReply(a, request.id, err);
        var entry = self.inbox.withdraw(queue_id) orelse return errorReply(a, request.id, error.QueueEmpty);
        defer entry.deinit();
        var out = try protocol.Out.initOk(a, request.id);
        defer out.deinit();
        try out.field("text", entry.text);
        return out.finish();
    }

    // -----------------------------------------------------------------------
    // Settings (idle owner-thread callbacks)
    // -----------------------------------------------------------------------

    /// Socket-only idle guard for read-only projections. A viewer must be able
    /// to read the settings projection while its control epoch is still being
    /// established, so the first frame always renders.
    fn requireIdleSocket(self: *SessionHost, connection_id: u64) !void {
        if (self.controllerFor(connection_id) == null) return error.StaleControl;
        try self.ensureIdle();
        if (self.fatal != null) return error.Unavailable;
    }

    /// Every settings mutation is bound to the socket AND its current control
    /// epoch: a re-attach on the same socket issues a new epoch, so a cached
    /// frame carrying the previous epoch can never mutate this session.
    fn requireLiveControl(self: *SessionHost, request: *const protocol.Request, connection_id: u64) !void {
        const epoch = request.u64Field("epoch") catch return error.BadRequest;
        try self.requireControl(connection_id, epoch);
        if (self.fatal != null) return error.Unavailable;
    }

    fn requireEffortControl(self: *SessionHost, request: *const protocol.Request, connection_id: u64) !void {
        try self.requireLiveControl(request, connection_id);
        if (self.task) |owned| {
            if (owned.joined) if (self.session.app) |app| {
                if (app.runtime.poisoned) return error.UnsafeToContinue;
            };
        } else try self.ensureIdle();
    }

    fn requireIdleControl(self: *SessionHost, request: *const protocol.Request, connection_id: u64) !void {
        try self.requireLiveControl(request, connection_id);
        try self.ensureIdle();
    }

    fn replySettings(self: *SessionHost, a: std.mem.Allocator, id: u64) ![]u8 {
        var out = try protocol.Out.initOk(a, id);
        defer out.deinit();
        const state = self.connection.current();
        // A real owner-reported readiness flag for the remote frontend. It is
        // true only when a configured Runtime exists (or the owner explicitly
        // reports an attachable session); a model string alone is never ready.
        try out.field("available", state.runtime != null or state.available);
        try out.field("model", state.model);
        try out.field("selection_name", state.selection_name);
        try out.field("base_url", state.base_url);
        try out.field("quota_binding", self.session.quota_binding);
        if (self.session.setup_only) {
            const q = state.quota;
            try out.beginObject("quota");
            try out.field("provider", if (q.provider) |id_| id_.slug() else @as(?[]const u8, null));
            inline for (.{ "status", "available", "updated_unix", "stale" }) |name| try out.field(name, @field(q, name));
            inline for (.{ "cny", "usd" }) |name| try out.field(name, if (@field(q, name)) |v| v.text() else @as(?[]const u8, null));
            inline for (.{ "primary", "secondary", "monthly" }) |name| {
                if (@field(q, name)) |window| {
                    try out.beginObject(name);
                    inline for (.{ "used_percent", "duration_seconds", "reset_unix" }) |key| try out.field(key, @field(window, key));
                    try out.endObject();
                } else try out.field(name, @as(?u8, null));
            }
            try out.endObject();
        }
        try out.field("provider", if (state.provider) |provider| provider.slug() else @as(?[]const u8, null));
        try out.beginArray("allowed_providers");
        for (providers.Id.all) |provider| {
            if (provider != .openai_codex) try out.arrayValue(provider.slug());
        }
        try out.endArray();
        try out.field("configured", state.configured_providers);
        try out.field("allow_custom_models", state.allow_custom_models);
        try out.field("context_limit", state.context_limit);
        try out.field("context_official", state.context_official);
        if (state.initial_context) |context| {
            try out.beginObject("initial_context");
            try out.field("tokens", context.tokens);
            try out.field("est", context.estimated);
            try out.field("limit", context.limit);
            try out.field("known", context.known);
            try out.endObject();
        } else try out.field("initial_context", @as(?u8, null));
        if (self.context) |context| {
            try out.beginObject("context");
            try out.field("tokens", context.tokens);
            try out.field("est", context.estimated);
            try out.field("limit", context.limit);
            try out.field("known", context.known);
            try out.endObject();
        } else try out.field("context", @as(?u8, null));
        try out.field("image_enabled", state.image_enabled);
        try out.field("image_model", state.image_model);
        try out.field("suggestion_model", state.suggestion_model);
        // Proxy projection: presence of a configuration is the only enable
        // state; address/port are the one non-secret host/port pair allowed on
        // the wire. Never a scheme, credential, header or path.
        try out.field("proxy_configured", state.proxy_configured);
        try out.field("proxy_address", state.proxy_address);
        try out.field("proxy_port", state.proxy_port);
        try encodeProxyModels(&out, state.proxy_models);
        // Dynamic child rows belong to snapshots, not the settings reply.
        try out.field("global_settings_available", state.global_settings_available);
        if (state.settings_notice) |n| {
            try out.beginObject("settings_notice");
            try out.field("kind", @tagName(n.kind));
            try out.field("id", n.event.id);
            try out.field("text", n.text);
            try out.endObject();
        } else try out.field("settings_notice", @as(?u8, null));
        try out.field("settings_error", if (state.settings_error) |err| @as(?[]const u8, @errorName(err)) else @as(?[]const u8, null));
        try out.field("effort", state.reasoning_effort.name());
        try out.field("pending_effort", if (state.pending_default_effort) |effort| effort.name() else @as(?[]const u8, null));
        try out.field("read_only", self.session.read_only);
        try out.field("project", self.project);
        try out.field("session", self.session.session_id);

        try out.beginObject("limits");
        try out.field("command_timeout_ms", state.limits.command_timeout_ms);
        try out.field("request_timeout_ms", state.limits.request_timeout_ms);
        try out.field("compaction_enabled", state.limits.compaction_enabled);
        try out.field("show_reported_usage", state.limits.show_reported_usage);
        try out.endObject();

        try out.beginArray("effort_levels");
        for (activity.effort_order) |effort| {
            if (!state.effort_levels.contains(effort)) continue;
            try out.arrayValue(effort.name().?);
        }
        try out.endArray();
        try out.field("effort_levels_known", state.effort_levels.mask != 0);

        try encodeModels(&out, "models", state.models, state.model_context_official, state.model_disabled);
        try encodeModels(&out, "image_models", state.image_models, null, null);
        try encodeModels(&out, "suggestion_models", state.suggestion_models, null, null);

        try out.beginArray("providers");
        for (state.model_providers) |provider| {
            try out.beginObjectElement();
            try out.field("name", provider.name);
            try out.field("allow_custom", provider.allow_custom);
            try out.field("source", @tagName(provider.source));
            if (provider.service) |service| try out.field("service", @tagName(service));
            try out.endObject();
        }
        try out.endArray();
        const frame = try out.finish();
        self.setup_quota_dirty = false;
        return frame;
    }

    /// Bounded model catalog projection: names plus capability numbers only.
    fn encodeModels(out: *protocol.Out, name: []const u8, models: []const cfg.Model, official: ?[]const bool, disabled: ?[]const bool) !void {
        try out.beginArray(name);
        for (models, 0..) |model, i| {
            try out.beginObjectElement();
            try out.field("name", model.name);
            try out.field("context_tokens", model.context_tokens);
            try out.field("protocol", @tagName(model.protocol));
            try out.field("output_tokens", model.output_tokens);
            if (official) |values| if (i < values.len) try out.field("official", values[i]);
            if (disabled) |values| if (i < values.len) try out.field("disabled", values[i]);
            try out.endObject();
        }
        try out.endArray();
        // One flag per catalog: the three calls share one root object, so a
        // single shared name would duplicate a field and be rejected by a
        // strict parser.
        var flag_buffer: [64]u8 = undefined;
        const flag = try std.fmt.bufPrint(&flag_buffer, "{s}_truncated", .{name});
        try out.field(flag, false);
    }

    /// Bounded proxy allowlist projection: model names only. The list is a
    /// public setting, so a truncated tail is reported instead of silently
    /// shortened; an empty list stays a real JSON array.
    fn encodeProxyModels(out: *protocol.Out, names: []const []const u8) !void {
        try out.beginArray("proxy_models");
        for (names) |name| try out.arrayValue(name);
        try out.endArray();
        try out.field("proxy_models_truncated", false);
    }

    fn handleModelSelect(self: *SessionHost, a: std.mem.Allocator, request: *const protocol.Request, connection_id: u64) ![]u8 {
        self.requireIdleControl(request, connection_id) catch |err| return errorReply(a, request.id, err);
        const name = request.stringField("name", protocol.max_name) catch |err| return errorReply(a, request.id, err);
        self.connection.selectModel(name) catch |err| return errorReply(a, request.id, err);
        self.refreshConnection();
        return okReply(a, request.id);
    }

    fn handleEffort(self: *SessionHost, a: std.mem.Allocator, request: *const protocol.Request, connection_id: u64) ![]u8 {
        self.requireEffortControl(request, connection_id) catch |err| return errorReply(a, request.id, err);
        const raw = request.stringField("value", 16) catch |err| return errorReply(a, request.id, err);
        const effort = activity.ReasoningEffort.fromName(raw);
        if (effort == .unknown or effort == .unspecified) return errorReply(a, request.id, error.InvalidInput);
        self.connection.setEffort(effort) catch |err| return errorReply(a, request.id, err);
        self.refreshConnection();
        var out = try protocol.Out.initOk(a, request.id);
        defer out.deinit();
        try out.field("value", self.connection.current().reasoning_effort.name());
        return out.finish();
    }

    fn handleCycleEffort(self: *SessionHost, a: std.mem.Allocator, request: *const protocol.Request, connection_id: u64) ![]u8 {
        self.requireEffortControl(request, connection_id) catch |err| return errorReply(a, request.id, err);
        const callback = self.connection.cycle_effort_fn orelse return errorReply(a, request.id, error.Unsupported);
        const effort = callback(self.connection.context) catch |err| return errorReply(a, request.id, err);
        self.refreshConnection();
        var out = try protocol.Out.initOk(a, request.id);
        defer out.deinit();
        try out.field("value", effort.name());
        return out.finish();
    }

    fn handleLogout(self: *SessionHost, a: std.mem.Allocator, request: *const protocol.Request, connection_id: u64) ![]u8 {
        self.requireIdleControl(request, connection_id) catch |err| return errorReply(a, request.id, err);
        const alias = request.stringField("provider", 64) catch |err| return errorReply(a, request.id, err);
        self.connection.logout(alias) catch |err| return errorReply(a, request.id, err);
        self.refreshConnection();
        return okReply(a, request.id);
    }

    fn handleLogin(self: *SessionHost, a: std.mem.Allocator, request: *const protocol.Request, connection_id: u64) ![]u8 {
        self.requireIdleControl(request, connection_id) catch |err| return errorReply(a, request.id, err);
        const key = request.stringField("key", 4096) catch |err| return errorReply(a, request.id, err);
        defer std.crypto.secureZero(u8, @constCast(key));
        if (request.field("provider") != null) {
            const slug = request.optionalString("provider") orelse return errorReply(a, request.id, error.InvalidInput);
            const scoped = std.mem.eql(u8, slug, protocol.bailian_workspace_login);
            const provider: providers.Id = if (scoped) .bailian else providerFromSlug(slug) orelse return errorReply(a, request.id, error.InvalidInput);
            const workspace: cfg.providers.BailianWorkspace = if (request.field("workspace") != null) blk: {
                if (provider != .bailian) return errorReply(a, request.id, error.InvalidInput);
                const value = request.stringField("workspace", 63) catch return errorReply(a, request.id, error.InvalidInput);
                break :blk cfg.providers.BailianWorkspace.parse(value) catch return errorReply(a, request.id, error.InvalidInput);
            } else .{};
            if (scoped and workspace.len == 0) return errorReply(a, request.id, error.InvalidInput);
            self.connection.configureProviderAt(provider, key, workspace) catch |err| return errorReply(a, request.id, err);
        } else {
            if (request.field("workspace") != null) return errorReply(a, request.id, error.InvalidInput);
            self.connection.configure(key) catch |err| return errorReply(a, request.id, err);
        }
        self.refreshConnection();
        return okReply(a, request.id);
    }

    fn handlePreference(self: *SessionHost, a: std.mem.Allocator, request: *const protocol.Request, connection_id: u64) ![]u8 {
        self.requireIdleControl(request, connection_id) catch |err| return errorReply(a, request.id, err);
        const key_name = request.stringField("key", 64) catch |err| return errorReply(a, request.id, err);
        const key = std.meta.stringToEnum(settings_preferences.Key, key_name) orelse return errorReply(a, request.id, error.InvalidInput);
        const raw_value = request.optionalU64("value") catch return errorReply(a, request.id, error.BadRequest);
        const value: ?u32 = if (raw_value) |parsed| @intCast(@min(parsed, std.math.maxInt(u32))) else null;
        const callback = self.connection.preference_fn orelse return errorReply(a, request.id, error.Unsupported);
        callback(self.connection.context, key, value) catch |err| return errorReply(a, request.id, err);
        self.refreshConnection();
        return okReply(a, request.id);
    }

    fn helperChoice(request: *const protocol.Request) !tui.Connection.ModelChoice {
        if (request.boolField("off", false) catch return error.BadRequest) return .off;
        const name = try request.stringField("name", @import("../ui/settings_model_picker.zig").max_name_bytes);
        if (name.len == 0) return error.InvalidInput;
        return .{ .model = name };
    }

    fn handleHelperModel(self: *SessionHost, a: std.mem.Allocator, request: *const protocol.Request, connection_id: u64) ![]u8 {
        self.requireIdleControl(request, connection_id) catch |err| return errorReply(a, request.id, err);
        const choice = helperChoice(request) catch |err| return errorReply(a, request.id, err);
        const callback = (switch (request.op) {
            .image_model => self.connection.image_fn,
            .suggestion_model => self.connection.suggestion_model_fn,
            else => unreachable,
        }) orelse return errorReply(a, request.id, error.Unsupported);
        callback(self.connection.context, choice) catch |err| return errorReply(a, request.id, err);
        self.refreshConnection();
        var out = try protocol.Out.initOk(a, request.id);
        defer out.deinit();
        if (request.op == .suggestion_model) try out.field("suggestion_floor", self.session.suggestion_view.generation);
        return out.finish();
    }

    /// Proxy allowlist mutation. The wire carries only one exact
    /// provider/raw-model id and an explicit enable flag; the owner callback
    /// decides whether an endpoint may exist. Nothing here creates one.
    fn handleProxyModel(self: *SessionHost, a: std.mem.Allocator, request: *const protocol.Request, connection_id: u64) ![]u8 {
        self.requireIdleControl(request, connection_id) catch |err| return errorReply(a, request.id, err);
        const name = request.stringField("name", protocol.max_name) catch |err| return errorReply(a, request.id, err);
        if (name.len == 0) return errorReply(a, request.id, error.InvalidInput);
        const enabled = request.requiredBool("enabled") catch |err| return errorReply(a, request.id, err);
        const callback = self.connection.proxy_fn orelse return errorReply(a, request.id, error.Unsupported);
        callback(self.connection.context, name, enabled) catch |err| return errorReply(a, request.id, err);
        self.refreshConnection();
        return okReply(a, request.id);
    }

    /// Explicit proxy endpoint mutation. `value` is mandatory and strict: an
    /// empty string clears the configured endpoint, anything else must parse as
    /// a bare host:port (or [IPv6]:port). The endpoint is validated locally
    /// before the owner callback so a malformed request never reaches it, and a
    /// failed save never republishes a settings projection.
    fn handleProxyAddress(self: *SessionHost, a: std.mem.Allocator, request: *const protocol.Request, connection_id: u64) ![]u8 {
        self.requireIdleControl(request, connection_id) catch |err| return errorReply(a, request.id, err);
        const value = request.stringField("value", cfg.max_proxy_endpoint_bytes) catch |err| return errorReply(a, request.id, err);
        _ = cfg.parseProxyEndpoint(value) catch return errorReply(a, request.id, error.InvalidProxyEndpoint);
        const callback = self.connection.proxy_address_fn orelse return errorReply(a, request.id, error.Unsupported);
        callback(self.connection.context, value) catch |err| return errorReply(a, request.id, err);
        self.refreshConnection();
        return okReply(a, request.id);
    }

    fn handleCodexLogin(self: *SessionHost, a: std.mem.Allocator, request: *const protocol.Request, connection_id: u64) ![]u8 {
        const epoch = request.u64Field("epoch") catch return errorReply(a, request.id, error.BadRequest);
        self.requireControl(connection_id, epoch) catch |err| return errorReply(a, request.id, err);
        const action = request.stringEnum(std.meta.Tag(codex_login.Action), "action") catch return errorReply(a, request.id, error.BadRequest);
        const generation = request.u64Field("generation") catch return errorReply(a, request.id, error.BadRequest);
        if (action != .submit and request.field("callback") != null) return errorReply(a, request.id, error.BadRequest);
        switch (action) {
            .start => {
                if (self.closing) return errorReply(a, request.id, error.Unavailable);
                if (generation != 0) return errorReply(a, request.id, error.InvalidSequence);
                self.ensureIdle() catch |err| return errorReply(a, request.id, err);
                if (self.fatal != null) return errorReply(a, request.id, error.Unavailable);
                self.session.startCodexLogin() catch |err| return errorReply(a, request.id, err);
            },
            .cancel => self.session.cancelCodexLogin(generation) catch |err| return errorReply(a, request.id, err),
            .submit => {
                const callback = request.stringField("callback", codex_login.max_callback_bytes) catch |err| return errorReply(a, request.id, err);
                self.session.submitCodexLogin(generation, callback) catch |err| return errorReply(a, request.id, err);
            },
        }
        return okReply(a, request.id);
    }

    fn handleRefresh(self: *SessionHost, a: std.mem.Allocator, request: *const protocol.Request, connection_id: u64) ![]u8 {
        self.requireIdleControl(request, connection_id) catch |err| return errorReply(a, request.id, err);
        const callback = self.connection.refresh_models_fn orelse return errorReply(a, request.id, error.Unsupported);
        callback(self.connection.context) catch |err| return errorReply(a, request.id, err);
        var out = try protocol.Out.initOk(a, request.id);
        defer out.deinit();
        try protocol.encodeMetadataRefresh(&out, self.session.metadata_refresh);
        return out.finish();
    }

    fn handlePollMetadata(self: *SessionHost, a: std.mem.Allocator, request: *const protocol.Request, connection_id: u64) ![]u8 {
        // Read-only projection poll: socket-bound but never epoch-bound, so a
        // viewer can render its first frame before control is established.
        self.requireIdleSocket(connection_id) catch |err| return errorReply(a, request.id, err);
        _ = request.boolField("wait", false) catch return errorReply(a, request.id, error.BadRequest);
        const callback = self.connection.poll_models_fn orelse return errorReply(a, request.id, error.Unsupported);
        // The backend idle guard is authoritative; the client's polling hint is not owner state.
        const models_changed = callback(self.connection.context, true);
        // Quota is pumped at dispatch entry, independently of model refresh.
        if (models_changed) self.view_revision +%= 1;
        const changed = models_changed or self.setup_quota_dirty;
        var out = try protocol.Out.initOk(a, request.id);
        defer out.deinit();
        try out.field("changed", changed);
        // A setup-only launcher has no watch. Reuse the existing changed reply;
        // a quiet probe still returns only the original boolean.
        if (changed) try protocol.encodeMetadataRefresh(&out, self.session.metadata_refresh);
        const frame = try out.finish();
        self.setup_quota_dirty = false;
        return frame;
    }

    // -----------------------------------------------------------------------
    // Close / shutdown
    // -----------------------------------------------------------------------

    fn handleClose(self: *SessionHost, a: std.mem.Allocator, request: *const protocol.Request, connection_id: u64) ![]u8 {
        const epoch = request.u64Field("epoch") catch return errorReply(a, request.id, error.BadRequest);
        const force = request.boolField("force", false) catch return errorReply(a, request.id, error.BadRequest);
        self.requireControl(connection_id, epoch) catch |err| return errorReply(a, request.id, err);
        if (self.task != null and !force) {
            var out = try protocol.Out.initOk(a, request.id);
            defer out.deinit();
            try out.field("accepted", false);
            return out.finish();
        }
        self.shutdown() catch |err| return errorReply(a, request.id, err);
        var out = try protocol.Out.initOk(a, request.id);
        defer out.deinit();
        try out.field("accepted", true);
        return out.finish();
    }

    fn handleShutdown(self: *SessionHost, a: std.mem.Allocator, request: *const protocol.Request, owner_authorized: bool) ![]u8 {
        if (!owner_authorized) return errorReply(a, request.id, error.Unavailable);
        self.shutdown() catch |err| return errorReply(a, request.id, err);
        var out = try protocol.Out.initOk(a, request.id);
        defer out.deinit();
        try out.field("saved", self.saved_on_shutdown);
        try out.field("session", self.session.session_id);
        return out.finish();
    }

    fn encodeSynthetic(a: std.mem.Allocator, event: r.Event, meta: protocol.EventMeta) ![]u8 {
        return protocol.encodeEventMeta(a, event, meta);
    }
};

fn providerFromSlug(slug: []const u8) ?providers.Id {
    for (providers.Id.all) |provider| {
        if (std.mem.eql(u8, provider.slug(), slug)) return provider;
    }
    return null;
}

// ---------------------------------------------------------------------------
// Isolated lifecycle test (temp HOME/project, no network, no real config)
// ---------------------------------------------------------------------------

// The first real Runtime model call is held while the owner changes thinking.
// Both the gate and owner-side waits are bounded even on assertion failure.

// A deterministic source implements only the Session FIFO contract. The
// tests below exercise the actual pump/admission path, not a Bridge producer.

// A boundary spy deliberately models the owner-idle argument, not client wait.

// Regression: the snapshot reply used to encode a `Snapshot` whose preview
// slices pointed at the already-returned `snapshotFor` frame. It only passed
// while at most one short preview was queued. Two owned Inbox entries now
// exercise the full reply path (`Out` + `encodeSnapshot`) after stack churn, so
// storage must be caller-owned and every field must come from one Inbox
// snapshot.

// ---------------------------------------------------------------------------
// Focused settings-projection tests (no network, no real config, no API key)
// ---------------------------------------------------------------------------

// Owner-side projection wrapper: keeps every real snapshot field and only
// substitutes the two cleanup budgets, so the reply is checked against values
// a hardcoded encoder could never match by accident.

// Records whether one settings mutation actually reached the owner callback.

// Exact `"name":value,` projection of one public budget field. The limits
// object is a flat scalar envelope, so the field name plus the exact digits
// and their separator identifies the value without ambiguity.

// Records every proxy mutation that actually reached the owner callback. The
// name is copied into owned storage because the request document dies first.

// Owner-side projection wrapper for the public proxy settings only.

// Records the exact endpoint string handed to the owner callback. The value is
// copied because the request document dies before the assertion runs.

// Test-only pairing of a fake settings view with the endpoint recorder. Both
// the current projection and the save callback share one hosted context, so a
// raw cast to either half would corrupt the other; every entry point forwards
// to its own half instead.

// Settings view that overrides only the catalog slices, so the reply can be
// checked with more than one model, provider and effort level.

// The whole reply must parse: the frontend runs `json.loads` over it, so a
// missing comma between array elements is a hard startup failure even though
// every field is present.
