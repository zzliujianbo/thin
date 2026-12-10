//! Remote session client: the only implementation of `ui/session_client.zig`
//! `VTable`, connected to a real per-user Unix RPC worker (see `protocol.zig`).
//!
//! Ownership rules enforced here:
//! - The UI never dereferences a Runtime. `tui.Connection.State.runtime` stays
//!   null; `available` says whether a worker session is attached and usable.
//! - The worker owns tasks, the queue, approvals and checkpoints. This client
//!   only submits, acknowledges, renders and manages views.
//! - Every borrowed wire string is copied into a client-owned arena (snapshot /
//!   settings projection) or into an owned `session_client.Item` before the
//!   frame buffer is freed. No pointer, `rawcfg`, key or native replay crosses
//!   into the UI.
//! - A lost socket means "the view is gone", never "the task was canceled".
//!   Nothing here re-sends a billable submission on its own.
const std = @import("std");
const cli = @import("../app/cli.zig");
const core_config = @import("../core/config.zig");
const ids = @import("../app/session_id.zig");
const p = @import("../core/protocol.zig");
const r = @import("../core/runtime.zig");
const preferences = @import("../core/settings.zig");
const shared = @import("../presentation.zig");
const bridge_module = @import("../ui/bridge.zig");
const util_json = @import("../util/json.zig");
const settings_model_picker = @import("../ui/settings_model_picker.zig");
const picker_module = @import("../ui/model_picker.zig");
const session_client = @import("../ui/session_client.zig");
const tui = @import("../ui/tui.zig");
const resume_store = @import("../app/resume_store.zig");
const fs = @import("../platform/filesystem.zig");
const protocol = @import("protocol.zig");
const background = @import("../core/background_status.zig");
const subtask = @import("../core/subagent_status.zig");
const suggestion = @import("../core/suggestion.zig");
const registry = @import("registry.zig");
const spawn = @import("spawn.zig");
const unix = @import("unix.zig");
const StreamReceiver = @import("stream_receiver.zig").Receiver;
const remote_action = @import("../ui/remote_action.zig");
const codex_login = @import("../core/codex_login.zig");

const Io = std.Io;
const Registry = registry.Registry;
const Workers = spawn.Workers;
/// Wire protocol id type used by `core/config.Model.protocol`.
const ProtocolKind = @TypeOf(@as(core_config.Model, undefined).protocol);

/// Compare owned public settings, excluding only the envelope id and the
/// independently published runtime observation. Depth exhaustion is changed.
fn publicSettingsEqual(left: std.json.Value, right: std.json.Value, depth: usize) bool {
    if (depth > 64 or std.meta.activeTag(left) != std.meta.activeTag(right)) return false;
    return switch (left) {
        .null => true,
        .bool => |v| v == right.bool,
        .integer => |v| v == right.integer,
        .float => |v| v == right.float,
        .number_string => |v| std.mem.eql(u8, v, right.number_string),
        .string => |v| std.mem.eql(u8, v, right.string),
        .array => |v| blk: {
            const other = right.array.items;
            if (v.items.len != other.len) break :blk false;
            for (v.items, other) |item, matching| {
                if (!publicSettingsEqual(item, matching, depth + 1)) break :blk false;
            }
            break :blk true;
        },
        .object => |v| blk: {
            const other = right.object;
            var count: usize = 0;
            var it = v.iterator();
            while (it.next()) |entry| {
                const key = entry.key_ptr.*;
                if (depth == 0 and (std.mem.eql(u8, key, "id") or std.mem.eql(u8, key, "context"))) continue;
                count += 1;
                const matching = other.get(key) orelse break :blk false;
                if (!publicSettingsEqual(entry.value_ptr.*, matching, depth + 1)) break :blk false;
            }
            var other_count: usize = 0;
            var other_it = other.iterator();
            while (other_it.next()) |entry| {
                const key = entry.key_ptr.*;
                if (depth == 0 and (std.mem.eql(u8, key, "id") or std.mem.eql(u8, key, "context"))) continue;
                other_count += 1;
            }
            break :blk count == other_count;
        },
    };
}

/// Bounded wait budgets. All of them are finite: there is no infinite wait.
const join_timeout_ms: u32 = 5_000;
const quick_timeout_ms: u32 = 4_000;
const finish_timeout_ms: u32 = 60_000;
const control_socket = "daemon.sock";
/// A pending receipt whose owner state cannot be queried is never blindly
/// resubmitted; the user must attach the original session first.
const receipt_unknown_notice = "Receipt state unknown; not resubmitted. Attach the original session to verify it.";

/// Canonical digest of one logical submission (kind + exact text).
fn submissionDigest(kind: session_client.TaskKind, text: []const u8) [32]u8 {
    var digest: [32]u8 = undefined;
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(&[_]u8{@backingInt(kind)});
    hasher.update(text);
    hasher.final(&digest);
    return digest;
}

/// Owner answer for one unconfirmed receipt (side-effect free).
const ReceiptQuery = union(enum) { accepted: u64, rejected, unknown };

/// Outcome of one candidate attach. Only `gone` proves there is no owner left;
/// `unknown` (timeout, permission, identity, protocol) must never authorize a
/// second writer for the same history.

// ---------------------------------------------------------------------------
// Wire errors -> the exact `anyerror` values the frontend switches on.
// ---------------------------------------------------------------------------

fn wireError(code: protocol.ErrorCode) anyerror {
    return switch (code) {
        .bad_request, .protocol => error.ProtocolError,
        .stale_control => error.StaleControl,
        .busy => error.Busy,
        .unavailable => error.Unavailable,
        .not_found => error.SessionNotFound,
        .invalid_input => error.InvalidInput,
        .input_too_large => error.InputTooLarge,
        .queue_full => error.QueueFull,
        .queue_empty => error.QueueEmpty,
        .unsupported => error.Unsupported,
        .canceled => error.Canceled,
        .permission_expired => error.PermissionExpired,
        .no_official_provider => error.NoOfficialProvider,
        .metadata_refresh_busy => error.MetadataRefreshBusy,
        .thinking_capabilities_loading => error.ThinkingCapabilitiesLoading,
        .thinking_capabilities_unknown => error.ThinkingCapabilitiesUnknown,
        .no_retry_available => error.NoRetryAvailable,
        .transport => error.Transport,
        .internal => error.RemoteFailure,
    };
}

/// Socket-level failures collapse into one transport class: the caller must
/// not distinguish them, and no local error value crosses the wire.
fn transport(_: anyerror) anyerror {
    return error.Transport;
}

fn checkpointReadError(err: anyerror) anyerror {
    return switch (err) {
        error.OutOfMemory, error.Canceled, error.InvalidResumeLength, error.UnsafeResumeFile => err,
        else => error.CheckpointUnreadable,
    };
}

// ---------------------------------------------------------------------------
// Bounded JSON
// ---------------------------------------------------------------------------

const Response = struct {
    doc: std.json.Parsed(std.json.Value),
    object: std.json.ObjectMap,
    a: std.mem.Allocator,

    fn deinit(self: *Response) void {
        self.doc.deinit();
        self.* = undefined;
    }

    fn field(self: *const Response, name: []const u8) ?std.json.Value {
        return self.object.get(name);
    }

    fn text(self: *const Response, name: []const u8) ?[]const u8 {
        return switch (self.field(name) orelse return null) {
            .string => |s| s,
            else => null,
        };
    }

    fn uint(self: *const Response, name: []const u8) ?u64 {
        return valueU64(self.field(name) orelse return null);
    }

    fn flag(self: *const Response, name: []const u8, default: bool) bool {
        return switch (self.field(name) orelse return default) {
            .bool => |b| b,
            else => default,
        };
    }
};

const valueU64 = util_json.valueU64;

fn decodeBackgroundView(a: std.mem.Allocator, value: std.json.Value) !background.View {
    const obj = switch (value) {
        .object => |v| v,
        else => return error.ProtocolError,
    };
    if (obj.count() != 3) return error.ProtocolError;
    const count = valueU64(obj.get("active_count") orelse return error.ProtocolError) orelse return error.ProtocolError;
    const latest = obj.get("latest") orelse return error.ProtocolError;
    if ((count == 0) != (latest == .null)) return error.ProtocolError;
    var result: background.View = .{ .active_count = std.math.cast(usize, count) orelse return error.ProtocolError, .latest = if (latest == .null) null else protocol.decodeJob(latest) catch return error.ProtocolError };
    const rows = obj.get("rows") orelse return error.ProtocolError;
    if (rows != .array or rows.array.items.len != @min(result.active_count, background.max_preview_rows)) return error.ProtocolError;
    const owned = try a.alloc(background.Job, rows.array.items.len);
    errdefer a.free(owned);
    for (rows.array.items, owned) |entry, *row| row.* = protocol.decodeJob(entry) catch return error.ProtocolError;
    result.preview = owned;
    return result;
}

const quota_view = @import("../core/quota.zig");

fn quotaUint(comptime T: type, value: ?std.json.Value) !?T {
    const v = value orelse return error.ProtocolError;
    if (v == .null) return null;
    return std.math.cast(T, valueU64(v) orelse return error.ProtocolError) orelse error.ProtocolError;
}

fn decodeQuota(obj: std.json.ObjectMap) !quota_view.View {
    const value = obj.get("quota") orelse return .{};
    if (value != .object) return error.ProtocolError;
    const q = value.object;
    const status = q.get("status") orelse return error.ProtocolError;
    if (status != .string) return error.ProtocolError;
    var view: quota_view.View = .{ .status = std.meta.stringToEnum(quota_view.Status, status.string) orelse return error.ProtocolError };
    const provider = q.get("provider") orelse return error.ProtocolError;
    if (provider != .null) {
        if (provider != .string) return error.ProtocolError;
        view.provider = core_config.providers.Id.fromSlug(provider.string) orelse return error.ProtocolError;
    }
    const available = q.get("available") orelse return error.ProtocolError;
    if (available != .null) view.available = valueBool(available) orelse return error.ProtocolError;
    view.stale = valueBool(q.get("stale") orelse return error.ProtocolError) orelse return error.ProtocolError;
    view.updated_unix = try quotaUint(i64, q.get("updated_unix"));
    inline for (.{ "cny", "usd" }) |key| {
        const amount = q.get(key) orelse return error.ProtocolError;
        if (amount != .null) {
            if (amount != .string) return error.ProtocolError;
            @field(view, key) = quota_view.Amount.parse(amount.string) catch return error.ProtocolError;
        }
    }
    inline for (.{ "primary", "secondary", "monthly" }) |key| {
        const window = q.get(key) orelse return error.ProtocolError;
        if (window != .null) {
            if (window != .object) return error.ProtocolError;
            const used = (try quotaUint(u8, window.object.get("used_percent"))) orelse return error.ProtocolError;
            if (used > 100) return error.ProtocolError;
            @field(view, key) = .{ .used_percent = used, .duration_seconds = try quotaUint(u32, window.object.get("duration_seconds")), .reset_unix = try quotaUint(i64, window.object.get("reset_unix")) };
        }
    }
    return view;
}

fn decodeSessionTotals(obj: std.json.ObjectMap) !@import("../core/session_usage.zig").Totals {
    // Older v12 owners do not publish these observational fields. Their
    // missing history is unknown, never a reported lifetime zero.
    const value = obj.get("usage_totals") orelse return .{ .incomplete = true };
    if (value != .object) return error.ProtocolError;
    var totals: @import("../core/session_usage.zig").Totals = .{};
    inline for (.{ "input", "output", "total" }) |name|
        @field(totals, name) = valueU64(value.object.get(name) orelse return error.ProtocolError) orelse return error.ProtocolError;
    totals.incomplete = valueBool(value.object.get("incomplete") orelse return error.ProtocolError) orelse return error.ProtocolError;
    return totals;
}

const refresh_event = @import("../core/metadata_refresh.zig");

fn refreshTag(comptime T: type, object: std.json.ObjectMap, key: []const u8) !T {
    const value = object.get(key) orelse return error.ProtocolError;
    if (value != .string) return error.ProtocolError;
    return std.meta.stringToEnum(T, value.string) orelse error.ProtocolError;
}

fn decodeRefresh(obj: std.json.ObjectMap) !refresh_event.Event {
    const value = obj.get("metadata_refresh") orelse return error.ProtocolError;
    if (value == .null) return .{};
    if (value != .object or value.object.count() != 5) return error.ProtocolError;
    const event: refresh_event.Event = .{
        .generation = valueU64(value.object.get("generation") orelse return error.ProtocolError) orelse return error.ProtocolError,
        .revision = valueU64(value.object.get("revision") orelse return error.ProtocolError) orelse return error.ProtocolError,
        .origin = try refreshTag(refresh_event.Origin, value.object, "origin"),
        .phase = try refreshTag(refresh_event.Phase, value.object, "phase"),
        .result = try refreshTag(refresh_event.Result, value.object, "result"),
    };
    if (!event.valid()) return error.ProtocolError;
    return event;
}

fn decodeSuggestion(obj: std.json.ObjectMap) !suggestion.View {
    const value = obj.get("suggestion") orelse return error.ProtocolError;
    if (value != .object or value.object.count() != 3) return error.ProtocolError;
    const generation = valueU64(value.object.get("generation") orelse return error.ProtocolError) orelse return error.ProtocolError;
    const tag = value.object.get("status") orelse return error.ProtocolError;
    const text = value.object.get("text") orelse return error.ProtocolError;
    if (tag != .string or text != .string) return error.ProtocolError;
    const status = std.meta.stringToEnum(suggestion.Status, tag.string) orelse return error.ProtocolError;
    if (status != .idle and generation == 0) return error.ProtocolError;
    if (status != .ready) {
        if (text.string.len != 0) return error.ProtocolError;
        return .{ .generation = generation, .status = status };
    }
    const checked = suggestion.Text.from(text.string);
    if (checked.len == 0) return error.ProtocolError;
    return .{ .generation = generation, .status = status, .text = checked };
}

/// Unrecognized peer text never becomes UI text. Missing means healthy (also
/// permits older owners that did not publish recording diagnostics).
fn storageFailure(value: ?std.json.Value) !?anyerror {
    const field = value orelse return null;
    if (field == .null) return null;
    if (field != .string) return error.ProtocolError;
    return @as(?anyerror, protocol.namedStorageError(field.string) orelse error.StorageFailure);
}

fn valueBool(value: std.json.Value) ?bool {
    return switch (value) {
        .bool => |b| b,
        else => null,
    };
}

fn parseObject(a: std.mem.Allocator, bytes: []const u8) !Response {
    if (bytes.len == 0 or bytes.len > protocol.max_response) return error.ProtocolError;
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.ProtocolError;
    @import("../app/json_bound.zig").validate(a, bytes) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.ProtocolError;
    const doc = std.json.parseFromSlice(std.json.Value, a, bytes, .{ .allocate = .alloc_always, .duplicate_field_behavior = .@"error" }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.ProtocolError,
    };
    errdefer doc.deinit();
    const object = switch (doc.value) {
        .object => |value| value,
        else => return error.ProtocolError,
    };
    if (object.count() > 64) return error.ProtocolError;
    return .{ .doc = doc, .object = object, .a = a };
}

/// One request being built. `finish` on error keeps the builder consistent.
const Request = struct {
    owner: *Client,
    out: protocol.Out,
    id: u64,
    op: protocol.Op,
    /// Which socket `exchange` must use. Built by `request` (worker) or
    /// `controlRequest` (daemon control); never inferred from the payload.
    target: Target = .worker,

    const Target = enum { worker, control };

    fn put(self: *Request, name: []const u8, value: anytype) !void {
        try self.out.field(name, value);
    }

    fn deinit(self: *Request) void {
        // Includes partial login encoding when building or sending fails.
        std.crypto.secureZero(u8, self.out.buf.items);
        self.out.deinit();
    }

    fn exchange(self: *Request, timeout_ms: u32) !Response {
        const client = self.owner;
        // Control frames are finished by `controlExchange` exactly once; the
        // worker path finishes here. Never call `finish` twice on one request.
        if (self.target == .control) return client.controlExchange(self, timeout_ms);
        const bytes = try self.out.finish();
        defer {
            std.crypto.secureZero(u8, bytes);
            self.out.a.free(bytes);
        }
        const conn = if (client.conn) |*value| value else return error.Unavailable;
        conn.writeFrame(bytes, client.waitFor(timeout_ms)) catch |err| {
            client.loseView();
            return transport(err);
        };
        return client.readResponse(self.id, timeout_ms);
    }
};

// ---------------------------------------------------------------------------
// Cached owner projections (no allocations except the settings document)
// ---------------------------------------------------------------------------

const max_preview_bytes = 96;

const BoundQuota = struct { binding: u64 = 0, view: quota_view.View = .{} };

const SnapshotCache = struct {
    quota: BoundQuota = .{},
    usage_totals: @import("../core/session_usage.zig").Totals = .{ .incomplete = true },
    log_error: ?anyerror = null,
    checkpoint_error: ?anyerror = null,
    title_error: ?anyerror = null,
    suggestion: suggestion.View = .{},
    metadata_refresh: refresh_event.Event = .{},
    background: background.View = .{},
    tasks: subtask.View = .{},
    valid: bool = false,
    codex_login: codex_login.View = .{},
    busy: bool = false,
    phase: ?r.State = null,
    task: u64 = 0,
    kind: session_client.TaskKind = .prompt,
    epoch: u64 = 0,
    /// The owner published an `epoch` field. Only an explicit value may revoke
    /// control; an absent field is "unknown", not "no controller".
    epoch_known: bool = false,
    revision: u64 = 0,
    steering: u32 = 0,
    follow_up: u32 = 0,
    newest_id: ?u64 = null,
    newest_bytes: u64 = 0,
    context: ?r.ContextSnapshot = null,
    preview_count: u8 = 0,
    previews: [session_client.max_previews]Preview = @splat(.{}),

    const Preview = struct {
        id: u64 = 0,
        kind: session_client.QueueKind = .steering,
        len: u8 = 0,
        text: [max_preview_bytes]u8 = undefined,
    };
};

/// Public, nonsecret settings projection. Scalars are copied; string and model
/// slices point into `doc`, which stays alive until the next settings reply.
const Pub = struct {
    quota_binding: u64 = 0,
    // Only a settings reply from this launcher's private setup control socket.
    setup_quota: ?quota_view.View = null,
    doc: ?std.json.Parsed(std.json.Value) = null,
    /// Owner-declared readiness: a local Runtime exists or a remote setup/session
    /// is usable. Only an explicit `true` from the owner sets this; missing or
    /// malformed fields stay false (never inferred from a model string).
    available: bool = false,
    model: []const u8 = "",
    selection: []const u8 = "",
    base_url: []const u8 = "",
    provider: ?core_config.providers.Id = null,
    effort: shared.ReasoningEffort = .unspecified,
    effort_levels: shared.activity.EffortSet = .{},
    configured: u8 = 0,
    read_only: bool = false,
    image_enabled: bool = false,
    image_model: ?[]const u8 = null,
    suggestion_model: ?[]const u8 = null,
    /// Public proxy state: whether the owner has a proxy allowlist, the exact
    /// bounded model ids on it, and the one non-secret host/port pair. Never a
    /// scheme, credential, header or path. The address borrows `doc`.
    proxy_configured: bool = false,
    proxy_address: ?[]const u8 = null,
    proxy_port: u16 = 0,
    proxy_models: []const []const u8 = &.{},
    context_limit: u32 = 0,
    allow_custom: bool = true,
    pending_effort: ?shared.ReasoningEffort = null,
    settings_error: ?anyerror = null, // Last valid settings reply from this owner, never a client read error.
    notice: ?@import("../presentation/settings_notice.zig") = null,
    limits: core_config.Limits = .{},
    models: []core_config.Model = &.{},
    providers: []picker_module.Provider = &.{},
    context_official: []bool = &.{},
    disabled: []bool = &.{},
    image_models: []core_config.Model = &.{},
    suggestion_models: []core_config.Model = &.{},
};

// ---------------------------------------------------------------------------
// Client
// ---------------------------------------------------------------------------

const ClientMode = enum { foreground, connect };

pub const Client = struct {
    a: std.mem.Allocator,
    request_wiping: core_config.WipingAllocator,
    io: std.Io,
    uid: u32,
    environ: ?*const std.process.Environ.Map,
    mode: ClientMode,
    // SSH control dials (including reconnects) are pinned to the daemon that
    // handed this process its socket. A missing endpoint is never local mode.
    required_daemon_pid: ?u32 = null,

    /// Launcher root (HOME) and the initial launcher directory. The next
    /// explicit submission creates a session there.
    root: []u8,
    launcher: []u8,

    /// Worker session connection, or null while launcher-only/detached.
    conn: ?unix.Connection = null,
    /// The receive task owns a distinct read-only subscription fd. UI-side
    /// projection only consumes complete locally queued frames.
    stream: ?*StreamReceiver = null,
    stream_snapshot: ?[]u8 = null,
    resume_snapshot_pending: bool = false,
    terminal_replay_through: u64 = 0, // Initial watch watermark, not a display ACK or control snapshot floor.
    stream_retry_after: i64 = 0,
    cache_floor: u64 = 0,
    control: ?unix.Connection = null,
    setup_active: bool = false,
    supports_managed_sessions: bool = false,
    session: ?ids.Id = null,
    /// Canonical project reported by the verified owner of the current view.
    view_project: ?[]u8 = null,
    // Worker-local IDs and controller epochs can coincide across projects.
    view_serial: u64 = 0,
    epoch: u64 = 0,
    next_req: u64 = 0,
    /// Set only while a communication owner task has exclusive access.
    wait_cancel: ?*const p.Cancellation = null,
    wait_progress_context: ?*anyopaque = null,
    wait_progress_fn: ?*const fn (?*anyopaque) anyerror!void = null,
    in_wait_progress: bool = false,
    stream_recovery_pending: bool = false,
    suggestion_fence: std.atomic.Value(u64) = .init(1),
    /// A successful save may overtake already queued ordered watch frames.
    suggestion_save_floor: u64 = 0,
    suggestion_stamp: u64 = 0,
    publication_revision: u64 = 0,
    configuration_revision: u64 = 0,
    stream_publication_revision: u64 = 0,
    watch_rebuild_pending: bool = false,
    /// Activity sampled on an event page, not an ordered foreground snapshot.
    activity_publication_revision: u64 = 0,
    activity_tasks_changed: bool = false,
    activity_jobs_changed: bool = true,
    have_page_activity: bool = false,

    /// One submission that may or may not have been accepted. Kept across a
    /// transport failure so an explicit re-submit reuses the same receipt.
    receipt: ?Receipt = null,
    /// Suppress the owner echo of the prompt this UI already rendered.
    suppress: ?struct { digest: [32]u8, armed: bool } = null,

    reg: ?Registry = null,
    workers: ?Workers = null,
    dir: ?unix.Directory = null,
    auto_refresh: bool = true,
    /// Candidate admission waits for the initial snapshot/baseline pages.
    /// Focused tests shorten this to prove timeout handling without 5s waits.
    candidate_timeout_ms: u32 = join_timeout_ms,

    /// Display cursors for the ordered snapshot+delta stream.
    cursor: u64 = 0,
    need_history: bool = false,
    dirty: bool = true,
    initial_settings_loading: bool = false,
    poll_error: ?anyerror = null,

    /// Published projections with a stable address for the VTable.
    snap: session_client.Snapshot = .{},
    /// Owned startup user prompts, independent of the display-history ring.
    input_history: std.ArrayList([]u8) = .empty,
    state: tui.Connection.State = baseState(),
    /// Ping-pong arenas: the published projection stays valid until the next
    /// rebuild, so the UI never reads freed wire memory.
    arenas: [2]std.heap.ArenaAllocator = undefined,
    arena_index: u1 = 0,

    cache: SnapshotCache = .{},
    pubcfg: Pub = .{},
    advisory_sequence: u64 = 0,
    pending: std.ArrayList(session_client.Item) = .empty,
    /// Locators this launcher really published for workers it owns. Kept so a
    /// later owner_instance/generation for the same id is never overwritten.
    published: std.ArrayList(Published) = .empty,

    const Published = struct { id: ids.Id, project: []u8, endpoint: []u8 };

    const Receipt = struct {
        /// Cryptographically random, non-zero. The owner dedups submissions by
        /// this value alone, so it must never be derived from a per-frontend
        /// counter: two fresh frontends would otherwise mint the same receipt.
        req: u64,
        kind: session_client.TaskKind,
        digest: [32]u8,
        /// Session identity this receipt belongs to. A retry may only reuse the
        /// nonce inside the same session; a different session mints a new one.
        session: ?ids.Id,
    };

    fn baseState() tui.Connection.State {
        return .{ .runtime = null, .model = "", .base_url = "" };
    }

    pub fn init(
        a: std.mem.Allocator,
        io: std.Io,
        environ: ?*const std.process.Environ.Map,
        mode: ClientMode,
        launcher: []const u8,
        root: []const u8,
    ) !*Client {
        const self = try a.create(Client);
        errdefer a.destroy(self);
        const owned_root = try a.dupe(u8, root);
        errdefer a.free(owned_root);
        const owned_launcher = try a.dupe(u8, launcher);
        self.* = .{
            .a = a,
            .request_wiping = .{ .backing = a },
            .io = io,
            .uid = @intCast(std.c.getuid()),
            .environ = environ,
            .mode = mode,
            .root = owned_root,
            .launcher = owned_launcher,
        };
        self.arenas[0] = std.heap.ArenaAllocator.init(a);
        self.arenas[1] = std.heap.ArenaAllocator.init(a);
        self.rebuild();
        return self;
    }

    pub fn deinit(self: *Client) void {
        self.closeStream();
        self.closeControl();
        self.clearPending();
        if (self.conn) |*conn| conn.close();
        self.conn = null;
        self.epoch = 0;
        if (self.reg) |*reg| reg.deinit();
        self.reg = null;
        if (self.workers) |*workers| {
            workers.deinit();
            self.workers = null;
        }
        if (self.dir) |*dir| dir.deinit();
        self.dir = null;
        self.freePub();
        self.a.free(self.cache.tasks.rows);
        self.a.free(self.cache.background.preview);
        self.arenas[0].deinit();
        self.arenas[1].deinit();
        self.pending.deinit(self.a);
        for (self.input_history.items) |text| self.a.free(text);
        self.input_history.deinit(self.a);
        for (self.published.items) |entry| {
            self.a.free(entry.project);
            self.a.free(entry.endpoint);
        }
        self.published.deinit(self.a);
        self.a.free(self.root);
        self.a.free(self.launcher);
        if (self.view_project) |project| self.a.free(project);
        const a = self.a;
        a.destroy(self);
    }

    /// VTable handle for `tui.Connection.session_client`.
    pub fn vtable(self: *Client) session_client.Client {
        return .{ .context = self, .vtable = &table };
    }

    // -- transport ---------------------------------------------------------

    fn waitFor(self: *Client, timeout_ms: u32) unix.Wait {
        return .{ .io = self.io, .timeout_ms = timeout_ms, .cancel = self.wait_cancel, .progress_context = self, .progress_fn = progressWait };
    }

    fn progressWait(raw: ?*anyopaque) !void {
        const self: *Client = @ptrCast(@alignCast(raw orelse return));
        if (self.in_wait_progress) return;
        const progress = self.wait_progress_fn orelse return;
        self.in_wait_progress = true;
        defer self.in_wait_progress = false;
        try progress(self.wait_progress_context);
    }

    fn allocRequestId(self: *Client) u64 {
        self.next_req +%= 1;
        if (self.next_req == 0) self.next_req = 1;
        return self.next_req;
    }

    /// A fresh logical submission gets an unpredictable receipt nonce. The RPC
    /// envelope id stays sequential; only this dedup token is random. Kernel
    /// randomness, never wall-clock or pid, so two frontends cannot collide.
    fn allocReceiptId(self: *Client) !u64 {
        while (true) {
            var bytes: [8]u8 = undefined;
            try self.io.randomSecure(&bytes);
            const value = std.mem.readInt(u64, &bytes, .little);
            // The owner reserves 0 as "no receipt".
            if (value != 0) return value;
        }
    }

    /// Only an unconfirmed receipt from the same session with the same kind and
    /// digest may supply the nonce for an explicit retry.
    fn reusableReceipt(receipt: ?Receipt, session: ?ids.Id, kind: session_client.TaskKind, digest: *const [32]u8) ?Receipt {
        const known = receipt orelse return null;
        const bound = known.session orelse return null;
        const current = session orelse return null;
        if (known.kind != kind) return null;
        if (!std.mem.eql(u8, &known.digest, digest)) return null;
        if (!std.mem.eql(u8, &bound, &current)) return null;
        return known;
    }

    /// Build one request in `Out`'s implicit root layout: the authority opens the
    /// object and `finish()` closes it, so `beginObjectRaw` must not be used here
    /// (it would leave the builder one level deep and `finish` rejects it).
    fn request(self: *Client, op: protocol.Op) !Request {
        // Growth and finish can release old backing storage before deinit.
        const a = switch (op) {
            .login, .codex_login => self.request_wiping.allocator(),
            else => self.a,
        };
        var out = protocol.Out.init(a);
        errdefer out.deinit();
        const id = self.allocRequestId();
        try out.buf.append(a, '{');
        try out.field("v", protocol.version);
        try out.field("id", id);
        try out.field("op", @tagName(op));
        return .{ .owner = self, .out = out, .id = id, .op = op };
    }

    /// Structural envelope verdict. Kept separate from the view so a candidate
    /// connection can be validated without touching the session on screen.
    const Verdict = union(enum) { ok, rejected: anyerror };

    fn validateEnvelope(resp: *Response, expected: u64, create: bool) !Verdict {
        const version = resp.uint("v") orelse return error.ProtocolError;
        if (version != protocol.version) return error.ProtocolError;
        const id = resp.uint("id") orelse return error.ProtocolError;
        if (id != expected) return error.ProtocolError;
        const ok = switch (resp.field("ok") orelse return error.ProtocolError) {
            .bool => |flag| flag,
            else => return error.ProtocolError,
        };
        if (ok) return .ok;
        const category = resp.text("err") orelse return error.ProtocolError;
        const name = resp.text("name") orelse "";
        if (create) if (protocol.namedStartupError(category, name)) |err| return .{ .rejected = err };
        return .{ .rejected = protocol.namedControlError(category, name) orelse wireError(protocol.codeFromName(category)) };
    }

    /// Validate version/id/ok on every reply. A mismatched envelope means the
    /// byte stream is no longer trustworthy, so the view is dropped.
    fn checkEnvelope(self: *Client, resp: *Response, expected: u64) !void {
        const verdict = validateEnvelope(resp, expected, false) catch |err| {
            self.loseView();
            return err;
        };
        return switch (verdict) {
            .ok => {},
            .rejected => |cause| cause,
        };
    }

    /// Read exactly one reply. Timeouts retry within the caller's budget because
    /// `unix.Connection` keeps a partial frame; anything else loses the view.
    fn readResponse(self: *Client, expected: u64, timeout_ms: u32) !Response {
        var attempt: usize = 0;
        while (true) : (attempt += 1) {
            const conn = if (self.conn) |*value| value else return error.Unavailable;
            const frame = conn.readFrame(self.waitFor(timeout_ms)) catch |err| switch (err) {
                error.Timeout => {
                    if (attempt < 3) continue;
                    self.loseView();
                    return error.Transport;
                },
                else => {
                    self.loseView();
                    return transport(err);
                },
            };
            const payload = frame orelse {
                self.loseView();
                return error.Transport;
            };
            defer self.a.free(payload);
            var resp = parseObject(self.a, payload) catch |err| {
                self.loseView();
                return err;
            };
            errdefer resp.deinit();
            try self.checkEnvelope(&resp, expected);
            return resp;
        }
    }

    fn runtimeDirectory(self: *Client) !*unix.Directory {
        return self.openRuntimeDirectory(true);
    }

    fn openRuntimeDirectory(self: *Client, create: bool) !*unix.Directory {
        if (self.reg) |*reg| return &reg.runtime;
        if (self.dir == null) self.dir = try unix.Directory.openPrimary(self.a, self.environ, self.uid, create);
        return &self.dir.?;
    }

    fn ensureRegistry(self: *Client) !*Registry {
        if (self.reg == null) {
            const env = self.environ orelse return error.Unavailable;
            const dir = try self.runtimeDirectory();
            self.reg = try Registry.initInRuntime(self.a, self.io, env, dir.*);
            self.dir = null; // ownership moved into the registry
        }
        return &self.reg.?;
    }

    fn ensureWorkers(self: *Client) !*Workers {
        if (self.workers == null) self.workers = try Workers.init(self.a, self.io, self.environ orelse return error.Unavailable);
        return &self.workers.?;
    }

    /// Drop the view without sending anything: the worker keeps running.
    fn loseView(self: *Client) void {
        self.closeStream();
        self.clearPending();
        if (self.conn) |*conn| conn.close();
        self.conn = null;
        if (self.view_project) |project| self.a.free(project);
        self.view_project = null;
        self.epoch = 0;
        self.cursor = 0;
        self.need_history = false;
        self.cache.valid = false;
        self.pubcfg.settings_error = null;
        self.replaceBackground(.{});
        self.replaceTasks(.{});
        self.cache.suggestion = .{};
        self.suggestion_save_floor = 0;
        self.cache.metadata_refresh = .{};
        self.suggestion_stamp = 0;
        self.rebuild();
    }

    /// Control was taken over by another console: close only this view and fall
    /// back to the launcher. Owned foreground workers are untouched.
    fn revokeView(self: *Client) void {
        self.loseView();
        self.session = null;
        self.rebuild();
    }

    fn closeStream(self: *Client) void {
        self.watch_rebuild_pending = false;
        self.have_page_activity = false;
        self.stream_recovery_pending = false;
        if (self.stream) |stream| stream.deinit();
        self.stream = null;
        if (self.stream_snapshot) |bytes| self.a.free(bytes);
        self.stream_snapshot = null;
        self.resume_snapshot_pending = false;
    }

    fn closeControl(self: *Client) void {
        if (self.control) |*conn| conn.close();
        self.control = null;
        self.setup_active = false;
        const lost_settings_error = self.conn == null and self.pubcfg.settings_error != null;
        if (self.pubcfg.setup_quota != null or lost_settings_error) {
            if (lost_settings_error) self.pubcfg.settings_error = null;
            self.pubcfg.setup_quota = null;
            self.rebuild();
        }
    }

    fn setupOnly(self: *const Client) bool {
        return self.worksFromDaemon() and self.conn == null and self.session == null and self.epoch == 0;
    }

    fn clearPending(self: *Client) void {
        for (self.pending.items) |*item| item.deinit();
        self.pending.clearRetainingCapacity();
    }

    // -- published projection ---------------------------------------------

    // Local publications borrow this client-owned slice; exported/queued
    // publications always clone it. Redirect all borrows even if rebuild fails.
    fn replaceTasks(self: *Client, owned: subtask.View) void {
        const old = self.cache.tasks;
        self.cache.tasks = owned;
        self.snap.tasks = owned;
        self.state.tasks = owned;
        self.a.free(old.rows);
    }

    // A dead ordered subscription can no longer attest that a tool is still
    // running. Retain the last captions, but don't keep ticking their clocks
    // while reconnecting. Only another ordered publication restores them.
    fn forgetUnwatchedToolStarts(self: *Client) void {
        // View exposes const rows to borrowers. Nonempty cache rows belong to
        // this client (replaceTasks); exported projections own separate copies.
        const rows: []subtask.Row = @constCast(self.cache.tasks.rows);
        var changed = false;
        for (rows) |*row| if (row.tool_started_ms != null) {
            row.tool_started_ms = null;
            changed = true;
        };
        if (changed) self.publication_revision +%= 1;
    }

    fn rebuild(self: *Client) void {
        self.rebuildChecked() catch {};
    }

    // Keep the decoded snapshot (and any baseline items) until BOTH public
    // projections can be published. No new page or display ACK is needed.
    fn rebuildWatch(self: *Client) void {
        self.watch_rebuild_pending = true;
        self.rebuildChecked() catch return;
        self.watch_rebuild_pending = false;
        self.stream_publication_revision +%= 1;
    }

    fn rebuildChecked(self: *Client) !void {
        const slot = self.arena_index ^ 1;
        _ = self.arenas[slot].reset(.retain_capacity);
        const arena = self.arenas[slot].allocator();
        const snap = try self.buildSnapshot(arena);
        const state = try self.buildState(arena);
        self.snap = snap;
        self.state = state;
        self.arena_index = slot;
        self.publication_revision +%= 1;
    }

    fn bindSuggestion(self: *Client) void {
        self.suggestion_stamp = if (self.cache.suggestion.status != .idle and self.stream != null)
            self.stream.?.suggestionStamp(&self.suggestion_fence)
        else
            0;
    }

    fn publishedSuggestion(self: *const Client) suggestion.View {
        return if (self.cache.valid and (self.cache.suggestion.status == .idle or
            self.suggestion_stamp == self.suggestion_fence.load(.acquire))) self.cache.suggestion else .{};
    }

    fn currentProject(self: *const Client) []const u8 {
        return self.view_project orelse self.launcher;
    }

    fn buildSnapshot(self: *Client, arena: std.mem.Allocator) !session_client.Snapshot {
        const cache = &self.cache;
        var previews: []session_client.QueuePreview = &.{};
        if (cache.valid and cache.preview_count != 0) {
            const count = @min(@as(usize, cache.preview_count), session_client.max_previews);
            previews = try arena.alloc(session_client.QueuePreview, count);
            for (previews, 0..) |*entry, index| {
                const cached = cache.previews[index];
                entry.* = .{
                    .id = cached.id,
                    .kind = cached.kind,
                    .text = try arena.dupe(u8, cached.text[0..cached.len]),
                };
            }
        }
        var recalled: []const []const u8 = &.{};
        if (self.input_history.items.len != 0) {
            const copy = try arena.alloc([]const u8, self.input_history.items.len);
            for (self.input_history.items, 0..) |text, index| copy[index] = try arena.dupe(u8, text);
            recalled = copy;
        }
        return .{
            // Serving readiness is backend capability, not the current view: a
            // worker transport, or a launcher that can still get one. A revoked
            // foreground view starts its own worker on the next explicit
            // submit; only a daemon launcher needs a live control socket for that.
            .available = !self.initial_settings_loading and !self.stream_recovery_pending and !self.need_history and (self.conn != null or switch (self.mode) {
                .foreground => true,
                .connect => self.control != null,
            }),
            // Attachment is still only a worker connection with a control epoch.
            .attached = self.conn != null and self.epoch != 0,
            .busy = (cache.valid and cache.busy) or (self.need_history and self.snap.busy),
            .mode = if (cache.valid) cache.phase else null,
            .task_kind = if (cache.valid) cache.kind else .prompt,
            .session_id = self.session,
            .launcher_dir = try arena.dupe(u8, self.currentProject()),
            .control_epoch = self.epoch,
            .queue_revision = if (cache.valid) cache.revision else 0,
            .steering = if (cache.valid) cache.steering else 0,
            .follow_up = if (cache.valid) cache.follow_up else 0,
            .newest_id = if (cache.valid) cache.newest_id else null,
            .newest_bytes = if (cache.valid) cache.newest_bytes else 0,
            .previews = previews,
            .background = cache.background,
            .tasks = cache.tasks,
            .suggestion = self.publishedSuggestion(),
            .input_history = recalled,
        };
    }

    /// Pure projection of the cached owner reply plus public settings data. No
    /// pointer, no credential, no key and no native replay reaches the UI.
    fn buildState(self: *Client, arena: std.mem.Allocator) !tui.Connection.State {
        const cfg = &self.pubcfg;
        const cache = &self.cache;
        var state: tui.Connection.State = baseState();
        state.codex_login = cache.codex_login;
        if (cache.valid) {
            state.usage_totals = cache.usage_totals;
            state.log_error = cache.log_error;
            state.checkpoint_error = cache.checkpoint_error;
            state.title_error = cache.title_error;
            // The account can change even when the provider and alias don't.
            if (cfg.quota_binding != 0 and cache.quota.binding == cfg.quota_binding and
                cache.quota.view.provider == core_config.providers.Id.fromUrl(cfg.base_url)) state.quota = cache.quota.view;
        } else if (self.session != null) state.usage_totals.incomplete = true else if (self.setupOnly() and self.control != null and cfg.quota_binding != 0) {
            if (cfg.setup_quota) |q| if (q.provider == core_config.providers.Id.fromUrl(cfg.base_url)) {
                state.quota = q;
            };
        }
        state.background = cache.background;
        state.tasks = cache.tasks;
        state.suggestion = self.publishedSuggestion();
        state.available = cfg.available and (self.conn != null or self.control != null);
        state.busy = (cache.valid and cache.busy) or (self.need_history and self.snap.busy);
        state.control_epoch = self.epoch;
        state.initial_context = if (cache.valid) cache.context else null;
        state.model = try arena.dupe(u8, cfg.model);
        state.session_id = self.session;
        state.project_dir = try arena.dupe(u8, self.currentProject());
        if (self.conn != null and self.epoch != 0 and self.view_project != null and self.session != null)
            state.command_history = if (cfg.read_only or self.initial_settings_loading) .read_only else .writable;
        state.models = try cloneModels(arena, cfg.models);
        const providers = try arena.dupe(picker_module.Provider, cfg.providers);
        for (providers) |*provider| provider.name = try arena.dupe(u8, provider.name);
        state.model_providers = providers;
        state.model_context_official = try arena.dupe(bool, cfg.context_official);
        state.model_disabled = try arena.dupe(bool, cfg.disabled);
        state.selection_name = if (cfg.selection.len != 0) try arena.dupe(u8, cfg.selection) else null;
        state.provider = cfg.provider;
        state.configured_providers = cfg.configured;
        state.allow_custom_models = cfg.allow_custom;
        state.context_limit = cfg.context_limit;
        state.image_enabled = cfg.image_enabled;
        state.image_models = try cloneModels(arena, cfg.image_models);
        state.image_model = if (cfg.image_model) |name| try arena.dupe(u8, name) else null;
        state.suggestion_models = try cloneModels(arena, cfg.suggestion_models);
        state.suggestion_model = if (cfg.suggestion_model) |name| try arena.dupe(u8, name) else null;
        state.proxy_configured = cfg.proxy_configured;
        state.proxy_address = if (cfg.proxy_address) |address| try arena.dupe(u8, address) else null;
        state.proxy_port = cfg.proxy_port;
        // Each name is copied into the arena: the published projection must not
        // outlive the settings document it was parsed from.
        if (cfg.proxy_models.len != 0) {
            const names = try arena.alloc([]const u8, cfg.proxy_models.len);
            for (cfg.proxy_models, 0..) |name, index| names[index] = try arena.dupe(u8, name);
            state.proxy_models = names;
        }
        state.global_settings_available = !cfg.read_only;
        state.limits = cfg.limits;
        state.reasoning_effort = cfg.effort;
        state.pending_default_effort = cfg.pending_effort;
        state.settings_error = cfg.settings_error;
        state.effort_levels = cfg.effort_levels;
        state.metadata_refresh = cache.metadata_refresh;
        if (cfg.notice) |n| state.settings_notice = .{ .text = try arena.dupe(u8, n.text), .kind = n.kind, .event = n.event };
        state.base_url = try arena.dupe(u8, cfg.base_url);
        return state;
    }

    fn cloneModels(arena: std.mem.Allocator, models: []const core_config.Model) ![]core_config.Model {
        const copy = try arena.alloc(core_config.Model, models.len);
        for (models, 0..) |model, index| {
            copy[index] = model;
            copy[index].name = try arena.dupe(u8, model.name);
            copy[index].reasoning_effort = if (model.reasoning_effort) |value| try arena.dupe(u8, value) else null;
            if (copy[index].reasoning) |*reasoning| {
                inline for (.{ "off", "minimal", "low", "medium", "high", "xhigh", "max" }) |name| {
                    if (@field(reasoning.map, name)) |value| @field(reasoning.map, name) = try arena.dupe(u8, value);
                }
            }
        }
        return copy;
    }

    /// Immutable, independently owned publication. Unlike the legacy borrowed
    /// double arena, this may be transferred to another thread and freed there.
    pub const Projection = struct {
        suggestion_stamp: u64 = 0,
        configuration_revision: u64 = 0,
        task_id: ?u64 = null,
        a: std.mem.Allocator,
        arena: std.heap.ArenaAllocator,
        state: tui.Connection.State,
        snapshot: session_client.Snapshot,
        // Activity-only updates transfer a separate owned slice, without
        // growing this projection's arena on every event page.
        activity_rows: []const subtask.Row = &.{},
        activity_jobs: []const background.Job = &.{},

        pub fn deinit(self: *Projection) void {
            const a = self.a;
            a.free(self.activity_rows);
            a.free(self.activity_jobs);
            self.arena.deinit();
            a.destroy(self);
        }
    };

    pub fn exportProjection(self: *Client) !*Projection {
        const view = try self.a.create(Projection);
        errdefer self.a.destroy(view);
        view.* = .{ .suggestion_stamp = self.suggestion_stamp, .configuration_revision = self.configuration_revision, .task_id = if (self.cache.task == 0) null else self.cache.task, .a = self.a, .arena = .init(self.a), .state = undefined, .snapshot = undefined };
        errdefer view.arena.deinit();
        view.state = try self.buildState(view.arena.allocator());
        view.snapshot = try self.buildSnapshot(view.arena.allocator());
        view.state.background = try self.cache.background.clone(view.arena.allocator());
        view.snapshot.background = view.state.background;
        view.state.tasks = try self.cache.tasks.clone(view.arena.allocator());
        view.snapshot.tasks = view.state.tasks;
        return view;
    }

    /// Sole-owner asynchronous command execution. Only the communication task
    /// calls this; the UI receives a ticket first and this result later.
    pub fn perform(self: *Client, epoch: u64, action: remote_action.Action) !remote_action.Value {
        if (epoch != self.epoch) return error.StaleControl;
        switch (action) {
            .submit => |v| try submitFn(self, epoch, v.kind, v.text),
            .cancel => try cancelFn(self, epoch),
            .cancel_clear => |revision| try cancelClearFn(self, epoch, revision),
            .confirming => |active| try setConfirmingFn(self, epoch, active),
            .approve => |v| try approveFn(self, epoch, v.id, v.decision),
            .enqueue => |v| try enqueueFn(self, epoch, v.kind, v.text),
            .withdraw => |id| return .{ .withdrawn = try withdrawFn(self, self.a, epoch, id) },
            .manage => |command| return .{ .managed = try manageFn(self, self.a, command) },
            .configure => |v| if (v.provider) |provider| try configureProviderFn(self, provider, v.key) else try configureFn(self, v.key),
            .model => |name| try selectModelFn(self, name),
            .effort => |effort| try setEffortFn(self, effort),
            .cycle_effort => return .{ .effort = try cycleEffortFn(self) },
            .preference => |v| try preferenceFn(self, v.key, v.value),
            .image => |choice| try self.helperSelection(.image_model, choice),
            .suggestion_model => |choice| try self.helperSelection(.suggestion_model, choice),
            .proxy => |v| try proxyFn(self, v.model, v.enabled),
            .proxy_address => |address| try proxyAddressFn(self, address),
            .refresh_models => try refreshModelsFn(self),
            .codex_login => |v| try codexLoginFn(self, v.action, v.generation),
            .poll_metadata => |wait| return .{ .changed = pollModelsFn(self, wait) },
        }
        return .none;
    }

    /// Nonblocking UI admission of one already-displayed inclusive range
    /// (`first == 0` is the prefix `[0, last]`). No socket I/O happens on the
    /// calling thread; the receiver coalesces and writes the frame. While the
    /// subscription is missing this reports Unavailable so the caller keeps its
    /// exact proof for retry instead of pretending it was acknowledged.
    pub fn admitAckRange(self: *Client, epoch: u64, first: u64, last: u64) !void {
        if (last == 0) return;
        if (first != 0 and first > last) return error.InvalidInput;
        if (epoch == 0 or epoch != self.epoch) return error.StaleControl;
        const stream = self.stream orelse return error.Unavailable;
        try stream.acknowledgeRange(epoch, first, last);
    }

    /// Cumulative prefix admission retained for existing callers.
    pub fn admitAck(self: *Client, epoch: u64, sequence: u64) !void {
        return self.admitAckRange(epoch, 0, sequence);
    }

    /// Local pending events are transferred before any next stream frame is
    /// consumed. Display pages come only from the subscription.
    pub fn nextDisplay(self: *Client) !?session_client.Item {
        if (self.watch_rebuild_pending) {
            self.rebuildWatch();
        } else if (self.pending.items.len == 0) {
            if (self.in_wait_progress) {
                // Never issue a nested control RPC while a reply owns that socket.
                if (self.stream != null) try self.pumpStream();
            } else {
                self.poll_error = null;
                self.pump();
            }
        }
        if (self.watch_rebuild_pending) return null;
        if (self.pending.items.len != 0) return self.pending.orderedRemove(0);
        if (!self.in_wait_progress) if (self.poll_error) |err| return err;
        return null;
    }

    pub fn dropDisplayView(self: *Client) void {
        self.loseView();
    }

    // -- owner refresh -----------------------------------------------------

    fn refreshSnapshot(self: *Client) void {
        var req = self.request(.snapshot) catch return;
        defer req.deinit();
        var resp = req.exchange(quick_timeout_ms) catch |err| {
            self.poll_error = err;
            return;
        };
        defer resp.deinit();
        self.adoptSnapshot(&resp) catch |err| {
            self.poll_error = err;
        };
    }

    fn decodeTasks(resp: *const Response, object: std.json.ObjectMap) !subtask.View {
        return protocol.decodeTaskView(resp.doc.arena.allocator(), object.get("tasks") orelse return error.ProtocolError) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.ProtocolError,
        };
    }

    fn adoptRefreshOnly(self: *Client, object: std.json.ObjectMap) !void {
        const refresh = try self.mergedRefresh(object);
        if (refresh.newer(self.cache.metadata_refresh)) {
            self.cache.metadata_refresh = refresh;
            self.rebuild();
        }
    }

    fn adoptSnapshot(self: *Client, resp: *const Response) !void {
        // RPC replies can overtake display pages (also during reconnect).
        // Validate the field, but only the ordered subscription can publish it.
        return self.adoptSnapshotFields(resp, false, false);
    }

    fn adoptSnapshotMode(self: *Client, resp: *const Response, ordered: bool) !void {
        return self.adoptSnapshotFields(resp, ordered, true);
    }

    fn mergedRefresh(self: *const Client, object: std.json.ObjectMap) !refresh_event.Event {
        const incoming = try decodeRefresh(object);
        if (incoming.generation != 0) if (self.session) |id| {
            const session = object.get("session") orelse return error.ProtocolError;
            if (session != .string or !std.mem.eql(u8, session.string, &id)) return error.ProtocolError;
        };
        // Task watermarks do not order directory events. A control response and
        // a resumed watch merge by the same session-local producer clock.
        return if (incoming.newer(self.cache.metadata_refresh)) incoming else self.cache.metadata_refresh;
    }

    fn adoptSnapshotFields(self: *Client, resp: *const Response, ordered: bool, watch: bool) !void {
        const object = switch (resp.field("snapshot") orelse return error.ProtocolError) {
            .object => |value| value,
            else => return error.ProtocolError,
        };
        var cache: SnapshotCache = .{};
        cache.usage_totals = try decodeSessionTotals(object);
        cache.log_error = if (watch) try storageFailure(object.get("journal_error")) else self.cache.log_error;
        cache.checkpoint_error = if (watch) try storageFailure(object.get("checkpoint_error")) else self.cache.checkpoint_error;
        cache.title_error = if (watch) try storageFailure(object.get("title_error")) else self.cache.title_error;
        cache.quota = .{ .binding = quotaBinding(object), .view = try decodeQuota(object) };
        cache.metadata_refresh = try self.mergedRefresh(object);
        const hint = try decodeSuggestion(object);
        if (ordered) {
            if (self.session) |id| {
                const session = object.get("session") orelse return error.ProtocolError;
                if (session != .string or !std.mem.eql(u8, session.string, &id)) return error.ProtocolError;
            }
            if ((self.suggestion_save_floor == 0 or hint.generation > self.suggestion_save_floor) and self.cache.valid and hint.generation < self.cache.suggestion.generation) return error.ProtocolError;
        }
        cache.suggestion = if (ordered and (self.suggestion_save_floor == 0 or hint.generation > self.suggestion_save_floor)) hint else self.cache.suggestion;
        const get = struct {
            fn field(map: std.json.ObjectMap, name: []const u8) ?std.json.Value {
                return map.get(name);
            }
            fn text(map: std.json.ObjectMap, name: []const u8) ?[]const u8 {
                return switch (field(map, name) orelse return null) {
                    .string => |s| s,
                    else => null,
                };
            }
            fn flag(map: std.json.ObjectMap, name: []const u8) bool {
                return switch (field(map, name) orelse return false) {
                    .bool => |b| b,
                    else => false,
                };
            }
            fn uint(map: std.json.ObjectMap, name: []const u8) ?u64 {
                return valueU64(field(map, name) orelse return null);
            }
        };
        cache.valid = true;
        var decoded_jobs = try decodeBackgroundView(self.a, object.get("background") orelse return error.ProtocolError);
        defer self.a.free(decoded_jobs.preview);
        const tasks = try decodeTasks(resp, object);
        // Only ordered watch frames (including a live-owner baseline) own this
        // projection. Never merge an overtaking control snapshot's registry.
        if (object.get("codex_login")) |value| {
            const login_view = switch (value) {
                .object => |map| map,
                else => return error.ProtocolError,
            };
            cache.codex_login.generation = get.uint(login_view, "generation") orelse return error.ProtocolError;
            cache.codex_login.status = std.meta.stringToEnum(codex_login.Status, get.text(login_view, "status") orelse return error.ProtocolError) orelse return error.ProtocolError;
            if (login_view.count() != 4) return error.ProtocolError;
            const url = get.text(login_view, "url") orelse return error.ProtocolError;
            if (url.len != 0 and (cache.codex_login.status != .pending or !codex_login.validAuthorizationUrl(url))) return error.ProtocolError;
            @memcpy(cache.codex_login.url[0..url.len], url);
            cache.codex_login.url_len = @intCast(url.len);
            const failure = login_view.get("failure") orelse return error.ProtocolError;
            cache.codex_login.failure = switch (failure) {
                .null => null,
                .string => |name| std.meta.stringToEnum(codex_login.Failure, name) orelse return error.ProtocolError,
                else => return error.ProtocolError,
            };
        }
        cache.busy = get.flag(object, "busy");
        cache.phase = if (get.text(object, "phase")) |name| std.meta.stringToEnum(r.State, name) else null;
        cache.task = get.uint(object, "task") orelse 0;
        cache.kind = if (get.text(object, "task_kind")) |name| std.meta.stringToEnum(session_client.TaskKind, name) orelse .prompt else .prompt;
        if (get.field(object, "epoch")) |value| if (valueU64(value)) |epoch| {
            cache.epoch = epoch;
            cache.epoch_known = true;
        };
        cache.revision = get.uint(object, "queue_revision") orelse 0;
        cache.steering = @intCast(@min(get.uint(object, "steering") orelse 0, std.math.maxInt(u32)));
        cache.follow_up = @intCast(@min(get.uint(object, "follow_up") orelse 0, std.math.maxInt(u32)));
        cache.newest_id = get.uint(object, "newest_id");
        cache.newest_bytes = get.uint(object, "newest_bytes") orelse 0;
        if (get.field(object, "ctx")) |value| switch (value) {
            .object => |ctx| cache.context = .{
                .tokens = valueU64(ctx.get("tokens") orelse .{ .integer = 0 }) orelse 0,
                .estimated = if (ctx.get("est")) |est| valueU64(est) orelse 0 else 0,
                .limit = valueU64(ctx.get("limit") orelse .{ .integer = 0 }) orelse 0,
                .known = valueBool(ctx.get("known") orelse .{ .bool = false }) orelse false,
            },
            else => {},
        };
        var preview_count: usize = 0;
        if (get.field(object, "previews")) |value| switch (value) {
            .array => |array| for (array.items) |entry| {
                if (preview_count == session_client.max_previews) break;
                const item = switch (entry) {
                    .object => |object_value| object_value,
                    else => continue,
                };
                var preview: SnapshotCache.Preview = .{};
                preview.id = valueU64(item.get("id") orelse .{ .integer = 0 }) orelse 0;
                preview.kind = if (get.text(item, "kind")) |name| std.meta.stringToEnum(session_client.QueueKind, name) orelse .steering else .steering;
                const text_value = get.text(item, "text") orelse "";
                var n = @min(text_value.len, max_preview_bytes);
                while (n > 0 and n < text_value.len and text_value[n] & 0xc0 == 0x80) n -= 1;
                @memcpy(preview.text[0..n], text_value[0..n]);
                preview.len = @intCast(n);
                cache.previews[preview_count] = preview;
                preview_count += 1;
            },
            else => {},
        };
        cache.preview_count = @intCast(preview_count);
        for (self.input_history.items) |text| self.a.free(text);
        self.input_history.clearRetainingCapacity();
        if (object.get("input_history")) |value| switch (value) {
            .array => |array| for (array.items) |entry| {
                const text = switch (entry) {
                    .string => |text| text,
                    else => return error.ProtocolError,
                };
                if (text.len == 0 or text.len > 64 * 1024 or !std.unicode.utf8ValidateSlice(text)) continue;
                const owned = try self.a.dupe(u8, text);
                errdefer self.a.free(owned);
                try self.input_history.append(self.a, owned);
            },
            else => return error.ProtocolError,
        };
        // Control was revoked. The owner reports `epoch: 0` to a connection that
        // is no longer the controller (it never hands out another console's
        // epoch), so any epoch other than the one this view holds — including 0
        // — means this frontend lost control. Keeping such a connection would
        // make every later input fail as stale forever, so it returns to the
        // launcher. The owner and any worker this launcher owns keep running;
        // nothing is cancelled or shut down here.
        if (self.epoch != 0 and cache.epoch_known and cache.epoch != self.epoch) {
            self.revokeView();
            return;
        }
        if (cache.codex_login.status == .succeeded and
            (self.cache.codex_login.status != .succeeded or self.cache.codex_login.generation != cache.codex_login.generation)) self.dirty = true;
        cache.quota = self.mergeQuota(cache.quota);
        // Validate control snapshots, but only the ordered owner moves the
        // activity caches. The decoded jobs already own their exact-size array;
        // complete any fallible task copy before publishing either replacement.
        const job_change = watch and !decoded_jobs.eql(self.cache.background);
        if (watch and !tasks.eql(self.cache.tasks)) self.replaceTasks(try tasks.clone(self.a));
        if (job_change) {
            self.replaceBackground(decoded_jobs);
            decoded_jobs.preview = &.{};
        }
        cache.tasks = self.cache.tasks;
        cache.background = self.cache.background;
        self.cache = cache;
        if (ordered) self.bindSuggestion();
        if (resp.uint("through")) |through| self.cache_floor = @max(self.cache_floor, through);
    }

    fn replaceBackground(self: *Client, owned: background.View) void {
        const previous = self.cache.background;
        self.cache.background = owned;
        self.state.background = owned;
        self.snap.background = owned;
        self.a.free(previous.preview);
    }

    fn quotaBinding(object: std.json.ObjectMap) u64 {
        return valueU64(object.get("quota_binding") orelse return 0) orelse 0;
    }

    fn newerBinding(candidate: u64, current: u64) bool {
        return candidate != 0 and (current == 0 or @as(i64, @bitCast(candidate -% current)) > 0);
    }

    fn mergeQuota(self: *Client, incoming: BoundQuota) BoundQuota {
        const previous = self.cache.quota;
        if (incoming.binding == 0) return .{ .binding = previous.binding }; // Unbound amounts stay unknown.
        if (incoming.binding != previous.binding) {
            if (!newerBinding(incoming.binding, previous.binding)) return previous; // Older watch at the same watermark.
            if (newerBinding(incoming.binding, self.pubcfg.quota_binding)) self.dirty = true; // Refresh settings once per new binding.
        }
        return incoming;
    }

    fn refreshSettings(self: *Client) void {
        // Progress may consume the initial subscription baseline while this
        // reply is pending. Baseline availability must not advertise Ready
        // using the old/default settings. Ordinary metadata refreshes do not
        // interrupt an already initialized view.
        self.initial_settings_loading = self.need_history;
        defer self.initial_settings_loading = false;
        // A login/selection or a setup poll may be reporting a different
        // identity. A rejected or malformed reload cannot keep the old amount.
        if (self.setupOnly()) self.pubcfg.setup_quota = null;
        var req = (self.trySettingsRequest(.settings) catch |err| {
            switch (err) {
                error.Unsupported, error.ProtocolError, error.RemoteFailure => return,
                else => {
                    self.poll_error = err;
                    return;
                },
            }
        }) orelse return;
        defer req.deinit();
        var resp = req.exchange(quick_timeout_ms) catch |err| switch (err) {
            // A rejected setup read is not a lost socket/display stream. Keep
            // the launcher usable and publish only our local diagnostic text.
            error.ConfigurationUnavailable => return self.clientAdvisory(session_client.describe(error.ConfigurationUnavailable)),
            error.AuthStoreBusy => return self.clientAdvisory(session_client.describe(error.AuthStoreBusy)),
            error.ProjectNotWritable => return self.clientAdvisory(session_client.describe(error.ProjectNotWritable)),
            error.Unsupported, error.ProtocolError, error.RemoteFailure => return,
            else => {
                self.poll_error = err;
                return;
            },
        };
        defer resp.deinit();
        self.adoptSettings(resp.object, req.target) catch |err| {
            if (err == error.OutOfMemory) return self.clientAdvisory("Cannot read settings reply: out of memory");
            self.clientAdvisory("Cannot read settings reply: invalid response");
        };
    }

    fn adoptSettings(self: *Client, object: std.json.ObjectMap, target: Request.Target) !void {
        if (target == .control and !self.setupOnly()) return;
        var next: Pub = .{};
        next.doc = resp_doc: {
            // The caller's document is released after this call; keep a deep
            // clone under an owned arena without stringify/parse.
            const arena = try self.a.create(std.heap.ArenaAllocator);
            arena.* = .init(self.a);
            const value = util_json.clone(arena.allocator(), .{ .object = object }) catch |err| {
                arena.deinit();
                self.a.destroy(arena);
                return err;
            };
            break :resp_doc .{ .arena = arena, .value = value };
        };
        // A later catalog can fail after an earlier one was already assigned to
        // `next`, so the error path releases the whole partial projection
        // (arrays plus doc). `parseModels` errdefers only its own unassigned
        // temporaries, so nothing handed over here is freed twice.
        errdefer self.freePubValue(next);
        const view = switch (next.doc.?.value) {
            .object => |value| value,
            else => return error.ProtocolError,
        };
        const read = struct {
            fn field(map: std.json.ObjectMap, name: []const u8) ?std.json.Value {
                return map.get(name);
            }
            fn text(map: std.json.ObjectMap, name: []const u8) ?[]const u8 {
                return switch (field(map, name) orelse return null) {
                    .string => |s| s,
                    else => null,
                };
            }
            fn flag(map: std.json.ObjectMap, name: []const u8, default: bool) bool {
                return valueBool(field(map, name) orelse return default) orelse default;
            }
            fn uint(map: std.json.ObjectMap, name: []const u8) ?u64 {
                return valueU64(field(map, name) orelse return null);
            }
        };
        next.model = read.text(view, "model") orelse "";
        next.available = read.flag(view, "available", false);
        next.selection = read.text(view, "selection_name") orelse read.text(view, "selection") orelse next.model;
        next.base_url = read.text(view, "base_url") orelse "";
        next.quota_binding = quotaBinding(view);
        if (target == .control) next.setup_quota = try decodeQuota(view);
        if (read.text(view, "provider")) |name| next.provider = std.meta.stringToEnum(core_config.providers.Id, name);
        next.effort = shared.ReasoningEffort.fromName(read.text(view, "effort"));
        if (read.field(view, "effort_levels")) |value| next.effort_levels = parseEfforts(value);
        if (read.field(view, "configured")) |value| next.configured = parseConfigured(value);
        next.read_only = read.flag(view, "read_only", false);
        next.image_enabled = read.flag(view, "image_enabled", false);
        next.image_model = read.text(view, "image_model");
        next.suggestion_model = read.text(view, "suggestion_model");
        next.proxy_configured = read.flag(view, "proxy_configured", false);
        adoptProxyEndpoint(&next, read.field(view, "proxy_address"), read.field(view, "proxy_port"), next.proxy_configured);
        try parseProxyModels(self.a, &next, read.field(view, "proxy_models"));
        next.context_limit = @intCast(@min(read.uint(view, "context_limit") orelse 0, std.math.maxInt(u32)));
        next.allow_custom = read.flag(view, "allow_custom_models", true);
        next.pending_effort = if (read.text(view, "pending_effort")) |name| shared.ReasoningEffort.fromName(name) else null;
        next.settings_error = try storageFailure(read.field(view, "settings_error"));
        if (read.field(view, "settings_notice")) |notice| switch (notice) {
            .null => {},
            .object => |obj| {
                const kind = read.text(obj, "kind") orelse return error.ProtocolError;
                const id = read.uint(obj, "id") orelse return error.ProtocolError;
                if (id == 0) return error.ProtocolError;
                next.notice = .{
                    .kind = std.meta.stringToEnum(@import("../presentation/settings_notice.zig").Kind, kind) orelse return error.ProtocolError,
                    .text = read.text(obj, "text") orelse return error.ProtocolError,
                    .event = .{ .id = id },
                };
            },
            else => return error.ProtocolError,
        };
        if (read.field(view, "limits")) |value| next.limits = parseLimits(value, next.limits);
        try parseModels(self.a, &next, read.field(view, "models"), .models);
        try parseModels(self.a, &next, read.field(view, "image_models"), .image_models);
        try parseModels(self.a, &next, read.field(view, "suggestion_models"), .suggestion_models);
        try parseProviders(self.a, &next, read.field(view, "providers"));

        const changed = if (self.pubcfg.doc) |old_doc|
            !publicSettingsEqual(old_doc.value, next.doc.?.value, 0)
        else
            true;
        const stale = self.pubcfg;
        self.pubcfg = next;
        if (changed) self.configuration_revision +%= 1;
        self.freePubValue(stale);
    }

    fn clientAdvisory(self: *Client, comptime caption: []const u8) void {
        self.advisory_sequence += 1;
        self.pubcfg.notice = .{ .kind = .warning, .text = caption, .event = .{ .source = .client, .id = self.advisory_sequence } };
    }

    fn freePub(self: *Client) void {
        self.freePubValue(self.pubcfg);
        self.pubcfg = .{};
    }

    fn freePubValue(self: *Client, value: Pub) void {
        if (value.models.len != 0) self.a.free(value.models);
        if (value.image_models.len != 0) self.a.free(value.image_models);
        if (value.suggestion_models.len != 0) self.a.free(value.suggestion_models);
        // Only the name array is owned here; each name is a window into
        // `doc`, which is released below.
        if (value.proxy_models.len != 0) self.a.free(value.proxy_models);
        if (value.providers.len != 0) self.a.free(value.providers);
        if (value.context_official.len != 0) self.a.free(value.context_official);
        if (value.disabled.len != 0) self.a.free(value.disabled);
        if (value.doc) |doc| {
            var owned = doc;
            owned.deinit();
        }
    }

    // -- upstream stream ---------------------------------------------------

    fn pump(self: *Client) void {
        if (self.conn == null) return;
        if (self.dirty and self.stream != null) {
            self.dirty = false;
            self.refreshSettings();
            self.rebuild();
            // Settings wait progress can partially drain a display page.
            if (self.conn == null or self.pending.items.len != 0 or self.watch_rebuild_pending) return;
        }
        self.pumpStream() catch |err| {
            self.loseView();
            self.poll_error = err;
        };
    }

    /// Local queue consumption only. The receiver continues socket reads even
    /// while the TUI is drawing or waiting for a separate control RPC.
    fn pumpStream(self: *Client) !void {
        if (self.stream_recovery_pending) {
            if (self.in_wait_progress) return;
            self.stream_recovery_pending = false;
            try self.recoverStream();
            return;
        }
        const stream = self.stream orelse return error.Unavailable;
        const bytes = (stream.pop() catch |err| {
            if (err == error.OutOfMemory) return err;
            self.forgetUnwatchedToolStarts();
            if (self.in_wait_progress) {
                self.stream_recovery_pending = true;
                self.rebuild();
                return;
            }
            try self.recoverStream();
            return;
        }) orelse return;
        defer self.a.free(bytes);
        var response = try parseObject(self.a, bytes);
        defer response.deinit();
        if (try validateEnvelope(&response, 1, false) != .ok) return error.ProtocolError;
        if (response.uint("epoch") != self.epoch) return error.StaleControl;
        const kind = response.text("stream") orelse return error.ProtocolError;
        const through = response.uint("through") orelse return error.ProtocolError;
        if (std.mem.eql(u8, kind, "snapshot")) {
            self.have_page_activity = false;
            const state = switch (response.field("snapshot") orelse return error.ProtocolError) {
                .object => |value| value,
                else => return error.ProtocolError,
            };
            if (valueU64(state.get("epoch") orelse return error.ProtocolError) != self.epoch) return error.StaleControl;
            if (self.resume_snapshot_pending) {
                // A reconnect snapshot can be ahead of already-owned events;
                // never publish it before their ordered stream pages.
                _ = try decodeSuggestion(state);
                _ = try decodeTasks(&response, state);
                // Account and directory changes are independent of the task baseline.
                const refresh = try self.mergedRefresh(state);
                self.cache.quota = self.mergeQuota(.{ .binding = quotaBinding(state), .view = try decodeQuota(state) });
                self.cache.metadata_refresh = refresh;
                self.rebuild();
                self.terminal_replay_through = through;
                self.resume_snapshot_pending = false;
                return;
            }
            if (self.need_history) {
                if (self.stream_snapshot != null) return error.ProtocolError;
                self.stream_snapshot = try self.a.dupe(u8, bytes);
                return;
            }
            if (through != self.cursor) return error.ProtocolError;
            if (through < self.cache_floor) {
                _ = try decodeSuggestion(state);
                _ = try decodeTasks(&response, state);
                try self.adoptRefreshOnly(state);
                return;
            }
            try self.adoptSnapshotMode(&response, true);
            self.rebuildWatch();
            return;
        }
        if (std.mem.eql(u8, kind, "baseline")) {
            if (!self.need_history) return error.ProtocolError;
            const snapshot_bytes = self.stream_snapshot orelse return error.ProtocolError;
            var snapshot = try parseObject(self.a, snapshot_bytes);
            defer snapshot.deinit();
            const snapshot_through = snapshot.uint("through") orelse return error.ProtocolError;
            if (snapshot_through < through or response.uint("base") != through) return error.ProtocolError;
            try self.adoptHistory(&response);
            // The snapshot is the CURRENT state projection, not ordered content:
            // it may be ahead of the baseline cutoff while retained live deltas
            // follow through the ordered event pages. It must never move the
            // cursor, so adopting it here cannot skip a retained entry.
            if (snapshot_through >= self.cache_floor) {
                try self.adoptSnapshotMode(&snapshot, snapshot_through == through);
            } else {
                const state = snapshot.field("snapshot") orelse return error.ProtocolError;
                if (state != .object) return error.ProtocolError;
                self.cache.metadata_refresh = try self.mergedRefresh(state.object);
            }
            self.terminal_replay_through = snapshot_through;
            self.a.free(snapshot_bytes);
            self.stream_snapshot = null;
            self.need_history = false;
            self.rebuildWatch();
            return;
        }
        if (!std.mem.eql(u8, kind, "events") or self.need_history or response.uint("from") != self.cursor or through <= self.cursor) return error.ProtocolError;
        const field = response.field("background") orelse return error.ProtocolError;
        if (field == .null and !self.have_page_activity) return error.ProtocolError;
        var jobs = if (field == .null) null else try decodeBackgroundView(self.a, field);
        defer if (jobs) |owned| self.a.free(owned.preview);
        const tasks = try decodeTasks(&response, response.object);
        const entries = switch (response.field("events") orelse return error.ProtocolError) {
            .array => |array| array,
            else => return error.ProtocolError,
        };
        if (entries.items.len > protocol.max_events or self.pending.items.len != 0) return error.ProtocolError;
        errdefer self.clearPending();
        var previous = self.cursor;
        for (entries.items) |entry| {
            const object = switch (entry) {
                .object => |value| value,
                else => return error.ProtocolError,
            };
            const sequence = valueU64(object.get("seq") orelse return error.ProtocolError) orelse return error.ProtocolError;
            if (sequence <= previous or sequence > through) return error.ProtocolError;
            try self.pushEvent(entry);
            const item = &self.pending.items[self.pending.items.len - 1];
            item.terminal_predates_watch = item.event == .finished and sequence <= self.terminal_replay_through;
            item.delivery_epoch = self.epoch;
            item.delivery_sequence = sequence;
            // One raw wire event is exactly one position; coalescing later
            // widens this span instead of forgetting the older position.
            item.delivery_first_sequence = sequence;
            previous = sequence;
        }
        if (response.flag("incomplete", false)) self.clientAdvisory("Some earlier live events are unavailable; display continues.");
        // Commit with the validated page, before handing out its first event.
        // Stage fallible allocation before advancing the stream cursor.
        const task_change = !tasks.eql(self.cache.tasks);
        const job_change = if (jobs) |next| !next.eql(self.cache.background) else false;
        if (task_change) self.replaceTasks(try tasks.clone(self.a));
        if (job_change) {
            self.replaceBackground(jobs.?);
            jobs = null; // transferred into cache
        }
        self.cursor = through;
        self.have_page_activity = true;
        if (task_change or job_change) {
            self.activity_jobs_changed = job_change;
            self.publication_revision +%= 1;
            self.activity_publication_revision = self.publication_revision;
            self.activity_tasks_changed = task_change;
        }
    }

    /// A drained dead stream can rebuild its display baseline, never resubmit
    /// inference. Persistent failure is paced; a saturated queue is drained
    /// first, so it cannot trigger an eager reconnect loop.
    fn recoverStream(self: *Client) !void {
        const now = Io.Clock.awake.now(self.io).toMilliseconds();
        if (now < self.stream_retry_after) return;
        self.stream_retry_after = @intCast(@min(now + 1000, std.math.maxInt(i64)));
        const old = self.stream orelse return;
        self.stream = null;
        const need_baseline = self.need_history;
        self.rebuild();
        var keep_old = false;
        defer if (!keep_old) old.deinit();
        if (self.stream_snapshot) |bytes| self.a.free(bytes);
        self.stream_snapshot = null;
        // Revocation is read from the real control socket, not guessed from an
        // event EOF. This never changes task ownership or sends submit again.
        self.refreshSnapshot();
        if (self.conn == null or self.epoch == 0) return;
        // Unconfirmed ranges belong to the SAME viewer and epoch: carry them to
        // the replacement connection instead of losing already-shown positions.
        self.stream = StreamReceiver.startBound(self.a, self.io, old.endpoint, self.uid, self.epoch, if (need_baseline) null else self.cursor, old.expected_pid) catch |err| {
            self.stream = old;
            keep_old = true;
            return err;
        };
        var carried = old.takeRanges();
        defer carried.deinit(self.a);
        self.stream.?.adoptRanges(&carried);
        self.have_page_activity = false;
        self.resume_snapshot_pending = !need_baseline;
    }

    /// Both callers have validated the watch envelope and controller epoch.
    fn adoptHistory(self: *Client, resp: *const Response) !void {
        const base = resp.uint("base") orelse return error.ProtocolError;
        const entries = switch (resp.field("entries") orelse return error.ProtocolError) {
            .array => |array| array,
            else => return error.ProtocolError,
        };
        self.clearPending();
        errdefer self.clearPending();
        for (entries.items) |entry| try self.pushEvent(entry);
        // Commit only a whole page. Empty baselines advance the cursor without
        // fabricating a display item to carry a reset.
        self.cursor = base;
        if (resp.flag("truncated", false)) self.clientAdvisory("History is incomplete; retained live events follow.");
        for (self.pending.items, 0..) |*item, index| {
            item.history_replay = true;
            item.history_reset = index == 0;
            item.history_display_reset = index == 0 and base >= self.cache_floor;
        }
    }

    /// Decode one encoded display event into an independent owned item.
    fn pushEvent(self: *Client, entry: std.json.Value) !void {
        var decoded = switch (entry) {
            .string => |text| blk: {
                if (text.len == 0 or text.len > protocol.max_response) return error.ProtocolError;
                break :blk try protocol.decodeEvent(self.a, text);
            },
            .object => try protocol.decodeEventValue(self.a, entry),
            else => return error.ProtocolError,
        };
        defer decoded.deinit();
        // A wire epoch is authority-bearing: it must match the controller epoch
        // this view holds, otherwise the event belongs to a replaced console.
        const epoch = itemEpoch(self.epoch, &decoded) orelse return error.StaleControl;
        var item = try session_client.ownEvent(self.a, epoch, decoded.event);
        errdefer item.deinit();
        mergeFlags(&item, &decoded);
        try self.pending.append(self.a, item);
    }

    // -- VTable ------------------------------------------------------------

    fn fromContext(context: *anyopaque) *Client {
        return @ptrCast(@alignCast(context));
    }

    fn snapshotFn(context: *anyopaque) *const session_client.Snapshot {
        const self = fromContext(context);
        self.snap.suggestion = self.publishedSuggestion();
        return &self.snap;
    }

    fn bufferedFn(context: *anyopaque) bool {
        const self = fromContext(context);
        return self.pending.items.len != 0 or if (self.stream) |stream| stream.buffered() else false;
    }

    /// Direct (non-Communication) adapter admission: the same coalesced
    /// watermark path, never a synchronous control RPC.
    fn acknowledgeFn(context: *anyopaque, epoch: u64, sequence: u64) anyerror!void {
        return fromContext(context).admitAck(epoch, sequence);
    }

    fn acknowledgeRangeFn(context: *anyopaque, epoch: u64, first: u64, last: u64) anyerror!void {
        return fromContext(context).admitAckRange(epoch, first, last);
    }

    fn pollFn(context: *anyopaque, a: std.mem.Allocator) anyerror!?session_client.Item {
        _ = a;
        return fromContext(context).nextDisplay();
    }

    fn submitFn(context: *anyopaque, epoch: u64, kind: session_client.TaskKind, text: []const u8) anyerror!void {
        const self = fromContext(context);
        if (kind.takesInput() and text.len == 0) return error.InputTooLarge;
        if (!kind.takesInput() and text.len != 0) return error.InvalidInput;
        // Epoch 0 is the launcher before any session exists; the owner grants the
        // epoch together with the created session (checked below). Epoch 0 on a
        // live connection means this view lost control, so nothing is submitted.
        if (epoch == 0 and self.conn != null) return error.StaleControl;

        const digest = submissionDigest(kind, text);
        // A pending receipt is only retried through an owner query, never by a
        // blind resend. Reuse stays bound to the session identity.
        const pending = reusableReceipt(self.receipt, self.session, kind, &digest);
        // A lost view must not silently create a replacement session and resend
        // an unconfirmed task: only the original session id may answer.
        if (pending != null and self.conn == null) {
            self.uncertainReceipt();
            return error.Unavailable;
        }
        // A retry belongs to a live owner; never bootstrap an empty session for it.
        if (kind == .retry and self.conn == null) return error.NoRetryAvailable;
        if (self.conn == null) try self.ensureSession();
        if (epoch != 0 and epoch != self.epoch) return error.StaleControl;

        if (pending) |known| {
            switch (self.queryReceipt(known.req) catch {
                self.uncertainReceipt();
                return error.Unavailable;
            }) {
                // The owner accepted the original submission: it is confirmed and
                // must not be submitted (or charged) a second time.
                .accepted => |task| {
                    self.confirmReceipt(kind, &digest, task);
                    return;
                },
                // The owner rejected it earlier, so this explicit action may mint
                // a fresh nonce and proceed as a new logical submission.
                .rejected => {
                    const nonce = try self.allocReceiptId();
                    self.receipt = .{ .req = nonce, .kind = kind, .digest = digest, .session = self.session };
                },
                // Unknown or evicted: refuse to guess and keep the pending state.
                .unknown => {
                    self.uncertainReceipt();
                    return error.Unavailable;
                },
            }
        } else if (self.receipt != null) {
            // A different logical submission, or an explicit session switch,
            // abandons the old pending receipt without replaying it.
            self.receipt = null;
        }

        const req_id = if (self.receipt) |receipt| receipt.req else fresh: {
            const nonce = try self.allocReceiptId();
            self.receipt = .{ .req = nonce, .kind = kind, .digest = digest, .session = self.session };
            break :fresh nonce;
        };

        var req = try self.request(.submit);
        defer req.deinit();
        try req.put("epoch", self.epoch);
        try req.put("req", req_id);
        try req.put("kind", kindName(kind));
        try req.put("text", text);
        var resp = req.exchange(finish_timeout_ms) catch |err| {
            // Never auto-resubmit a billable task; keep the receipt for an
            // explicit retry and let the draft stay with the caller.
            return err;
        };
        defer resp.deinit();
        const accepted = resp.flag("accepted", false);
        if (!accepted) return error.Rejected;
        self.receipt = null;
        const duplicate = resp.flag("duplicate", false);
        _ = duplicate;
        // The TUI already rendered this prompt once; suppress the owner echo.
        self.suppress = .{ .digest = digest, .armed = true };
        self.cache.busy = true;
        self.cache.task = resp.uint("task") orelse self.cache.task;
        self.cache_floor = @max(self.cache_floor, resp.uint("through") orelse 0);
        self.cache.kind = kind;
        self.dirty = true;
        self.rebuild();
    }

    /// Ask the live owner about one unconfirmed receipt before an explicit
    /// retry. The snapshot request is side-effect free.
    fn queryReceipt(self: *Client, nonce: u64) !ReceiptQuery {
        var req = try self.request(.snapshot);
        defer req.deinit();
        try req.put("receipt", nonce);
        var resp = req.exchange(quick_timeout_ms) catch return error.Unavailable;
        defer resp.deinit();
        // Keep the public projection fresh, but receipt state is authoritative
        // only from the explicit fields below.
        self.adoptSnapshot(&resp) catch |err| {
            self.poll_error = err;
        };
        if (!resp.flag("receipt_known", false)) return .unknown;
        if (resp.flag("receipt_accepted", false)) return .{ .accepted = resp.uint("receipt_task") orelse 0 };
        return .rejected;
    }

    /// The original submission is confirmed by the owner; never resubmit it.
    fn confirmReceipt(self: *Client, kind: session_client.TaskKind, digest: *const [32]u8, task: u64) void {
        self.receipt = null;
        if (task != 0) self.cache.task = task;
        self.cache.kind = kind;
        self.cache.busy = true;
        self.suppress = .{ .digest = digest.*, .armed = true };
        self.dirty = true;
        self.rebuild();
    }

    /// A pending receipt cannot be proven; surface that instead of guessing.
    fn uncertainReceipt(self: *Client) void {
        self.clientAdvisory(receipt_unknown_notice);
        self.rebuild();
    }

    fn cancelFn(context: *anyopaque, epoch: u64) anyerror!void {
        const self = fromContext(context);
        var req = try self.request(.cancel);
        defer req.deinit();
        try req.put("epoch", epoch);
        var resp = try req.exchange(quick_timeout_ms);
        defer resp.deinit();
        self.dirty = true;
        self.rebuild();
    }

    fn cancelClearFn(context: *anyopaque, epoch: u64, revision: u64) anyerror!void {
        const self = fromContext(context);
        var req = try self.request(.cancel_clear);
        defer req.deinit();
        try req.put("epoch", epoch);
        try req.put("revision", revision);
        var resp = req.exchange(quick_timeout_ms) catch |err| {
            // The owner barrier must not outlive a dead view: releasing it here
            // (and on the host's EOF path) is the only way back to a live queue.
            self.revokeView();
            return err;
        };
        defer resp.deinit();
        const canceled = resp.flag("canceled", false);
        // A refused clear still proves the owner queue moved (revision bump or
        // a released barrier), so publish the real snapshot instead of the
        // stale revision this call was built from.
        self.refreshSnapshot();
        self.dirty = true;
        self.rebuild();
        if (!canceled) return error.QueueChanged;
    }

    /// Owner barrier for a local stop/approval modal. The host replies with the
    /// complete post-change snapshot, so the revision after `pauseClaims` is
    /// adopted immediately; the UI never keeps a pre-barrier revision.
    fn setConfirmingFn(context: *anyopaque, epoch: u64, active: bool) anyerror!void {
        const self = fromContext(context);
        var req = try self.request(.confirming);
        defer req.deinit();
        try req.put("epoch", epoch);
        try req.put("active", active);
        var resp = req.exchange(quick_timeout_ms) catch |err| {
            self.revokeView();
            return err;
        };
        defer resp.deinit();
        self.adoptSnapshot(&resp) catch |err| {
            self.revokeView();
            return err;
        };
        self.dirty = true;
        self.rebuild();
    }

    fn approveFn(context: *anyopaque, epoch: u64, permission_id: u64, decision: r.Decision) anyerror!void {
        const self = fromContext(context);
        var req = try self.request(.approve);
        defer req.deinit();
        try req.put("epoch", epoch);
        // The envelope `id` is the request id; the permission travels as its
        // own field so the two can never be confused.
        try req.put("permission_id", permission_id);
        try req.put("allow", decision == .allow_once);
        var resp = try req.exchange(quick_timeout_ms);
        defer resp.deinit();
        self.dirty = true;
        self.rebuild();
    }

    fn enqueueFn(context: *anyopaque, epoch: u64, kind: session_client.QueueKind, text: []const u8) anyerror!void {
        const self = fromContext(context);
        if (text.len == 0) return error.InputTooLarge;
        var req = try self.request(.enqueue);
        defer req.deinit();
        try req.put("epoch", epoch);
        try req.put("kind", @tagName(kind));
        try req.put("text", text);
        var resp = try req.exchange(quick_timeout_ms);
        defer resp.deinit();
        self.dirty = true;
        self.rebuild();
    }

    fn withdrawFn(context: *anyopaque, a: std.mem.Allocator, epoch: u64, id: u64) anyerror!?[]u8 {
        const self = fromContext(context);
        var req = try self.request(.withdraw);
        defer req.deinit();
        try req.put("epoch", epoch);
        try req.put("queue_id", id);
        var resp = req.exchange(quick_timeout_ms) catch |err| switch (err) {
            error.QueueEmpty => {
                self.dirty = true;
                return null;
            },
            else => return err,
        };
        defer resp.deinit();
        self.dirty = true;
        self.rebuild();
        const text = resp.text("text") orelse return null;
        if (text.len == 0) return null;
        return try a.dupe(u8, text);
    }

    fn detachFn(context: *anyopaque) void {
        const self = fromContext(context);
        if (self.conn != null and self.epoch != 0) {
            // Release control without touching the task; bounded, best effort.
            if (self.request(.detach)) |*req| {
                var owned = req.*;
                defer owned.deinit();
                owned.put("epoch", self.epoch) catch {};
                if (owned.exchange(quick_timeout_ms)) |*resp| {
                    var released = resp.*;
                    released.deinit();
                } else |_| {}
            } else |_| {}
        }
        self.loseView();
    }

    // -- session lifecycle (launcher) --------------------------------------

    /// One candidate worker view, opened but not yet shown. Nothing in the live
    /// projection changes until `adoptView`, so a refused/unknown attach keeps
    /// the session already on screen.
    const Candidate = struct {
        conn: unix.Connection,
        session: ids.Id,
        owner: cli.WorkerOwner,
        epoch: u64,
        stream: ?*StreamReceiver = null,
        project: ?[]u8 = null,
        /// Validated snapshot/history view. Its owned cache, input history and
        /// baseline items are transferred to the committed view on adopt.
        prepared: ?*Client = null,
        history_base: u64 = 0,

        fn deinit(self: *Candidate, a: std.mem.Allocator) void {
            if (self.prepared) |prepared| prepared.deinit();
            if (self.stream) |stream| stream.deinit();
            if (self.project) |project| a.free(project);
            self.conn.close();
        }
    };

    /// Send one request over an explicitly supplied connection. A failure drops
    /// only that candidate; unlike the live path it never calls `loseView`.
    fn exchangeOn(self: *Client, conn: *unix.Connection, req: *Request, timeout_ms: u32) !Response {
        const bytes = try req.out.finish();
        defer self.a.free(bytes);
        conn.writeFrame(bytes, self.waitFor(timeout_ms)) catch |err| return switch (err) {
            error.Canceled, error.OutOfMemory => err,
            else => transport(err),
        };
        var attempt: usize = 0;
        while (true) : (attempt += 1) {
            const frame = conn.readFrame(self.waitFor(timeout_ms)) catch |err| switch (err) {
                error.Timeout => {
                    if (attempt < 3) continue;
                    return error.Transport;
                },
                error.Canceled, error.OutOfMemory => return err,
                else => return transport(err),
            };
            const payload = frame orelse return error.Transport;
            defer self.a.free(payload);
            var resp = parseObject(self.a, payload) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.ProtocolError,
            };
            errdefer resp.deinit();
            const verdict = try validateEnvelope(&resp, req.id, false);
            return switch (verdict) {
                .ok => resp,
                // Only the authenticated candidate's write-attach refusal can
                // identify another controller. Older/bare busy replies cannot.
                .rejected => |cause| return if (req.op == .attach and cause == error.Busy and
                    std.mem.eql(u8, resp.text("name") orelse "", @errorName(error.ControllerAttached))) error.ControllerAttached else cause,
            };
        }
    }

    /// Authenticate the worker before deciding whether to claim a controller.
    fn greetWorker(self: *Client, conn: *unix.Connection, id: ids.Id, expected: ?*const registry.Record) !cli.WorkerOwner {
        var req = try self.request(.hello);
        defer req.deinit();
        try req.put("view", "controller");
        var resp = self.exchangeOn(conn, &req, join_timeout_ms) catch |err| return switch (err) {
            // The dial succeeded but the peer did not complete this exact
            // IPC greeting. A mismatched envelope or a peer closing on
            // our greeting is fail-closed: no attach, no
            // session adoption, no cursor and no display claim. Nothing is
            // restarted, migrated or killed to make it compatible.
            error.ProtocolError, error.Transport => error.ProtocolMismatch,
            else => err,
        };
        defer resp.deinit();
        // A compatible worker must announce this exact IPC version and the
        // watch capability the lossless selective-ACK protocol depends on.
        // This is checked BEFORE any controller claim or display adoption.
        if (resp.uint("protocol") != protocol.version) return error.ProtocolMismatch;
        if (!resp.flag("watch", false)) return error.ProtocolMismatch;
        const pid = resp.uint("pid") orelse return error.ProtocolError;
        const owner = std.meta.stringToEnum(cli.WorkerOwner, resp.text("owner") orelse return error.ProtocolError) orelse return error.ProtocolError;
        if (pid != conn.peer.pid) return error.PeerPidMismatch;
        if (expected) |record| {
            if (pid != record.pid or owner != record.owner) return error.OwnerMismatch;
        } else if (owner != (if (self.worksFromDaemon()) cli.WorkerOwner.daemon else cli.WorkerOwner.foreground)) return error.OwnerMismatch;
        // The greeting carries the authoritative session identity for this
        // view, even when the caller already knows the endpoint.
        const raw = resp.text("session") orelse return error.ProtocolError;
        if (raw.len != 32) return error.ProtocolError;
        const greeted: ids.Id = raw[0..32].*;
        if (!ids.valid(greeted)) return error.ProtocolError;
        if (!std.mem.eql(u8, &greeted, &id)) return error.SessionNotFound;
        return owner;
    }

    fn openController(self: *Client, conn: unix.Connection, id: ids.Id, expected: ?*const registry.Record) !Candidate {
        var owned = conn;
        errdefer owned.close();
        const owner = try self.greetWorker(&owned, id, expected);
        var epoch: u64 = 0;
        {
            var req = try self.request(.attach);
            defer req.deinit();
            try req.put("write", true);
            try req.put("takeover", false);
            var resp = try self.exchangeOn(&owned, &req, join_timeout_ms);
            defer resp.deinit();
            epoch = resp.uint("epoch") orelse return error.ProtocolError;
            if (epoch == 0) return error.ProtocolError;
        }
        return .{ .conn = owned, .session = id, .owner = owner, .epoch = epoch };
    }

    /// Validate both initial pages using the same snapshot/history decoders as
    /// the normal consumer, but against an isolated scratch view. The original
    /// pages stay queued in the receiver, so history, deltas and ACK ordering
    /// are unchanged when the candidate is committed.
    fn completeCandidate(self: *Client, view: *Candidate, endpoint: []const u8, expected_project: []const u8) !void {
        view.stream = try StreamReceiver.startBound(self.a, self.io, endpoint, self.uid, view.epoch, null, view.conn.peer.pid);
        const frames = try view.stream.?.copyInitial(self.waitFor(self.candidate_timeout_ms));
        defer for (frames) |bytes| self.a.free(bytes);
        var snapshot = try parseObject(self.a, frames[0]);
        defer snapshot.deinit();
        var baseline = try parseObject(self.a, frames[1]);
        defer baseline.deinit();
        if (try validateEnvelope(&snapshot, 1, false) != .ok or try validateEnvelope(&baseline, 1, false) != .ok) return error.ProtocolError;
        if (!std.mem.eql(u8, snapshot.text("stream") orelse return error.ProtocolError, "snapshot") or
            !std.mem.eql(u8, baseline.text("stream") orelse return error.ProtocolError, "baseline")) return error.ProtocolError;
        if (snapshot.uint("epoch") != view.epoch or baseline.uint("epoch") != view.epoch) return error.StaleControl;
        const through = snapshot.uint("through") orelse return error.ProtocolError;
        const base = baseline.uint("through") orelse return error.ProtocolError;
        if (baseline.uint("base") != base or through < base) return error.ProtocolError;
        _ = valueBool(baseline.field("truncated") orelse return error.ProtocolError) orelse return error.ProtocolError;
        const state = switch (snapshot.field("snapshot") orelse return error.ProtocolError) {
            .object => |value| value,
            else => return error.ProtocolError,
        };
        const session = switch (state.get("session") orelse return error.ProtocolError) {
            .string => |value| value,
            else => return error.ProtocolError,
        };
        const project = switch (state.get("project") orelse return error.ProtocolError) {
            .string => |value| value,
            else => return error.ProtocolError,
        };
        const owner = switch (state.get("owner") orelse return error.ProtocolError) {
            .string => |value| value,
            else => return error.ProtocolError,
        };
        if (!std.mem.eql(u8, session, &view.session) or !std.mem.eql(u8, project, expected_project) or
            !std.mem.eql(u8, owner, @tagName(view.owner))) return error.OwnerMismatch;
        if (valueU64(state.get("epoch") orelse return error.ProtocolError) != view.epoch) return error.StaleControl;
        _ = valueBool(state.get("busy") orelse return error.ProtocolError) orelse return error.ProtocolError;
        if (!(valueBool(state.get("attached") orelse return error.ProtocolError) orelse return error.ProtocolError)) return error.StaleControl;
        for ([_][]const u8{ "task", "queue_revision", "steering", "follow_up" }) |name| {
            _ = valueU64(state.get(name) orelse return error.ProtocolError) orelse return error.ProtocolError;
        }
        const kind = switch (state.get("task_kind") orelse return error.ProtocolError) {
            .string => |value| value,
            else => return error.ProtocolError,
        };
        _ = std.meta.stringToEnum(session_client.TaskKind, kind) orelse return error.ProtocolError;
        switch (state.get("previews") orelse return error.ProtocolError) {
            .array => {},
            else => return error.ProtocolError,
        }
        var scratch: ?*Client = try Client.init(self.a, self.io, null, self.mode, self.launcher, self.root);
        defer if (scratch) |prepared| prepared.deinit();
        scratch.?.epoch = view.epoch;
        scratch.?.session = view.session;
        try scratch.?.adoptSnapshotMode(&snapshot, through == base);
        try scratch.?.adoptHistory(&baseline);
        scratch.?.terminal_replay_through = through;
        try progressWait(@ptrCast(self));
        if (self.wait_cancel) |cancel| if (cancel.isRequested()) return error.Canceled;
        try view.stream.?.checkRunning();
        // The same ordered frames were validated above. Consume them from the
        // stream now; the committed view will use the transferred decoded
        // snapshot/history instead of re-reading or re-parsing the wire.
        try view.stream.?.discardInitial();
        view.project = try self.a.dupe(u8, project);
        view.history_base = base;
        view.prepared = scratch;
        scratch = null;
    }

    /// Commit one candidate: only now is the previous view released. Its socket
    /// EOF is what revokes the old controller epoch on the owner side.
    fn adoptView(self: *Client, view: *Candidate) void {
        const prepared = view.prepared orelse {
            // All product attach paths validate a candidate before adopting it.
            std.debug.assert(false);
            return;
        };
        self.closeStream();
        self.stream = view.stream.?;
        view.stream = null;
        self.clearPending();
        self.pending.deinit(self.a);
        self.pending = prepared.pending;
        prepared.pending = .empty;
        for (self.input_history.items) |text| self.a.free(text);
        self.input_history.deinit(self.a);
        self.input_history = prepared.input_history;
        prepared.input_history = .empty;
        // Bindings are worker-local. Even an equal number from a replacement
        // must wait for that worker's own settings reply (dirty below).
        self.pubcfg.quota_binding = 0;
        self.pubcfg.setup_quota = null;
        self.pubcfg.settings_error = null; // The previous owner's save failure does not follow the view.
        self.replaceTasks(prepared.cache.tasks);
        self.replaceBackground(prepared.cache.background);
        self.cache = prepared.cache;
        prepared.cache.background = .{};
        self.suggestion_save_floor = 0; // New baseline, worker-local generations.
        prepared.cache.tasks = .{};
        // A scratch candidate has no live watch of its own. Only a caught-up
        // initial snapshot could have populated its suggestion.
        self.bindSuggestion();
        self.terminal_replay_through = prepared.terminal_replay_through;
        self.cache_floor = prepared.cache_floor;
        self.pubcfg.notice = prepared.pubcfg.notice;
        self.advisory_sequence = prepared.advisory_sequence;
        if (self.conn) |*previous| previous.close();
        self.conn = view.conn;
        self.session = view.session;
        self.receipt = null;
        self.suppress = null;
        if (self.view_project) |project| self.a.free(project);
        self.view_project = view.project;
        self.view_serial +%= 1;
        view.project = null;
        self.epoch = view.epoch;
        self.cursor = view.history_base;
        self.need_history = false;
        self.initial_settings_loading = false;
        self.dirty = true;
        prepared.deinit();
        view.prepared = null;
        self.rebuild();
        // Only after candidate commit: a failed attach leaves setup usable.
        if (self.setup_active) self.releaseSetup() catch self.closeControl();
    }

    fn releaseSetup(self: *Client) !void {
        var req = try self.controlRequest(.detach);
        defer req.deinit();
        var resp = try req.exchange(quick_timeout_ms);
        defer resp.deinit();
        self.setup_active = false;
    }

    /// Attach the endpoint of one worker and take write control. Typed control
    /// outcomes survive; any dial/protocol failure of the new view is a
    /// transport failure (the old view was already untouched).
    fn joinWorker(self: *Client, endpoint: []const u8, id: ids.Id, project: []const u8) !void {
        return self.joinProject(endpoint, id, project, .{});
    }

    fn joinProject(self: *Client, endpoint: []const u8, id: ids.Id, project: []const u8, options: struct { fresh: bool = false, continuing: bool = false, picker: bool = false, created_pid: ?u32 = null, directory_epoch: ?u64 = null, resume_epoch: ?u64 = null }) !void {
        var conn = unix.connect(self.a, endpoint, self.uid, self.waitFor(join_timeout_ms)) catch |err| return if (options.continuing) err else switch (err) {
            error.Canceled, error.OutOfMemory => err,
            else => transport(err),
        };
        if (options.created_pid) |pid| if (conn.peer.pid != pid) {
            conn.close();
            return error.PeerPidMismatch;
        };
        var view = self.openController(conn, id, null) catch |err| return if (err == error.ControllerAttached and !options.picker) error.Busy else if (options.continuing) err else switch (err) {
            error.ControllerAttached => err,
            error.Busy, error.StaleControl, error.SessionNotFound, error.ProtocolMismatch, error.Canceled, error.OutOfMemory => err,
            else => transport(err),
        };
        errdefer view.deinit(self.a);
        // A published daemon worker is shared. We may discard only a fresh
        // create whose FIRST controller was us (SessionHost grants epoch 1).
        // Worker-side close rechecks connection, epoch and idle atomically:
        // a takeover wins. A cold --continue additionally bound the kernel PID
        // to this exact create reply. Never force-close by historical ID.
        errdefer if ((options.fresh or options.created_pid != null) and self.worksFromDaemon() and view.epoch == 1) self.closeUnadopted(&view);
        self.completeCandidate(&view, endpoint, project) catch |err| return if (options.continuing) err else switch (err) {
            error.Canceled, error.OutOfMemory => err,
            else => transport(err),
        };
        if (options.resume_epoch) |epoch| try self.checkResumeCommit(&view, epoch);
        try self.commitProject(&view, options.directory_epoch);
    }

    fn commitProject(self: *Client, view: *Candidate, directory_epoch: ?u64) !void {
        if (directory_epoch) |epoch| {
            try self.requireDirectoryControl(epoch);
            // The candidate watch may have ended while the old owner replied.
            try view.stream.?.checkRunning();
        }
        self.adoptView(view);
    }

    fn closeUnadopted(self: *Client, view: *Candidate) void {
        var req = self.request(.close) catch return;
        defer req.deinit();
        req.put("epoch", view.epoch) catch return;
        const bytes = req.out.finish() catch return;
        defer req.out.a.free(bytes);
        // Cleanup of this private candidate must outlive cancellation of its
        // parent action. One write, at most one reply, one short total budget;
        // no progress callback, reconnect, force or retry on any outcome.
        const budget_ms: u32 = 250;
        const started = Io.Clock.awake.now(self.io);
        view.conn.writeFrame(bytes, .{ .io = self.io, .timeout_ms = budget_ms }) catch return;
        const spent = started.untilNow(self.io, .awake).toMilliseconds();
        if (spent >= budget_ms) return;
        const reply = (view.conn.readFrame(.{ .io = self.io, .timeout_ms = budget_ms - @as(u32, @intCast(spent)) }) catch return) orelse return;
        self.a.free(reply);
    }

    /// Only failure of the initial controller dial can prove an endpoint gone.
    /// Once connected, no greeting, attach, watch or baseline failure can
    /// authorize creation of a second owner.
    const RecordedPolicy = union(enum) { picker: ?u64, unclaimed_only, daemon_continue };

    fn prepareRecorded(self: *Client, record: *const registry.Record, id: ids.Id, policy: RecordedPolicy) !?Candidate {
        const conn = unix.connect(self.a, record.endpoint, self.uid, self.waitFor(join_timeout_ms)) catch |err| switch (err) {
            error.FileNotFound, error.ConnectionRefused => {
                if (self.reg) |*reg| try reg.runtime.verify();
                return null;
            },
            else => return err,
        };
        if (policy == .unclaimed_only) {
            // A foreground worker belongs to its launching process, even in
            // the interval when it has no attached controller. Do not attach.
            var peer = conn;
            defer peer.close();
            _ = try self.greetWorker(&peer, id, record);
            return error.Busy;
        }
        var view = self.openController(conn, id, record) catch |err| return switch (err) {
            error.ControllerAttached => if (policy == .picker) err else error.Busy,
            error.StaleControl => if (policy == .picker) error.Busy else err,
            else => err,
        };
        errdefer view.deinit(self.a);
        self.completeCandidate(&view, record.endpoint, record.project) catch |err| return if (policy != .picker) err else switch (err) {
            error.Canceled, error.OutOfMemory => err,
            else => error.Unavailable,
        };
        return view;
    }

    fn joinRecorded(self: *Client, record: *const registry.Record, id: ids.Id, policy: RecordedPolicy) !bool {
        var view = (self.prepareRecorded(record, id, policy) catch |err| return if (policy != .picker) err else switch (err) {
            error.Busy, error.ControllerAttached, error.ProtocolMismatch, error.Canceled, error.OutOfMemory => err,
            else => error.Unavailable,
        }) orelse return false;
        errdefer view.deinit(self.a);
        if (policy == .picker) if (policy.picker) |epoch| try self.checkResumeCommit(&view, epoch);
        self.adoptView(&view);
        return true;
    }

    /// Publish one owner endpoint this launcher really owns. A failure closes
    /// that worker: an unindexed owner is never left behind.
    fn publishOwned(self: *Client, record: registry.Record) !void {
        try self.published.ensureUnusedCapacity(self.a, 1);
        const project = try self.a.dupe(u8, record.project);
        errdefer self.a.free(project);
        const endpoint = try self.a.dupe(u8, record.endpoint);
        errdefer self.a.free(endpoint);
        const reg = try self.ensureRegistry();
        try reg.register(record);
        self.published.appendAssumeCapacity(.{ .id = record.id, .project = project, .endpoint = endpoint });
    }

    fn ownsAnyWorker(self: *const Client) bool {
        return self.published.items.len != 0 or (if (self.workers) |workers| workers.list.items.len != 0 else false);
    }

    /// Retire this launcher's locator after its worker is gone. A complete
    /// checkpoint keeps the durable locator (liveness is still only the endpoint
    /// probe), and an entry already published by a later owner_instance or
    /// generation is never rewritten or removed by this one.
    fn retirePublished(self: *Client, entry: Published) void {
        const reg = if (self.reg) |*value| value else return;
        var record = (reg.resolve(self.a, entry.id, entry.project) catch return) orelse return;
        defer registry.freeRecord(self.a, &record);
        if (!std.mem.eql(u8, record.endpoint, entry.endpoint)) return;
        if (hasCheckpoint(self.a, self.io, entry.project, entry.id) catch return) return;
        reg.unpublish(entry.id, entry.project, entry.endpoint) catch {};
    }

    fn retireAllPublished(self: *Client) void {
        for (self.published.items) |entry| self.retirePublished(entry);
        for (self.published.items) |entry| {
            self.a.free(entry.project);
            self.a.free(entry.endpoint);
        }
        self.published.clearRetainingCapacity();
    }

    /// Create one foreground-owned worker and publish its locator. Used by the
    /// ordinary foreground launcher and by an explicit history resume that must
    /// not touch the local view until it is really attached.
    fn startOwnedWorker(self: *Client, project: []const u8, resume_id: ?ids.Id) !registry.Record {
        const workers = try self.ensureWorkers();
        const record = workers.create(.{
            .project = project,
            .owner = .foreground,
            .@"resume" = resume_id,
            .auto_refresh_models = self.auto_refresh,
        }) catch |err| {
            // The management-UI aliases (Busy/SessionNotFound) are for an
            // implicit "run in this project" start. An explicit resume must
            // surface the real refusal instead of a generic not-found.
            if (resume_id == null) return switch (err) {
                error.SessionInUse => error.Busy,
                error.ResumeNotFound, error.InvalidResumeLength, error.UnsafeResumeFile, error.ResumeReadOnly => error.SessionNotFound,
                else => err,
            };
            return err;
        };
        self.publishOwned(record) catch |err| {
            try workers.close(record.id, record.project, record.endpoint);
            return err;
        };
        return record;
    }

    /// Undo exactly the private candidate just published. Its record borrows
    /// worker storage, so only the independently owned locator survives close.
    fn discardOwnedCandidate(self: *Client, record: registry.Record) !void {
        try self.workers.?.close(record.id, record.project, record.endpoint);
        const entry = self.published.pop().?;
        self.retirePublished(entry);
        self.a.free(entry.project);
        self.a.free(entry.endpoint);
    }

    /// Only do account-service discovery for the account's normal HOME. An
    /// isolated HOME must not silently start using the real account's sessions.
    fn accountServiceBase(self: *Client, comptime lookup: anytype) !?[]const u8 {
        const env = self.environ orelse return null;
        const home = env.get("HOME") orelse return null;
        if (!std.fs.path.isAbsolute(home)) return null;
        var buf = try self.a.alloc(u8, 1024);
        defer self.a.free(buf);
        while (true) {
            var pw: std.c.passwd = undefined;
            var result: ?*std.c.passwd = null;
            switch (lookup(self.uid, &pw, buf.ptr, buf.len, &result)) {
                0 => {
                    const record = result orelse return null;
                    const account_home = std.mem.span(record.dir orelse return null);
                    if (!std.mem.eql(u8, std.mem.trimEnd(u8, home, "/"), std.mem.trimEnd(u8, account_home, "/"))) return null;
                    return "/run/thin-embedded";
                },
                @backingInt(std.c.E.RANGE) => buf = try self.a.realloc(buf, std.math.mul(usize, buf.len, 2) catch return error.OutOfMemory),
                @backingInt(std.c.E.NOMEM) => return error.OutOfMemory,
                @backingInt(std.c.E.ACCES), @backingInt(std.c.E.PERM) => return error.AccessDenied,
                @backingInt(std.c.E.IO) => return error.InputOutput,
                else => return error.AccountLookupFailed,
            }
        }
    }

    /// Discover once at startup. Reconnect uses only the selected directory.
    fn connectAtStartup(self: *Client, service_base: ?[]const u8, comptime lookup: anytype) !bool {
        return self.discoverControl(.startup, service_base, lookup);
    }

    /// Probe existing endpoints only; an empty listing must leave no runtime directory behind.
    pub fn connectForListing(self: *Client) !bool {
        return self.discoverControl(.listing, null, std.c.getpwuid_r);
    }

    fn discoverControl(self: *Client, mode: enum { startup, listing }, service_base: ?[]const u8, comptime lookup: anytype) !bool {
        const primary: ?*unix.Directory = self.openRuntimeDirectory(mode == .startup) catch |err| switch (err) {
            error.FileNotFound => if (mode == .startup) return err else null,
            else => return err,
        };
        if (primary) |dir| {
            if (try self.connectControlIn(dir)) return true;
        } else if (self.required_daemon_pid != null) return error.DaemonUnavailable;
        const base = service_base orelse try self.accountServiceBase(lookup) orelse return false;
        var service = unix.Directory.existingBase(self.a, base, self.uid) catch |err| switch (err) {
            error.FileNotFound, error.ForeignServiceBase => return false,
            else => return err,
        };
        errdefer service.deinit();
        if ((primary != null and primary.?.identity.eql(service.identity)) or !try self.connectControlIn(&service)) {
            service.deinit();
            return false;
        }
        if (primary) |dir| {
            dir.deinit();
            dir.* = service;
        } else self.dir = service;
        return true;
    }

    fn connectDaemonControl(self: *Client) !bool {
        return self.connectControlIn(try self.runtimeDirectory());
    }

    /// Only a missing or stale socket is a miss. A bad peer or invalid hello
    /// is an error, never permission to try a different daemon or go standalone.
    fn connectControlIn(self: *Client, dir: *const unix.Directory) !bool {
        const conn = unix.connectIn(dir, control_socket, self.waitFor(quick_timeout_ms)) catch |err| {
            return switch (err) {
                error.FileNotFound, error.ConnectionRefused => if (self.required_daemon_pid != null) error.DaemonUnavailable else false,
                else => err,
            };
        };
        self.control = conn;
        // From here the stored connection owns the descriptor exactly once.
        errdefer self.closeControl();
        if (self.required_daemon_pid) |owner| {
            if (conn.peer.pid != owner) return error.PeerPidMismatch;
        }
        // Check the daemon's exact IPC version before sending create/list/attach.
        var hello = try self.request(.hello);
        defer hello.deinit();
        var greeting = try self.controlObject(&hello, quick_timeout_ms, true);
        defer greeting.deinit();
        try validateDaemonHello(&greeting, hello.id);
        self.supports_managed_sessions = greeting.flag("managed_sessions", false);
        return true;
    }

    fn validateDaemonHello(resp: *const Response, expected_id: u64) !void {
        if (resp.uint("id") != expected_id) return error.InvalidDaemonHello;
        const version = resp.uint("v") orelse return error.InvalidDaemonHello;
        const ok = valueBool(resp.field("ok") orelse return error.InvalidDaemonHello) orelse return error.InvalidDaemonHello;
        if (!ok) {
            const name = resp.text("err") orelse return error.InvalidDaemonHello;
            if (protocol.codeFromName(name) == .canceled) return error.Canceled;
            return error.DaemonHelloRejected;
        }
        const advertised = resp.uint("protocol") orelse return error.InvalidDaemonHello;
        const daemon = valueBool(resp.field("daemon") orelse return error.NotDaemonHello) orelse return error.InvalidDaemonHello;
        if (!daemon) return error.NotDaemonHello;
        if (version != protocol.version or advertised != protocol.version) return error.DaemonVersionMismatch;
    }

    fn worksFromDaemon(self: *const Client) bool {
        return self.mode == .connect;
    }

    /// Start a fresh session this launcher owns (foreground worker) or ask the
    /// daemon to create one (connect mode). The previous view stays usable until
    /// the new worker is joined; only an explicit user action reaches this.
    fn startSession(self: *Client, project: []const u8, directory_epoch: ?u64) !void {
        if (self.worksFromDaemon()) {
            var req = try self.controlRequest(.create);
            defer req.deinit();
            try req.put("project", project);
            try req.put("auto_refresh_models", self.auto_refresh);
            var resp = try req.exchange(join_timeout_ms);
            defer resp.deinit();
            const endpoint = resp.text("endpoint") orelse return error.ProtocolError;
            // The envelope already owns `id`; the session identity travels as
            // `session`. Never treat the reply envelope id as the session.
            const raw = resp.text("session") orelse return error.ProtocolError;
            if (raw.len != 32) return error.ProtocolError;
            const id: ids.Id = raw[0..32].*;
            if (!ids.valid(id)) return error.ProtocolError;
            try self.joinProject(endpoint, id, project, .{ .fresh = true, .directory_epoch = directory_epoch });
            return;
        }
        // Publish the new worker for resume; a failed publication closes it again.
        const record = try self.startOwnedWorker(project, null);
        self.joinProject(record.endpoint, record.id, record.project, .{ .fresh = true, .directory_epoch = directory_epoch }) catch |err| {
            try self.discardOwnedCandidate(record);
            return err;
        };
    }

    fn ensureSession(self: *Client) !void {
        if (self.conn != null) return;
        try self.startSession(self.launcher, null);
    }

    /// One complete, bounded checkpoint in `project`. Read-only: no writer lock is
    /// taken here and nothing is created, so the original `.resume-lock` inode
    /// stays the only execution authority.
    fn hasCheckpoint(a: std.mem.Allocator, io: std.Io, project: []const u8, id: ids.Id) !bool {
        var root = fs.Root.open(a, io, project) catch |err| return switch (err) {
            error.FileNotFound => false,
            else => checkpointReadError(err),
        };
        defer root.deinit();
        var lease = resume_store.Lease.open(&root, id, false) catch |err| return switch (err) {
            error.ResumeNotFound => false,
            else => checkpointReadError(err),
        };
        defer lease.deinit();
        const bytes = lease.load(&root) catch |err| return switch (err) {
            error.ResumeNotFound => false,
            else => checkpointReadError(err),
        };
        defer {
            std.crypto.secureZero(u8, bytes);
            a.free(bytes);
        }
        return true;
    }

    fn controlRequest(self: *Client, op: protocol.Op) !Request {
        if (self.control == null and !try self.connectDaemonControl()) return error.Transport;
        var req = try self.request(op);
        req.target = .control;
        return req;
    }

    /// Route one settings-related request without spawning or registering a
    /// session. A live worker gets the control epoch; a daemon launcher with
    /// no worker sends the setup op over the control connection with the
    /// launcher project and no epoch; anything else has no owner to ask.
    fn trySettingsRequest(self: *Client, op: protocol.Op) !?Request {
        if (self.conn != null) {
            var req = try self.request(op);
            errdefer req.deinit();
            try req.put("epoch", self.epoch);
            return req;
        }
        if (!self.setupOnly()) return null;
        var req = try self.controlRequest(op);
        errdefer req.deinit();
        try req.put("project", self.launcher);
        self.setup_active = true;
        return req;
    }

    /// A settings callback may start the local foreground worker. A daemon launcher
    /// never creates or registers an empty session just to change a setting.
    fn settingsRequest(self: *Client, op: protocol.Op) !Request {
        if (self.conn == null and !self.worksFromDaemon()) try self.ensureSession();
        return (try self.trySettingsRequest(op)) orelse error.Unavailable;
    }

    /// Send one request over the daemon control socket. The framing/envelope is
    /// identical to the worker protocol, only the socket differs.
    fn controlObject(self: *Client, req: *Request, timeout_ms: u32, comptime daemon_hello: bool) !Response {
        const bytes = try req.out.finish();
        defer {
            std.crypto.secureZero(u8, bytes);
            req.out.a.free(bytes);
        }
        const conn = if (self.control) |*value| value else return error.Unavailable;
        conn.writeFrame(bytes, self.waitFor(timeout_ms)) catch |err| {
            self.closeControl();
            return if (daemon_hello) daemonHelloIoError(err) else transport(err);
        };
        var attempt: usize = 0;
        while (true) : (attempt += 1) {
            const frame = conn.readFrame(self.waitFor(timeout_ms)) catch |err| switch (err) {
                error.Timeout => {
                    if (attempt < 3) continue;
                    self.closeControl();
                    return if (daemon_hello) error.DaemonHelloTimeout else error.Transport;
                },
                else => {
                    self.closeControl();
                    return if (daemon_hello) daemonHelloIoError(err) else transport(err);
                },
            };
            const payload = frame orelse {
                self.closeControl();
                return if (daemon_hello) error.DaemonHelloCommunication else error.Transport;
            };
            defer self.a.free(payload);
            return parseObject(self.a, payload) catch |err| {
                self.closeControl();
                return if (daemon_hello and err == error.ProtocolError) error.InvalidDaemonHello else err;
            };
        }
    }

    fn daemonHelloIoError(err: anyerror) anyerror {
        return switch (err) {
            error.OutOfMemory, error.Canceled => err,
            error.FrameTooLarge => error.InvalidDaemonHello,
            error.Timeout => error.DaemonHelloTimeout,
            else => error.DaemonHelloCommunication,
        };
    }

    fn controlExchange(self: *Client, req: *Request, timeout_ms: u32) !Response {
        var resp = try self.controlObject(req, timeout_ms, false);
        errdefer resp.deinit();
        switch (try validateEnvelope(&resp, req.id, req.op == .create)) {
            .ok => {},
            .rejected => |cause| return cause,
        }
        return resp;
    }

    // -- management --------------------------------------------------------

    fn manageFn(context: *anyopaque, a: std.mem.Allocator, options: session_client.Manage) anyerror!session_client.Outcome {
        const self = fromContext(context);
        return switch (options) {
            .saved_sessions => self.manageSavedSessions(a),
            .background_jobs => .{ .background_jobs = try self.readBackgroundJobs(a) },
            .new_session => self.manageNew(a),
            .change_directory => |path| self.manageChangeDirectory(a, path),
            .@"resume" => |target| self.manageResume(a, target),
        };
    }

    /// `/new` follows the active project, including a cross-project resume. Own
    /// the path across waits that may pump, revoke or replace the previous view.
    fn manageNew(self: *Client, a: std.mem.Allocator) !session_client.Outcome {
        const project = try self.a.dupe(u8, self.currentProject());
        defer self.a.free(project);
        const notice = try a.dupe(u8, if (self.session != null)
            "New session; previous session keeps running"
        else
            "New session");
        errdefer a.free(notice);
        try self.startSession(project, null);
        return .{ .switched = true, .notice = notice };
    }

    /// Unlike a worktree tool path this is an explicit directory selection.
    /// Let the filesystem resolve symlinks and `..` in traversal order; no
    /// shell, glob, environment substitution, lexical collapse or process chdir.
    fn directoryPath(self: *Client, a: std.mem.Allocator, path: []const u8) ![]u8 {
        if (path.len == 0 or std.mem.findAny(u8, path, "\x00\r\n") != null or !std.unicode.utf8ValidateSlice(path)) return error.InvalidPath;
        const home_path = std.mem.eql(u8, path, "~") or std.mem.startsWith(u8, path, "~/");
        const base = if (home_path) blk: {
            const env = self.environ orelse return error.InvalidPath;
            const home = env.get("HOME") orelse return error.InvalidPath;
            if (!std.fs.path.isAbsolute(home)) return error.InvalidPath;
            break :blk home;
        } else self.currentProject();
        const suffix = if (home_path) std.mem.trimStart(u8, path[1..], "/") else path;
        // Traversing the final `.` also checks search permission on the target.
        const absolute = if (std.fs.path.isAbsolute(path))
            try std.fs.path.join(a, &.{ path, "." })
        else
            try std.fs.path.join(a, &.{ base, suffix, "." });
        defer a.free(absolute);
        const dir = try std.Io.Dir.openDirAbsolute(self.io, absolute, .{});
        defer dir.close(self.io);
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const n = try dir.realPath(self.io, &buf);
        return a.dupe(u8, buf[0..n]);
    }

    /// A launcher without a session may create its first view. An attached
    /// view needs an idle, synchronized controller, not just a cached UI hint.
    fn requireDirectoryControl(self: *Client, epoch: u64) !void {
        if (epoch != self.epoch) return error.StaleControl;
        if (self.need_history or self.resume_snapshot_pending or self.initial_settings_loading or self.stream_recovery_pending) return error.Unavailable;
        if (self.conn == null) {
            if (epoch != 0 or self.session != null) return error.StaleControl;
            if (self.worksFromDaemon() and self.control == null) return error.Unavailable;
            return;
        }
        if (epoch == 0 or self.session == null or self.view_project == null) return error.StaleControl;
        if (!self.cache.valid) return error.Unavailable;
        if (self.cache.busy) return error.Busy;
        var resp = try self.controllerSnapshot(epoch);
        defer resp.deinit();
        const fields = resp.field("snapshot").?.object;
        if (valueBool(fields.get("busy") orelse return error.ProtocolError) orelse return error.ProtocolError) return error.Busy;
        if ((fields.get("pending") orelse return error.ProtocolError) != .null) return error.Busy;
        for ([_][]const u8{ "steering", "follow_up" }) |key| {
            if ((valueU64(fields.get(key) orelse return error.ProtocolError) orelse return error.ProtocolError) != 0) return error.Busy;
        }
        if (self.stream) |stream| try stream.checkRunning();
    }

    /// Query the bound controller without publishing a snapshot out of watch order.
    fn controllerSnapshot(self: *Client, epoch: u64) !Response {
        if (epoch == 0 or epoch != self.epoch) return error.StaleControl;
        var req = try self.request(.snapshot);
        defer req.deinit();
        var resp = try req.exchange(quick_timeout_ms);
        errdefer resp.deinit();
        const snapshot = resp.field("snapshot") orelse return error.ProtocolError;
        if (snapshot != .object) return error.ProtocolError;
        const fields = snapshot.object;
        if (self.stream_recovery_pending) return error.Unavailable;
        const reported = valueU64(fields.get("epoch") orelse return error.ProtocolError) orelse return error.ProtocolError;
        if (epoch != self.epoch or reported != epoch or
            !(valueBool(fields.get("attached") orelse return error.ProtocolError) orelse return error.ProtocolError)) return error.StaleControl;
        return resp;
    }

    fn requireResumeIdle(self: *Client, epoch: u64) !void {
        var resp = try self.controllerSnapshot(epoch);
        defer resp.deinit();
        const busy = resp.field("snapshot").?.object.get("busy") orelse return error.ProtocolError;
        if (valueBool(busy) orelse return error.ProtocolError) return error.CurrentSessionRunning;
    }

    fn checkResumeCommit(self: *Client, view: *Candidate, epoch: u64) !void {
        try self.requireResumeIdle(epoch);
        try view.stream.?.checkRunning();
    }

    fn manageChangeDirectory(self: *Client, a: std.mem.Allocator, path: []const u8) !session_client.Outcome {
        const epoch = self.epoch;
        try self.requireDirectoryControl(epoch);
        const destination = try self.directoryPath(a, path);
        errdefer a.free(destination);
        if (std.mem.eql(u8, destination, self.currentProject())) return .{ .notice = destination };
        try self.startSession(destination, epoch);
        return .{ .switched = true, .notice = destination };
    }

    fn readBackgroundJobs(self: *Client, a: std.mem.Allocator) ![]background.Job {
        // No attached instance on a fresh launcher: never create one to list it.
        if (self.conn == null) return if (self.session == null) a.alloc(background.Job, 0) else error.Unavailable;
        var rows: std.ArrayList(background.Job) = .empty;
        errdefer rows.deinit(a);
        var before: ?u64 = null;
        while (true) {
            var req = try self.request(.background_jobs);
            defer req.deinit();
            if (before) |cursor| try req.put("before", cursor);
            var resp = try req.exchange(quick_timeout_ms);
            defer resp.deinit();
            const page = resp.field("jobs") orelse return error.ProtocolError;
            if (page != .array or page.array.items.len > protocol.jobs_per_page) return error.ProtocolError;
            const next = resp.uint("next") orelse return error.ProtocolError;
            if (next != 0 and (page.array.items.len != protocol.jobs_per_page or (before != null and next >= before.?))) return error.ProtocolError;
            for (page.array.items) |entry| try rows.append(a, protocol.decodeJob(entry) catch return error.ProtocolError);
            if (next == 0) return rows.toOwnedSlice(a);
            before = next;
        }
    }

    fn manageSavedSessions(self: *Client, a: std.mem.Allocator) !session_client.Outcome {
        if (self.worksFromDaemon()) return .{ .saved_sessions = try self.daemonSessions(a) };
        var root = try fs.Root.open(a, self.io, self.currentProject());
        defer root.deinit();
        const rows = try resume_store.list(&root, a);
        errdefer @import("../core/session_metadata.zig").freeSavedSessions(a, rows);
        const started = Io.Clock.awake.now(self.io);
        for (rows) |*row| {
            if (activityRoomMs(started, self.io) < 36) {
                row.activity = .unknown;
            } else if (self.reg) |*reg| {
                const record = reg.resolve(a, row.id, self.currentProject()) catch |err| switch (err) {
                    error.Canceled, error.OutOfMemory => return err,
                    else => {
                        row.activity = .unknown;
                        continue;
                    },
                };
                if (record) |item| {
                    defer registry.freeRecord(a, &item);
                    row.activity = try self.foregroundActivity(item);
                }
            } else row.activity = .unknown;
        }
        return .{ .saved_sessions = rows };
    }

    fn foregroundActivity(self: *Client, record: registry.Record) !@import("../core/session_metadata.zig").Activity {
        // A retained archive locator is not a live process. Never dial an
        // endpoint from a different runtime; only a definite miss means idle.
        if (record.endpoint.len == 0 or record.owner != .foreground) return .unknown;
        var conn = unix.connect(self.a, record.endpoint, self.uid, self.waitFor(12)) catch |err| return switch (err) {
            error.FileNotFound, error.ConnectionRefused => blk: {
                self.reg.?.runtime.verify() catch break :blk .unknown;
                break :blk .none;
            },
            error.Canceled, error.OutOfMemory => err,
            else => .unknown,
        };
        defer conn.close();
        return registry.foregroundActivity(&conn, self.waitFor(12), record) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => err,
            else => .unknown,
        };
    }

    fn checkpointSummary(self: *Client, record: registry.Record) !?resume_store.Summary {
        var root = try fs.Root.open(self.a, self.io, record.project);
        defer root.deinit();
        return resume_store.summary(&root, record.id);
    }

    /// Take only the kernel peer credentials of a checkpoint-less worker. No
    /// protocol round trip, controller claim or worker request on picker open.
    fn hasRecordedPeer(self: *Client, record: registry.Record) !bool {
        if (record.endpoint.len == 0) return false;
        var conn = unix.connect(self.a, record.endpoint, self.uid, self.waitFor(10)) catch |err| return switch (err) {
            error.Canceled, error.OutOfMemory => err,
            else => false,
        };
        defer conn.close();
        return conn.peer.pid == record.pid;
    }

    fn daemonSessions(self: *Client, a: std.mem.Allocator) ![]resume_store.Summary {
        const reg = try self.ensureRegistry();
        const records = try reg.daemonRecords(self.a);
        defer registry.freeRecords(self.a, records);
        var rows: std.ArrayList(resume_store.Summary) = .empty;
        errdefer {
            for (rows.items) |row| a.free(row.project.?);
            rows.deinit(a);
        }
        for (records) |record| {
            const saved = self.checkpointSummary(record) catch |err| switch (err) {
                error.Canceled, error.OutOfMemory => return err,
                else => null, // A removed/inaccessible project cannot hide other sessions.
            };
            var row = saved orelse blk: {
                if (!try self.hasRecordedPeer(record)) continue;
                break :blk resume_store.Summary{ .id = record.id, .modified_ms = std.math.cast(i64, record.updated_ms) orelse 0 };
            };
            try rows.ensureUnusedCapacity(a, 1);
            row.project = try a.dupe(u8, record.project);
            if (record.endpoint.len == 0) row.activity = .unknown; // Different runtime; do not dial it or assert inactivity.
            rows.appendAssumeCapacity(row);
        }
        if (rows.items.len != 0) {
            const started = Io.Clock.awake.now(self.io);
            var observer = try self.openActivityObserver(reg);
            defer if (observer) |*conn| conn.close();
            self.overlayManagedActivity(rows.items, if (observer) |*conn| conn else null, started) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => return err,
                else => {}, // Completed observations survive. Unanswered rows are already unknown.
            };
        }
        std.mem.sort(resume_store.Summary, rows.items, {}, struct {
            fn less(_: void, left: resume_store.Summary, right: resume_store.Summary) bool {
                if (left.modified_ms != right.modified_ms) return left.modified_ms > right.modified_ms;
                const order = std.mem.order(u8, &left.id, &right.id);
                if (order != .eq) return order == .lt;
                return std.mem.order(u8, left.project.?, right.project.?) == .lt;
            }
        }.less);
        return rows.toOwnedSlice(a);
    }

    const RowKey = struct {
        id: []const u8,
        project: []const u8,
        fn order(self: RowKey, row: resume_store.Summary) std.math.Order {
            const by_id = std.mem.order(u8, self.id, &row.id);
            return if (by_id == .eq) std.mem.order(u8, self.project, row.project.?) else by_id;
        }
        fn less(_: void, l: resume_store.Summary, r_: resume_store.Summary) bool {
            return (RowKey{ .id = &l.id, .project = l.project.? }).order(r_) == .lt;
        }
    };

    fn activityRoomMs(started: Io.Timestamp, io: Io) u32 {
        const elapsed = @max(0, started.untilNow(io, .awake).toMilliseconds());
        return @intCast(1000 -| @as(u64, @intCast(elapsed)));
    }

    /// An optional listing timeout must not consume a partial reply on the
    /// user's control socket or disturb their current view. Pin the same peer.
    fn openActivityObserver(self: *Client, reg: *Registry) !?unix.Connection {
        const owner = self.control orelse return null;
        if (!self.supports_managed_sessions) return null;
        var conn = unix.connectIn(&reg.runtime, control_socket, self.waitFor(100)) catch |err| return switch (err) {
            error.Canceled, error.OutOfMemory => err,
            else => null,
        };
        if (conn.peer.pid == owner.peer.pid) return conn;
        conn.close();
        return null;
    }

    /// One bounded page from this daemon, never a controller claim. Both the
    /// CLI listing and picker use the same validated monotone continuation.
    fn managedPage(self: *Client, conn: *unix.Connection, page: *u64, include_attachment: bool, timeout_ms: u32) !Response {
        var req = try self.request(.managed_sessions);
        defer req.deinit();
        try req.put("page", page.*);
        if (include_attachment) try req.put("include_attachment", true);
        var resp = try self.exchangeOn(conn, &req, timeout_ms);
        errdefer resp.deinit();
        if (resp.uint("page") != page.*) return error.ProtocolError;
        const next = resp.uint("next") orelse return error.ProtocolError;
        const more = resp.field("more") orelse return error.ProtocolError;
        if (more != .bool or (if (more.bool) next <= page.* else next != 0)) return error.ProtocolError;
        const sessions = resp.field("sessions") orelse return error.ProtocolError;
        if (sessions != .array) return error.ProtocolError;
        page.* = next;
        return resp;
    }

    fn overlayManagedActivity(self: *Client, rows: []resume_store.Summary, observer: ?*unix.Connection, started: Io.Timestamp) !void {
        const conn = observer orelse {
            for (rows) |*row| row.activity = .unknown;
            return;
        };
        // Join by the complete (ID, canonical project) pair, not by display title
        // or short ID. The caller restores the picker’s recency order afterwards.
        std.mem.sort(resume_store.Summary, rows, {}, RowKey.less);
        const local_unseen = try self.a.alloc(bool, rows.len);
        defer self.a.free(local_unseen);
        for (rows, local_unseen) |*row, *unseen| {
            unseen.* = row.activity == .none;
            row.activity = .unknown;
        }
        var page: u64 = 0;
        while (true) {
            // exchangeOn permits one write and up to four read waits.
            const slice_ms = activityRoomMs(started, self.io) / 5;
            if (slice_ms == 0) return;
            var resp = try self.managedPage(conn, &page, true, slice_ms);
            defer resp.deinit();
            for (resp.field("sessions").?.array.items) |entry| {
                const key = RowKey{ .id = util_json.string(util_json.get(entry, "id")) orelse return error.ProtocolError, .project = util_json.string(util_json.get(entry, "project")) orelse return error.ProtocolError };
                if (key.id.len != 32 or !ids.valid(key.id[0..32].*) or !std.fs.path.isAbsolute(key.project)) return error.ProtocolError;
                const i = std.sort.binarySearch(resume_store.Summary, rows, key, RowKey.order) orelse continue;
                const raw = util_json.string(util_json.get(entry, "state")) orelse return error.ProtocolError;
                const state = std.meta.stringToEnum(protocol.ManagedState, raw) orelse return error.ProtocolError;
                const attached = util_json.get(entry, "attached");
                local_unseen[i] = false;
                rows[i].activity = if (state == .unknown or attached == null or attached.? != .bool) .unknown else .known(state != .idle, attached.?.bool);
            }
            if (page == 0) break;
        }
        for (rows, local_unseen) |*row, unseen| if (unseen) {
            row.activity = .none;
        };
    }

    fn manageResume(self: *Client, a: std.mem.Allocator, target: session_client.ResumeTarget) !session_client.Outcome {
        const id = target.id;
        if (!ids.valid(id)) return error.SessionNotFound;
        const daemon = self.worksFromDaemon();
        if (daemon != (target.project != null)) return error.SessionNotFound;
        const project = target.project orelse self.currentProject();
        const current = self.conn != null and self.epoch != 0 and self.session != null and std.mem.eql(u8, &self.session.?, &id) and
            self.view_project != null and std.mem.eql(u8, self.view_project.?, project);
        const notice = if (current) try a.dupe(u8, "Already attached") else try target.boundary(a);
        errdefer a.free(notice);
        if (!daemon and current) return .{ .notice = notice };
        // Queued controls may run before watch delivery. Check the source owner
        // before touching a target, then again after its baseline is prepared.
        const source_epoch: ?u64 = if (!current and self.conn != null) self.epoch else null;
        if (source_epoch) |epoch| try self.requireResumeIdle(epoch);

        // The project from the UI is only a registry key, never a filesystem
        // path until strict lookup has matched the full (project, id) pair.
        const reg = try self.ensureRegistry();
        const record = try reg.resolve(self.a, id, project);
        defer if (record) |*found| registry.freeRecord(self.a, found);
        if (record) |*found| {
            if (daemon and found.owner != .daemon) return error.SessionNotFound;
            if (current) {
                if (found.endpoint.len == 0 or self.conn.?.peer.pid != found.pid) return error.Unavailable;
                return .{ .notice = notice };
            }
            if (found.endpoint.len != 0 and try self.joinRecorded(found, id, .{ .picker = source_epoch })) {
                self.markSessionUsed(found.project, id);
                return .{ .switched = true, .restored = true, .notice = notice };
            }
        } else if (daemon) return error.SessionNotFound;
        // An empty endpoint is a durable historical locator, not a pathname
        // from the previous runtime directory that this client may dial.
        const selected = if (record) |found| found.project else project;
        if (!try hasCheckpoint(self.a, self.io, selected, id)) return error.ResumeNotFound;
        try self.resumeSession(selected, id, .{ .picker = source_epoch });
        return .{ .switched = true, .restored = true, .notice = notice };
    }

    /// Restore one history into a brand-new worker without submitting anything.
    /// The `.resume-lock` inside that project stays the final authority: a busy
    /// lease refuses the resume and leaves the current view untouched.
    fn resumeSession(self: *Client, project: []const u8, id: ids.Id, mode: union(enum) { startup, picker: ?u64 }) !void {
        const continuing = mode == .startup;
        const source_epoch = if (continuing) null else mode.picker;
        if (self.worksFromDaemon()) {
            var req = try self.controlRequest(.create);
            defer req.deinit();
            try req.put("project", project);
            try req.put("auto_refresh_models", self.auto_refresh);
            try req.put("resume", id[0..]);
            var resp = try req.exchange(join_timeout_ms);
            defer resp.deinit();
            const endpoint = resp.text("endpoint") orelse return error.ProtocolError;
            const raw = resp.text("session") orelse return error.ProtocolError;
            if (raw.len != 32) return error.ProtocolError;
            const session: ids.Id = raw[0..32].*;
            if (!ids.valid(session) or !std.mem.eql(u8, &session, &id)) return error.ProtocolError;
            const created_pid: ?u32 = if (continuing) blk: {
                const pid = std.math.cast(u32, resp.uint("pid") orelse return error.ProtocolError) orelse return error.ProtocolError;
                if (pid <= 1) return error.ProtocolError;
                break :blk pid;
            } else null;
            try self.joinProject(endpoint, id, project, .{ .continuing = continuing, .picker = !continuing, .created_pid = created_pid, .resume_epoch = source_epoch });
            self.markSessionUsed(self.view_project.?, id);
            return;
        }
        // Local mode owns the restored worker and publishes its locator.
        const record = try self.startOwnedWorker(project, id);
        self.joinProject(record.endpoint, record.id, record.project, .{ .continuing = continuing, .picker = !continuing, .resume_epoch = source_epoch }) catch |err| {
            // The locator is already public. Another controller can win our
            // first attach; keep that worker under normal launcher ownership.
            if (!continuing and (err == error.ControllerAttached or err == error.Busy)) return err;
            try self.discardOwnedCandidate(record);
            return err;
        };
        self.markSessionUsed(record.project, id);
    }

    /// A bare --continue selects once, before even opening the runtime/index.
    /// No picker rows, setup RPC, initial empty worker or submitted input.
    fn continueLatest(self: *Client) !void {
        var root = try fs.Root.open(self.a, self.io, self.launcher);
        defer root.deinit();
        const id = try resume_store.latest(&root) orelse return error.NoSessionToContinue;
        const daemon = @import("../platform/capabilities.zig").daemon and try self.connectAtStartup(null, std.c.getpwuid_r);
        self.continueSelected(&root, id, daemon) catch |err| return switch (err) {
            error.Busy, error.SessionInUse => error.ContinueSessionBusy,
            else => err,
        };
    }

    fn continueSelected(self: *Client, root: *fs.Root, id: ids.Id, daemon: bool) !void {
        // Foreground locators must be read against the launcher's runtime,
        // which may differ from the selected system-service directory. A bad
        // record is fatal, not a missing entry or permission to replace it.
        var primary: ?Registry = try Registry.init(self.a, self.io, self.environ orelse return error.Unavailable);
        defer if (primary) |*reg| reg.deinit();
        const local = try primary.?.resolveForContinue(self.a, id, root.path);
        defer if (local) |*record| registry.freeRecord(self.a, record);
        if (daemon and local != null and local.?.owner == .daemon) {
            // Only the authenticated daemon directory can authorize an attach.
            // A previous-runtime daemon locator is historical (empty endpoint).
            const reg = try self.ensureRegistry();
            const selected = try reg.resolve(self.a, id, root.path) orelse return error.SessionNotFound;
            defer registry.freeRecord(self.a, &selected);
            if (selected.owner != .daemon) return error.OwnerMismatch;
            self.mode = .connect;
            if (selected.endpoint.len != 0 and try self.joinRecorded(&selected, id, .daemon_continue)) {
                self.markSessionUsed(root.path, id);
                return;
            }
        } else {
            // No daemon claim on this history. Drop its control/dir; both
            // publication and shutdown must belong to this foreground owner.
            if (self.dir) |*dir| {
                try dir.verify();
                dir.deinit();
            }
            self.dir = null;
            self.closeControl();
            self.reg = primary;
            primary = null;
            self.mode = .foreground;
            if (local) |*record| {
                if (record.endpoint.len != 0) _ = try self.joinRecorded(record, id, .unclaimed_only);
            }
        }
        // Preflight this exact project's selected ID, never a second scan.
        // Report permission/unsafe-lock errors unchanged. The new worker must
        // acquire and HOLD the same lease before it can publish a ready owner.
        if (try resume_store.summary(root, id) == null) return error.ResumeNotFound;
        var lease = try resume_store.Lease.open(root, id, true);
        lease.deinit();
        try self.resumeSession(root.path, id, .startup);
    }

    /// Best-effort recency stamp for the `/resume` picker. A failed touch never
    /// changes attach/resume authorization or the current view.
    fn markSessionUsed(self: *Client, project: []const u8, id: ids.Id) void {
        var root = fs.Root.open(self.a, self.io, project) catch return;
        defer root.deinit();
        resume_store.touch(&root, id) catch {};
    }

    // -- UI settings callbacks --------------------------------------------

    fn configureFn(context: *anyopaque, key: []const u8) anyerror!void {
        const self = fromContext(context);
        try self.login(null, key);
    }

    fn codexLoginFn(context: *anyopaque, action: codex_login.Action, generation: u64) anyerror!void {
        const self = fromContext(context);
        // Only start may create a session. Never route an old callback to a
        // replacement worker or the launcher's control socket.
        if (action == .start and generation != 0) return error.InvalidSequence;
        if (action == .submit) {
            const callback = action.submit;
            if (callback.len == 0 or callback.len > codex_login.max_callback_bytes or
                std.mem.findScalar(u8, callback, 0) != null or !std.unicode.utf8ValidateSlice(callback)) return error.InvalidInput;
        }
        if (self.conn == null) {
            if (action != .start) return error.StaleControl;
            try self.ensureSession();
        }
        var req = try self.request(.codex_login);
        defer req.deinit();
        try req.put("epoch", self.epoch);
        try req.put("action", @tagName(action));
        try req.put("generation", generation);
        if (action == .submit) try req.put("callback", action.submit);
        var resp = try req.exchange(quick_timeout_ms);
        defer resp.deinit();
        self.refreshSnapshot();
        self.rebuild();
    }

    fn configureProviderFn(context: *anyopaque, provider: core_config.providers.Id, key: []const u8) anyerror!void {
        const self = fromContext(context);
        try self.login(provider.slug(), key);
    }

    fn login(self: *Client, provider: ?[]const u8, key: []const u8) !void {
        if (key.len == 0) return error.InvalidInput;
        var req = try self.settingsRequest(.login);
        defer req.deinit();
        if (provider) |name| try req.put("provider", name);
        try req.put("key", key);
        var resp = try req.exchange(quick_timeout_ms);
        defer resp.deinit();
        self.dirty = true;
        self.refreshSettings();
        self.refreshSnapshot();
        self.rebuild();
    }

    fn selectModelFn(context: *anyopaque, name: []const u8) anyerror!void {
        const self = fromContext(context);
        if (name.len == 0 or name.len > protocol.max_name) return error.InvalidInput;
        var req = try self.settingsRequest(.model_select);
        defer req.deinit();
        try req.put("name", name);
        var resp = try req.exchange(quick_timeout_ms);
        defer resp.deinit();
        self.dirty = true;
        self.refreshSettings();
        self.refreshSnapshot();
        self.rebuild();
    }

    fn setEffortFn(context: *anyopaque, effort: shared.ReasoningEffort) anyerror!void {
        const self = fromContext(context);
        const name = effort.name() orelse return error.InvalidInput;
        var req = try self.settingsRequest(.effort);
        defer req.deinit();
        try req.put("value", name);
        var resp = try req.exchange(quick_timeout_ms);
        defer resp.deinit();
        self.dirty = true;
        self.refreshSettings();
        self.rebuild();
    }

    fn cycleEffortFn(context: *anyopaque) anyerror!shared.ReasoningEffort {
        const self = fromContext(context);
        var req = try self.settingsRequest(.cycle_effort);
        defer req.deinit();
        var resp = try req.exchange(quick_timeout_ms);
        defer resp.deinit();
        self.dirty = true;
        self.refreshSettings();
        self.rebuild();
        const value = resp.text("value") orelse return error.ProtocolError;
        return shared.ReasoningEffort.fromName(value);
    }

    fn preferenceFn(context: *anyopaque, key: preferences.Key, value: ?u32) anyerror!void {
        const self = fromContext(context);
        var req = try self.settingsRequest(.preference);
        defer req.deinit();
        try req.put("key", @tagName(key));
        if (value) |number| try req.put("value", number);
        var resp = try req.exchange(quick_timeout_ms);
        defer resp.deinit();
        self.dirty = true;
        self.refreshSettings();
        self.rebuild();
    }

    /// One explicit proxy allowlist mutation. The callback carries the complete
    /// provider/raw-model id and the enable flag; this adapter never invents an
    /// endpoint and never sends proxy credentials or addresses on the wire.
    fn proxyFn(context: *anyopaque, name: []const u8, enabled: bool) anyerror!void {
        const self = fromContext(context);
        if (name.len == 0 or name.len > protocol.max_name) return error.InvalidInput;
        var req = try self.settingsRequest(.proxy_model);
        defer req.deinit();
        try req.put("name", name);
        try req.put("enabled", enabled);
        var resp = try req.exchange(quick_timeout_ms);
        defer resp.deinit();
        self.dirty = true;
        self.refreshSettings();
        self.rebuild();
    }

    /// Explicit proxy endpoint mutation: one strict `value` string, or an empty
    /// string to clear. The endpoint is parsed locally first, so malformed input
    /// produces zero wire traffic. The request carries the existing controller
    /// epoch (worker) or project (setup control), never a new field.
    fn proxyAddressFn(context: *anyopaque, value: []const u8) anyerror!void {
        const self = fromContext(context);
        if (value.len > core_config.max_proxy_endpoint_bytes) return error.InvalidInput;
        _ = core_config.parseProxyEndpoint(value) catch return error.InvalidInput;
        var req = try self.settingsRequest(.proxy_address);
        defer req.deinit();
        try req.put("value", value);
        var resp = try req.exchange(quick_timeout_ms);
        defer resp.deinit();
        self.dirty = true;
        self.refreshSettings();
        self.rebuild();
    }

    fn helperSelection(self: *Client, comptime op: protocol.Op, choice: settings_model_picker.Choice) !void {
        var req = try self.settingsRequest(op);
        defer req.deinit();
        switch (choice) {
            .off => try req.put("off", true),
            .model => |name| {
                try req.put("off", false);
                try req.put("name", name);
            },
        }
        var resp = try req.exchange(quick_timeout_ms);
        defer resp.deinit();
        if (op == .suggestion_model and req.target != .control) {
            const floor = resp.uint("suggestion_floor") orelse return error.ProtocolError;
            if (floor == 0 or floor <= self.suggestion_save_floor) return error.ProtocolError;
            self.suggestion_save_floor = floor;
            if (self.cache.suggestion.generation <= floor) {
                self.cache.suggestion = .{ .generation = floor };
                self.suggestion_stamp = 0;
            }
            // Invalidate already exported projections too, before the save receipt
            // exposes the new setting. Only a newer ordered hint may rebind.
            _ = self.suggestion_fence.fetchAdd(1, .release);
            if (self.cache.suggestion.generation > floor) self.bindSuggestion();
        }
        self.dirty = true;
        self.refreshSettings();
        self.rebuild();
    }

    fn refreshModelsFn(context: *anyopaque) anyerror!void {
        const self = fromContext(context);
        var req = try self.settingsRequest(.refresh_models);
        defer req.deinit();
        var resp = try req.exchange(quick_timeout_ms);
        defer resp.deinit();
        const started = try decodeRefresh(resp.object);
        if (started.origin != .manual or started.phase != .started) return error.ProtocolError;
        if (started.newer(self.cache.metadata_refresh)) self.cache.metadata_refresh = started;
        // Admission did not change the catalog. Its eventual publication owns
        // the existing settings reload, including on the setup-only route.
        self.rebuild();
    }

    fn pollModelsFn(context: *anyopaque, wait: bool) bool {
        const self = fromContext(context);
        // Metadata polling is a background probe: it must never create or
        // register a session on either route.
        var req = (self.trySettingsRequest(.poll_metadata) catch return false) orelse return false;
        defer req.deinit();
        req.put("wait", wait) catch return false;
        var resp = req.exchange(quick_timeout_ms) catch return false;
        defer resp.deinit();
        const changed = resp.flag("changed", false);
        if (changed) {
            const event = decodeRefresh(resp.object) catch {
                self.poll_error = error.ProtocolError;
                return false;
            };
            if (event.newer(self.cache.metadata_refresh)) self.cache.metadata_refresh = event;
            self.dirty = true;
            self.refreshSettings();
            self.rebuild();
        }
        return changed;
    }

    // -- foreground ownership ---------------------------------------------

    fn finishForeground(self: *Client) void {
        // Stop every worker this launcher created. Each worker's shutdown path
        // owns cancel/join/save; an attached daemon session is never touched.
        self.loseView();
        if (self.workers) |*workers| {
            workers.shutdown() catch {};
        }
        // Clean close keeps the durable locator of any complete checkpoint; an
        // empty session's entry is removed only while it still points at this
        // launcher's own endpoint.
        self.retireAllPublished();
    }
};

/// Per-mode request table. Every function copies before returning.
const table = session_client.VTable{
    .snapshot_fn = Client.snapshotFn,
    .submit_fn = Client.submitFn,
    .poll_fn = Client.pollFn,
    .buffered_fn = Client.bufferedFn,
    .acknowledge_fn = Client.acknowledgeFn,
    .acknowledge_range_fn = Client.acknowledgeRangeFn,
    .cancel_fn = Client.cancelFn,
    .cancel_clear_fn = Client.cancelClearFn,
    .set_confirming_fn = Client.setConfirmingFn,
    .approve_fn = Client.approveFn,
    .enqueue_fn = Client.enqueueFn,
    .withdraw_fn = Client.withdrawFn,
    .manage_fn = Client.manageFn,
    .detach_fn = Client.detachFn,
};

fn kindName(kind: session_client.TaskKind) []const u8 {
    return @tagName(kind);
}

/// The epoch an item may be displayed under: the wire epoch when the codec
/// supplied one (and it matches), else the current control epoch. Null means
/// "drop this event": it belongs to a control epoch this view no longer owns.
fn itemEpoch(current: u64, decoded: *const protocol.DecodedEvent) ?u64 {
    if (decoded.epoch == 0) return current;
    if (decoded.epoch != current) return null;
    return decoded.epoch;
}

/// Merge the codec's independent provenance into the owned copy. Both are
/// lossy only in the safe direction: one truncated block list or an already
/// clipped payload can never be promoted to a complete final answer.
fn mergeFlags(item: *session_client.Item, decoded: *const protocol.DecodedEvent) void {
    item.tool_ordinal = decoded.tool_ordinal;
    item.display_truncated = item.display_truncated or decoded.display_truncated;
    item.canonical_complete = item.canonical_complete and decoded.canonical_complete;
}

// ---------------------------------------------------------------------------
// Settings sub-decoding
// ---------------------------------------------------------------------------

fn effortBit(effort: shared.ReasoningEffort) ?u8 {
    for (shared.activity.effort_order, 0..) |level, index| {
        if (level == effort) return @as(u8, 1) << @intCast(index);
    }
    return null;
}

fn parseEfforts(value: std.json.Value) shared.activity.EffortSet {
    var mask: u8 = 0;
    switch (value) {
        .array => |array| for (array.items) |entry| switch (entry) {
            .string => |name| if (effortBit(shared.ReasoningEffort.fromName(name))) |bit| {
                mask |= bit;
            },
            else => {},
        },
        .integer => |raw| if (raw >= 0 and raw <= 0x7f) {
            mask = @intCast(raw);
        },
        .string => |name| if (effortBit(shared.ReasoningEffort.fromName(name))) |bit| {
            mask |= bit;
        },
        else => {},
    }
    return .{ .mask = mask };
}

fn parseConfigured(value: std.json.Value) u8 {
    return switch (value) {
        .bool => |flag| if (flag) 0xff else 0,
        .integer => |mask| if (mask > 0) @intCast(@min(mask, @as(i64, 0xff))) else 0,
        .array => |array| blk: {
            var mask: u8 = 0;
            for (array.items) |entry| switch (entry) {
                .string => |name| if (std.meta.stringToEnum(core_config.providers.Id, name)) |id| {
                    mask |= @as(u8, 1) << @intCast(@backingInt(id));
                },
                else => {},
            };
            break :blk mask;
        },
        else => 0,
    };
}

fn parseLimits(value: std.json.Value, base: core_config.Limits) core_config.Limits {
    var limits = base;
    const object = switch (value) {
        .object => |map| map,
        else => return limits,
    };
    inline for (.{ "command_timeout_ms", "request_timeout_ms" }) |name| {
        if (object.get(name)) |entry| {
            if (valueU64(entry)) |number| @field(limits, name) = @intCast(@min(number, std.math.maxInt(u32)));
        }
    }
    if (object.get("compaction_enabled")) |entry| {
        if (valueBool(entry)) |flag| limits.compaction_enabled = flag;
    }
    if (object.get("show_reported_usage")) |entry| {
        if (valueBool(entry)) |flag| limits.show_reported_usage = flag;
    }
    return limits;
}

/// One accepted model row plus the inline flags the owner projects with it.
/// `official` and `disabled` are index-aligned with the accepted catalog, so
/// one accepted-row set produces both the models and their flags.
const ModelRow = struct {
    model: core_config.Model,
    official: bool = false,
    disabled: bool = false,
};

fn parseModelRow(value: std.json.Value, slot: ModelSlot) ?ModelRow {
    const object = switch (value) {
        .object => |map| map,
        else => return null,
    };
    const name = switch (object.get("name") orelse return null) {
        .string => |text| text,
        else => return null,
    };
    // Helper choices carry the complete provider alias + '/' + raw model id.
    const max_bytes = if (slot == .models) protocol.max_name else settings_model_picker.max_name_bytes;
    if (name.len == 0 or name.len > max_bytes) return null;
    var row: ModelRow = .{ .model = .{
        .name = name,
        .context_tokens = @intCast(@min(valueU64(object.get("context_tokens") orelse .{ .integer = 0 }) orelse 0, std.math.maxInt(u32))),
    } };
    if (object.get("protocol")) |entry| switch (entry) {
        .string => |text| if (std.meta.stringToEnum(ProtocolKind, text)) |kind| {
            row.model.protocol = kind;
        },
        else => {},
    };
    // Public capability number only. It is the owner's projected value, never
    // a user declaration, so it stays metadata-sourced rather than explicit.
    if (object.get("output_tokens")) |entry| if (valueU64(entry)) |tokens| {
        row.model.output_tokens = @intCast(@min(tokens, std.math.maxInt(u32)));
        row.model.output_source = .metadata;
    };
    row.official = valueBool(object.get("official") orelse .{ .bool = false }) orelse false;
    row.disabled = valueBool(object.get("disabled") orelse .{ .bool = false }) orelse false;
    return row;
}

const ModelSlot = enum { models, image_models, suggestion_models };

fn parseModels(a: std.mem.Allocator, next: *Pub, value: ?std.json.Value, slot: ModelSlot) !void {
    const array = switch (value orelse return) {
        .array => |items| items,
        else => return,
    };
    var used: usize = 0;
    for (array.items) |entry| {
        if (parseModelRow(entry, slot) != null) used += 1;
    }
    if (used == 0) return;
    const models = try a.alloc(core_config.Model, used);
    errdefer a.free(models);
    var official: ?[]bool = null;
    errdefer if (official) |flags| a.free(flags);
    var disabled: ?[]bool = null;
    errdefer if (disabled) |flags| a.free(flags);
    if (slot == .models) {
        official = try a.alloc(bool, used);
        disabled = try a.alloc(bool, used);
    }
    var index: usize = 0;
    for (array.items) |entry| {
        const row = parseModelRow(entry, slot) orelse continue;
        models[index] = row.model;
        if (official) |flags| flags[index] = row.official;
        if (disabled) |flags| flags[index] = row.disabled;
        index += 1;
    }
    switch (slot) {
        .models => {
            next.models = models;
            next.context_official = official.?;
            next.disabled = disabled.?;
        },
        inline .image_models, .suggestion_models => |tag| @field(next, @tagName(tag)) = models,
    }
}

/// Strict public proxy endpoint adoption. A legacy snapshot that omits BOTH
/// new fields keeps `proxy_configured` readable without inventing an endpoint.
/// When a field is present the pair must be complete and truthful: a bare host
/// (no scheme, credentials or path) plus a 1..65535 port, validated against the
/// canonical parser on its bracketed IPv6 form. A configured=false snapshot may
/// only carry null/0. The adopted string stays a window into the retained doc.
fn adoptProxyEndpoint(next: *Pub, address_value: ?std.json.Value, port_value: ?std.json.Value, configured: bool) void {
    if (address_value == null and port_value == null) return;
    const address: ?[]const u8 = switch (address_value orelse .null) {
        .string => |text| text,
        .null => null,
        else => return,
    };
    const number = valueU64(port_value orelse .{ .integer = 0 }) orelse return;
    if (number > std.math.maxInt(u16)) return;
    const port: u16 = @intCast(number);
    if (!configured) return;
    const host = address orelse return;
    if (host.len == 0 or host.len > 253 or port == 0) return;
    // Reusing the strict parser on `host:port` / `[IPv6]:port` rejects schemes,
    // credentials, paths and smuggled second ports without a second grammar.
    var buffer: [core_config.max_proxy_endpoint_bytes + 8]u8 = undefined;
    const text = if (std.mem.findScalar(u8, host, ':') != null)
        std.fmt.bufPrint(&buffer, "[{s}]:{d}", .{ host, port }) catch return
    else
        std.fmt.bufPrint(&buffer, "{s}:{d}", .{ host, port }) catch return;
    const endpoint = (core_config.parseProxyEndpoint(text) catch return) orelse return;
    if (endpoint.port != port or !std.mem.eql(u8, endpoint.address, host)) return;
    next.proxy_address = host;
    next.proxy_port = port;
}

/// Bounded proxy allowlist decode: non-empty name strings only, exact count so
/// the owned array is freed with its own length. Every name stays a window into
/// the retained settings document.
fn parseProxyModels(a: std.mem.Allocator, next: *Pub, value: ?std.json.Value) !void {
    const array = switch (value orelse return) {
        .array => |items| items,
        else => return,
    };
    var used: usize = 0;
    for (array.items) |entry| switch (entry) {
        .string => |name| used += @intFromBool(name.len != 0),
        else => {},
    };
    if (used == 0) return;
    const names = try a.alloc([]const u8, used);
    var index: usize = 0;
    for (array.items) |entry| switch (entry) {
        .string => |name| {
            if (name.len == 0) continue;
            names[index] = name;
            index += 1;
        },
        else => {},
    };
    next.proxy_models = names;
}

fn parseProviders(a: std.mem.Allocator, next: *Pub, value: ?std.json.Value) !void {
    const array = switch (value orelse return) {
        .array => |items| items,
        else => return,
    };
    if (array.items.len == 0) return;
    const providers = try a.alloc(picker_module.Provider, array.items.len);
    var used: usize = 0;
    for (array.items) |entry| {
        const provider: picker_module.Provider = switch (entry) {
            .string => |name| .{ .name = name },
            .object => |object| .{
                .name = switch (object.get("name") orelse continue) {
                    .string => |name| name,
                    else => continue,
                },
                .allow_custom = valueBool(object.get("allow_custom") orelse .{ .bool = false }) orelse false,
            },
            else => continue,
        };
        if (provider.name.len == 0) continue;
        providers[used] = provider;
        used += 1;
    }
    if (used == 0) {
        a.free(providers);
        return;
    }
    next.providers = providers[0..used];
}

// ---------------------------------------------------------------------------
// Entry point used by `daemon/entry.zig`
// ---------------------------------------------------------------------------

// Output is TSV, including when redirected. User-defined paths and titles
// must not introduce extra rows, columns or terminal control sequences.
fn listingCell(out: *std.Io.Writer, value: []const u8) !void {
    const display = @import("../util/display_text.zig");
    var pos: usize = 0;
    while (pos < value.len) {
        const rune = display.decode(value, pos);
        const cp = switch (rune.cp) {
            '\n', '\t' => ' ',
            else => display.displayCodepoint(rune.cp),
        };
        var buf: [4]u8 = undefined;
        const n = try std.unicode.utf8Encode(cp, &buf);
        try out.writeAll(buf[0..n]);
        pos = rune.end;
    }
}

fn writeManagedSession(out: *std.Io.Writer, row: std.json.Value) !void {
    const id = util_json.string(util_json.get(row, "id")) orelse return error.ProtocolError;
    const project = util_json.string(util_json.get(row, "project")) orelse return error.ProtocolError;
    const title = util_json.string(util_json.get(row, "title")) orelse return error.ProtocolError;
    const state = util_json.string(util_json.get(row, "state")) orelse return error.ProtocolError;
    if (id.len != 32 or !ids.valid(id[0..32].*) or !std.fs.path.isAbsolute(project)) return error.ProtocolError;
    const label: []const u8 = switch (std.meta.stringToEnum(protocol.ManagedState, state) orelse return error.ProtocolError) {
        .idle => "idle",
        .running => "running",
        .waiting_approval => "waiting for approval",
        .unknown => "unknown",
    };
    try out.print("{s}\t", .{id});
    try listingCell(out, project);
    try out.print("\t{s}\t", .{label});
    try listingCell(out, if (title.len == 0) "-" else title);
    try out.writeByte('\n');
}

fn listManagedSessions(init: std.process.Init) !u8 {
    // No project, config, terminal, or session host is needed to observe the daemon.
    const client = try Client.init(init.gpa, init.io, init.environ_map, .connect, "/", "/");
    defer client.deinit();
    var buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buf);
    const out = &stdout.interface;
    if (!try client.connectForListing()) {
        try out.writeAll("Daemon is not running.\n");
    } else {
        if (!client.supports_managed_sessions) return error.ManagedSessionsUnsupported;
        var page: u64 = 0;
        var emitted = false;
        while (true) {
            var resp = try client.managedPage(&client.control.?, &page, false, quick_timeout_ms);
            defer resp.deinit();
            const rows = resp.field("sessions").?;
            for (rows.array.items) |row| {
                if (!emitted) try out.writeAll("Session ID\tProject\tState\tTitle\n");
                try writeManagedSession(out, row);
                emitted = true;
            }
            if (page == 0) break;
        }
        if (!emitted) try out.writeAll("No managed sessions.\n");
    }
    try out.flush();
    return 0;
}

pub fn run(init: std.process.Init, options: cli.Options) !u8 {
    if (comptime @import("../platform/capabilities.zig").daemon) {
        if (options.mode == .sessions) return listManagedSessions(init);
    }
    const a = init.gpa;
    const io = init.io;
    const required_owner: ?u32 = switch (options.mode) {
        .foreground => null,
        .ssh_view => if (@import("../platform/capabilities.zig").daemon) options.ssh_owner orelse return error.InvalidArguments else return error.Unsupported,
        else => return error.Unsupported,
    };

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cwd_len = std.Io.Dir.cwd().realPath(io, &buf) catch return error.Unavailable;
    const cwd = buf[0..cwd_len];
    const home = blk: {
        const map = init.environ_map;
        const value = map.get("HOME") orelse break :blk cwd;
        if (value.len == 0 or !std.fs.path.isAbsolute(value)) break :blk cwd;
        break :blk value;
    };
    const client = try Client.init(a, io, init.environ_map, .foreground, cwd, home);
    defer client.deinit();
    // Any startup failure after a worker is published still releases it before
    // `deinit` runs: `deinit` only fails the owner stop, it never cancels a
    // live daemon-owned worker. LIFO keeps this cleanup ahead of `deinit`.
    errdefer {
        if (client.ownsAnyWorker()) client.finishForeground();
    }
    client.auto_refresh = options.auto_refresh_models;
    client.required_daemon_pid = required_owner;

    if (options.continue_latest) {
        try client.continueLatest();
    } else if (@import("../platform/capabilities.zig").daemon and try client.connectAtStartup(null, std.c.getpwuid_r)) {
        // Reuse the authenticated control socket; new sessions stay in cwd.
        client.mode = .connect;
        client.refreshSettings();
        client.rebuild();
    } else {
        const record = client.startOwnedWorker(client.launcher, null) catch |err| {
            return report(io, "thin: could not start the session worker", err);
        };
        client.joinWorker(record.endpoint, record.id, record.project) catch |err| {
            return report(io, "thin: could not attach the session worker", err);
        };
    }

    var cancel = p.Cancellation{};
    var bridge = bridge_module.Bridge.init(a, io, &cancel);
    defer bridge.deinit();

    const owner: cli.WorkerOwner = if (client.worksFromDaemon()) .daemon else .foreground;
    const code = blk: {
        const frontend = try @import("frontend.zig").Frontend.start(client);
        defer frontend.deinit(); // Join before foreground shutdown or Client teardown.
        var connection = frontend.connection();
        connection.home_dir = init.environ_map.get("HOME");
        var peer: [46]u8 = undefined;
        const welcome: ?tui.SshWelcome = if (options.mode == .ssh_view) .{
            .peer = @import("../platform/terminal_remote.zig").peerIp(&peer),
            .project = cwd,
        } else null;
        const result = tui.run(a, io, connection, &bridge, &cancel, owner, welcome);
        break :blk try result;
    };

    if (client.ownsAnyWorker()) {
        // Foreground or a locally restored history: cancel/join/save and stop
        // every worker this frontend owns.
        client.finishForeground();
    } else {
        // Pure view (daemon-owned session): release control only.
        Client.detachFn(@ptrCast(client));
    }
    return code;
}

fn report(io: std.Io, message: []const u8, err: anyerror) anyerror {
    if (err == error.Canceled and @import("../platform/interrupt.zig").signal() != 0) return err;
    var buffer: [512]u8 = undefined;
    const cause = if (err == error.ConfigurationUnavailable or err == error.ProjectNotWritable) session_client.describe(err) else @errorName(err);
    const text = std.fmt.bufPrint(&buffer, "{s}: {s}\n", .{ message, cause }) catch return err;
    writeErr(io, text) catch return err;
    // Remain on the error path: run's errdefer must still stop owned workers.
    return error.SessionWorkerFailureReported;
}

fn writeErr(io: std.Io, bytes: []const u8) !void {
    var buffer: [4096]u8 = undefined;
    var writer = std.Io.File.stderr().writer(io, &buffer);
    try writer.interface.writeAll(bytes);
    try writer.interface.flush();
}

// ---------------------------------------------------------------------------
// Tests: focused, offline, driven by a real AF_UNIX socketpair-style fixture.
// ---------------------------------------------------------------------------

// Preserve the fixtures' blocking sockets; production pairs are nonblocking.
// Connection.init only takes ownership, so raw Darwin pairs need SIGPIPE safety.

// Serve control frames until the client really asks for a snapshot. The
// communication task may interleave its own metadata probe. A real cancel
// marks settings dirty, so exactly one settings refresh precedes recovery.
// Every other op is a failure of this fixture, never something to ignore.

// Serve control frames until the client really sends a cancel. The
// communication task may interleave its own metadata probe.

// Read one watch frame exactly. The receiver keeps reading while a page is
// ACKed, so pages and ACK replies must be identified by content.

// Emit the same two initial pages a real watch sends, including a history row.

// One real written submit frame: its sequential envelope id and receipt nonce.

// A daemon launcher with only a control socket: no worker and no session.

// Parse one request the client actually wrote; the frame buffer is released.

// Assert the client wrote nothing else on this socket.

// Minimal view over a real owner `Connection`: only the fields this wire
// regression needs are overridden, everything else stays the Host's own.

// ---------------------------------------------------------------------------
// Tests: launcher and resume wiring (offline, no worker process is started).
// ---------------------------------------------------------------------------

// Parse one request the client wrote on an explicit connection.

// Assert the peer wrote nothing else.

// A private HOME/runtime/project so the registry and checkpoint helpers can be
// exercised without touching the real user directories.

// Real AF_UNIX listener: a bad hello must receive zero attach frames; every
// later failure is after a real attach and cannot become a cold restore.
