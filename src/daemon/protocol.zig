//! Thin daemon/session wire protocol (latest-only; see `version`).
//!
//! Ordinary requests receive one response. `watch` switches a dedicated
//! read-only connection to an ordered sequence of baseline/update frames.
//! Frames are JSON, framed by
//! `daemon/unix.zig` (4-byte big-endian length, max 64 MiB, 0600 AF_UNIX with
//! kernel SO_PEERCRED). This module owns only parsing, bounds, response
//! assembly and the display-event projection of `core/runtime.Event`.
//!
//! Nothing here serializes credentials, native replay, raw HTTP bodies, file
//! contents or process-local pointers. Text is truncated at UTF-8 boundaries
//! and every collection is capped.

const std = @import("std");
const r = @import("../core/runtime.zig");
const p = @import("../core/protocol.zig");
const Failure = @import("../core/session_failure.zig").Failure;

const preview = @import("../core/tool_preview.zig");
const ids = @import("../app/session_id.zig");
const unix = @import("unix.zig");
const json_bound = @import("../app/json_bound.zig");
const task = @import("../core/task.zig");
const write_preview = @import("../core/write_preview.zig");
const line_stats = @import("../util/line_stats.zig");
const codex_login = @import("../core/codex_login.zig");
const background = @import("../core/background_status.zig");
const subtask = @import("../core/subagent_status.zig");

const WipingAllocator = @import("../core/config.zig").WipingAllocator;

/// v21 adds session Todo snapshots and the owner-only clear_todos command.
/// Peers match exactly: no older-wire compatibility path or automatic restart.
/// A mismatched peer is refused before adoption, display or controller claim.
pub const version: u16 = 21;

/// Older v21 workers ignore unknown fields. A distinct login target makes
/// them reject a workspace credential instead of saving it for public use.
pub const bailian_workspace_login = "bailian-workspace";
pub const jobs_per_page: usize = 64;
/// Same bound as one frame; responses are checked before writeFrame.
pub const max_response = unix.max_frame_len;
pub const Framing = enum(usize) { payload = 0, wire = unix.header_size };
pub const max_name: usize = 1024;
pub const max_events: u16 = 32;
pub const max_previews = 16;

/// Wire error codes. The client maps these to the exact `anyerror` values a
/// frontend renders. v15 already carries an optional `name` beside the code;
/// a closed (code, name) refinement adds no required field or new wire code.
/// Older clients still understand the category; never display peer-supplied text.
pub const ErrorCode = enum {
    bad_request,
    stale_control,
    busy,
    unavailable,
    not_found,
    invalid_input,
    input_too_large,
    queue_full,
    queue_empty,
    unsupported,
    canceled,
    permission_expired,
    no_official_provider,
    metadata_refresh_busy,
    thinking_capabilities_loading,
    thinking_capabilities_unknown,
    no_retry_available,
    transport,
    protocol,
    internal,

    pub fn name(self: ErrorCode) []const u8 {
        return @tagName(self);
    }
};

pub fn errorCode(err: anyerror) ErrorCode {
    return switch (err) {
        error.StaleControl => .stale_control,
        error.Busy, error.ControllerAttached, error.TaskStillRunning, error.AuthVersionConflict, error.AuthStoreBusy => .busy,
        error.Unavailable, error.SessionInUse, error.PeerUidMismatch => .unavailable,
        error.SessionNotFound, error.FileNotFound => .not_found,
        error.InvalidInput, error.InvalidArguments, error.InvalidSessionID, error.InvalidSequence, error.InvalidTitle => .invalid_input,
        // Configuration and selection rejections are caller mistakes, not
        // server faults: an unusable proxy/provider/credential request must
        // never surface as an opaque internal failure.
        error.ProxyNotConfigured, error.UnknownProvider, error.UnknownProxyModel, error.UnknownSuggestionModel, error.ApiKeyNotFound, error.MissingRegistry, error.InvalidDefault => .invalid_input,
        // A malformed proxy endpoint (host/port text, scheme, credentials or an
        // out-of-range port) is a caller mistake, never an owner fault.
        error.InvalidProxyAddress, error.InvalidProxyPort, error.InvalidProxyEndpoint, error.InvalidProxyAuthority => .invalid_input,
        error.InputTooLarge, error.OutOfMemory => .input_too_large,
        error.InboxFull, error.QueueFull => .queue_full,
        error.QueueEmpty, error.RunSealed => .queue_empty,
        error.Unsupported => .unsupported,
        error.Canceled => .canceled,
        error.PermissionExpired, error.InvalidPermission => .permission_expired,
        error.NoOfficialProvider => .no_official_provider,
        error.MetadataRefreshBusy => .metadata_refresh_busy,
        error.ThinkingCapabilitiesLoading => .thinking_capabilities_loading,
        error.ThinkingCapabilitiesUnknown => .thinking_capabilities_unknown,
        error.NoRetryAvailable => .no_retry_available,
        error.ConnectionLost, error.ConnectionClosed, error.Transport, error.StreamPoisoned, error.Timeout => .transport,
        // A model request that never produced a response is a transport-class
        // failure, not an opaque internal fault for the viewing frontend.
        error.ModelRequestFailed => .transport,
        error.ProtocolError, error.TruncatedFrame, error.FrameTooLarge, error.DuplicateField, error.UnknownField, error.SyntaxError, error.UnexpectedEndOfInput, error.BufferUnderrun, error.BadRequest => .protocol,
        else => .internal,
    };
}

pub fn codeFromName(name: []const u8) ErrorCode {
    return std.meta.stringToEnum(ErrorCode, name) orelse .internal;
}

/// Bound for a raw local error name carried beside a wire code. The name is a
/// Zig error identifier, never provider text. Control rejection decoders
/// recognize only closed category/name pairs; other details are ignored.
pub const max_error_name = 64;

/// Identifiers only, so a name can never smuggle prose, quotes or control bytes
/// into a frame the decoder treats as closed.
pub fn errorNameValid(name: []const u8) bool {
    if (name.len == 0 or name.len > max_error_name) return false;
    for (name) |byte| switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '_' => {},
        else => return false,
    };
    return true;
}

/// Closed startup exit-code handshake for an owner-managed worker process.
///
/// A worker that fails before publishing its `hello` has no wire channel yet,
/// so the only truthful carrier is its process exit status. These codes are
/// private to the worker/launcher pair: they never appear on the wire, never
/// change `ErrorCode`, and only ever map back to the fixed names below. An
/// unmapped code (or any other Term shape) stays `null`, so no arbitrary error
/// name or message can leak through a numeric status.
pub const startup_code_first: u8 = 70;
pub const startup_code_last: u8 = 95;

const StartupEntry = struct {
    code: u8,
    err: anyerror,
};

const startup_entries = [_]StartupEntry{
    .{ .code = 70, .err = error.SelectionNotFound },
    .{ .code = 71, .err = error.ResumeNotFound },
    .{ .code = 72, .err = error.InvalidResumeLength },
    .{ .code = 73, .err = error.InvalidJson },
    .{ .code = 74, .err = error.UnsupportedVersion },
    .{ .code = 75, .err = error.ResumeConflict },
    .{ .code = 76, .err = error.ResumeNotClosed },
    .{ .code = 77, .err = error.SessionInUse },
    .{ .code = 78, .err = error.UnsafeResumeFile },
    .{ .code = 79, .err = error.ResumeReadOnly },
    .{ .code = 80, .err = error.ResumeAuthenticationFailed },
    .{ .code = 81, .err = error.ApiKeyNotFound },
    .{ .code = 82, .err = error.SelectionEndpointUnavailable },
    .{ .code = 83, .err = error.AccessDenied },
    .{ .code = 84, .err = error.ReadOnlyFileSystem },
    .{ .code = 85, .err = error.ConfigurationUnavailable },
    .{ .code = 86, .err = error.AuthStoreBusy },
    .{ .code = 87, .err = error.InvalidResumeMagic },
    .{ .code = 88, .err = error.InvalidResumeVersion },
    .{ .code = 89, .err = error.InvalidResumeSelection },
    .{ .code = 90, .err = error.InvalidCheckpoint },
    .{ .code = 91, .err = error.CheckpointUnreadable },
    .{ .code = 92, .err = error.ProjectNotWritable },
};

/// Startup error -> private exit code, or `null` for anything not in the
/// closed startup set (the caller then keeps the ordinary failure path).
pub fn startupExitCode(err: anyerror) ?u8 {
    inline for (startup_entries) |entry| {
        if (err == entry.err) return entry.code;
    }
    return null;
}

/// Private exit code -> startup error, or `null` for unmapped codes.
pub fn startupError(code: u8) ?anyerror {
    if (code < startup_code_first or code > startup_code_last) return null;
    inline for (startup_entries) |entry| {
        if (entry.code == code) return entry.err;
    }
    return null;
}

/// Only an exact, known (wire category, startup name) pair refines a rejection.
pub fn namedStartupError(category: []const u8, name: []const u8) ?anyerror {
    inline for (startup_entries) |entry| {
        if (std.mem.eql(u8, category, errorCode(entry.err).name()) and std.mem.eql(u8, name, @errorName(entry.err))) return entry.err;
    }
    return null;
}

/// A peer can report storage causes, never arbitrary diagnostic or path text.
/// Keep causes local even when an older/newer owner reports an unknown name.
pub fn namedStorageError(name: []const u8) ?anyerror {
    inline for (.{ error.ReadFailed, error.WriteFailed, error.FileNotFound, error.NoSpaceLeft, error.DiskQuota, error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem, error.ResumeReadOnly, error.ResumeConflict, error.FileChanged, error.FileSystemError, error.InputOutput, error.OutOfMemory, error.UnsafeLogDirectory, error.UnsafeLogIgnore, error.UnsafeResumeFile, error.UnsafeToContinue, error.SystemResources, error.LogStoreBusy, error.LogStoreFailed, error.LogNameExhausted, error.LogFlushTimeout, error.LogProducerTimeout, error.LogStopped, error.NotDir, error.IsDir, error.InsecurePermissions, error.IdentityChanged, error.RecordTooLarge, error.SensitiveSelection, error.AuthStoreBusy, error.AuthVersionConflict }) |known| {
        if (std.mem.eql(u8, name, @errorName(known))) return known;
    }
    return null;
}

/// Decode only known local identities, directly from this RPC's validated
/// response. A wrong-category detail cannot override a transport/protocol error.
/// No raw peer bytes or mutable last-error side channel survive this boundary.
pub fn namedControlError(category: []const u8, name: []const u8) ?anyerror {
    if (namedStorageError(name)) |err| if (std.mem.eql(u8, category, errorCode(err).name())) return err;
    inline for (.{
        error.DefaultModelUnavailable,       error.DefaultProviderUnavailable,
        error.UnknownModelContext,           error.UnknownModelProtocol,
        error.UnknownModelOutputCapacity,    error.IncompatibleModelProtocol,
        error.IncompatibleReasoningProtocol, error.UnsupportedAnthropicReasoning,
        error.UnsupportedReasoningEffort,    error.InvalidReasoningEffort,
        error.InvalidReasoningMap,           error.InvalidBudget,
        error.ProviderEndpointMismatch,      error.ProviderNameConflict,
        error.AmbiguousProvider,             error.ConfigurationUnavailable,
        error.ProjectNotWritable,            error.ContextTooLarge,
        error.UnknownSuggestionModel,        error.InvalidTitle,
        error.ResumeNotFound,
    }) |err| {
        if (std.mem.eql(u8, category, errorCode(err).name()) and std.mem.eql(u8, name, @errorName(err))) return err;
    }
    return null;
}

/// Wire names must remain identical to `core/session_failure.Failure` tags.
pub fn failureCode(err: anyerror) []const u8 {
    return switch (err) {
        error.CleanupFailed => "cleanup_failed",
        error.UnsafeToContinue => "unsafe_to_continue",
        error.InsufficientCompaction => "insufficient_compaction",
        error.CompactionImpossible => "compaction_impossible",
        error.InvalidSummary => "invalid_summary",
        error.SummaryFailed => "summary_failed",
        error.SummaryRequestedTool => "summary_requested_tool",
        error.NoCompactionCandidate => "no_compaction_candidate",
        error.Canceled => "canceled",
        error.Transport, error.ConnectionLost, error.ConnectionClosed => "transport",
        error.Timeout => "timeout",
        error.ProtocolError => "protocol",
        error.Rejected => "rejected",
        else => "other",
    };
}

pub const Op = enum {
    hello,
    /// Supervisor-owned control ops; the session host never handles them.
    create,
    list,
    snapshot,
    attach,
    detach,
    events,
    /// Worker-only read-only stream, bound to the live controller's peer PID
    /// and epoch. Never accepted as a mutation/control connection.
    watch,
    ack,
    history,
    background_jobs,
    clear_todos,
    rename,
    submit,
    cancel,
    cancel_clear,
    /// Owner barrier: suspend/resume automatic steering/follow-up claims.
    confirming,
    approve,
    enqueue,
    quick,
    withdraw,
    settings,
    model_select,
    effort,
    cycle_effort,
    login,
    logout,
    preference,
    image_model,
    suggestion_model,
    /// Proxy allowlist mutation: one exact provider/raw model id plus an
    /// explicit enable flag. Never carries an endpoint or a credential.
    proxy_model,
    /// Explicit proxy endpoint mutation: one required `value` string holding a
    /// strict host:port (or [IPv6]:port). An empty value clears the endpoint;
    /// presence of configuration is the only enable state.
    proxy_address,
    refresh_models,
    codex_login,
    poll_metadata,
    close,
    shutdown,
    ping,
    /// Supervisor only. `page` is an exclusive dispatch-sequence cursor, not an offset.
    managed_sessions,
    foreground_activity,
};

pub const ManagedState = enum { running, idle, waiting_approval, unknown };

pub const TaskKind = enum {
    prompt,
    compact,
    command,
    retry,
    review,

    /// `task.Job.kind` is an anonymous enum; name its type once, at the only
    /// place that needs it, instead of duplicating a `Job.Kind` alias.
    pub fn toRuntime(self: TaskKind) @TypeOf(@as(task.Job, undefined).kind) {
        return switch (self) {
            .prompt => .prompt,
            .compact => .compact,
            .command => .command,
            .retry => .retry,
            .review => .review,
        };
    }
};

pub const QueueKind = enum {
    steering,
    follow_up,

    pub fn toInbox(self: QueueKind) @import("../core/inbox.zig").Kind {
        return switch (self) {
            .steering => .steering,
            .follow_up => .follow_up,
        };
    }
};

/// A parsed request. `body` and all its strings are owned by `doc`.
pub const Request = struct {
    id: u64,
    op: Op,
    body: std.json.Value,
    /// Owns every allocation made while parsing; `body` borrows it.
    doc: std.json.Parsed(std.json.Value),

    pub fn deinit(self: *Request) void {
        self.wipeSecrets();
        // Also wipe parser scratch, including obsolete buffers for escaped strings.
        var wiping = WipingAllocator{ .backing = self.doc.arena.child_allocator };
        self.doc.arena.child_allocator = wiping.allocator();
        self.doc.deinit();
        self.* = undefined;
    }

    /// Login keys and browser callbacks are never public projection data.
    /// `parseRequest` uses `.allocate = .alloc_always`, so this slice is an
    /// owned copy rather than a window into the caller's frame; wiping it is
    /// therefore meaningful and never mutates borrowed constants.
    fn wipeSecrets(self: *Request) void {
        const object = switch (self.body) {
            .object => |value| value,
            else => return,
        };
        inline for (.{ "key", "callback" }) |name| {
            if (object.get(name)) |value| switch (value) {
                .string => |secret| std.crypto.secureZero(u8, @constCast(secret)),
                else => {},
            };
        }
    }

    pub fn field(self: *const Request, name: []const u8) ?std.json.Value {
        return switch (self.body) {
            .object => |object| object.get(name),
            else => null,
        };
    }

    pub fn u64Field(self: *const Request, name: []const u8) !u64 {
        const value = self.field(name) orelse return error.BadRequest;
        return valueU64(value);
    }

    pub fn optionalU64(self: *const Request, name: []const u8) !?u64 {
        const value = self.field(name) orelse return null;
        return try valueU64(value);
    }

    pub fn boolField(self: *const Request, name: []const u8, default: bool) !bool {
        const value = self.field(name) orelse return default;
        return switch (value) {
            .bool => |b| b,
            else => error.BadRequest,
        };
    }

    /// Required strict boolean. A missing field is a bad request instead of a
    /// caller default, so an enable/disable decision is always explicit.
    pub fn requiredBool(self: *const Request, name: []const u8) !bool {
        const value = self.field(name) orelse return error.BadRequest;
        return switch (value) {
            .bool => |b| b,
            else => error.BadRequest,
        };
    }

    /// Required bounded, valid UTF-8 string without NUL.
    pub fn stringField(self: *const Request, name: []const u8, max: ?usize) ![]const u8 {
        const raw = self.optionalString(name) orelse return error.BadRequest;
        if (max) |limit| if (raw.len > limit) return error.InputTooLarge;
        if (std.mem.findScalar(u8, raw, 0) != null or !std.unicode.utf8ValidateSlice(raw)) return error.BadRequest;
        return raw;
    }

    pub fn optionalString(self: *const Request, name: []const u8) ?[]const u8 {
        const value = self.field(name) orelse return null;
        return switch (value) {
            .string => |s| s,
            .null => null,
            else => null,
        };
    }

    pub fn stringEnum(self: *const Request, comptime T: type, name: []const u8) !T {
        const raw = try self.stringField(name, max_name);
        return std.meta.stringToEnum(T, raw) orelse error.BadRequest;
    }

    /// The parsed document's arena; borrows nothing from the caller's stack.
    pub fn arenaalloc(self: *Request) std.mem.Allocator {
        return self.doc.arena.allocator();
    }
};

fn valueU64(value: std.json.Value) !u64 {
    return numberU64(value);
}

/// All incoming frames use the same grammar, ownership and duplicate-key policy.
/// Request parsing supplies a wiping allocator even for malformed credentials.
pub fn parseFrameObject(a: std.mem.Allocator, bytes: []const u8) !std.json.Parsed(std.json.Value) {
    if (bytes.len == 0 or bytes.len > unix.max_frame_len or !std.unicode.utf8ValidateSlice(bytes)) return error.BadRequest;
    json_bound.validate(a, bytes) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.BadRequest;
    return parseScannedFrame(a, bytes);
}

/// Requires a complete UTF-8 and syntax scan through end_of_document. The
/// receiver does this while routing watch pages. Unscanned input must go
/// through parseFrameObject. Duplicate fields are still rejected here.
pub fn parseScannedFrame(a: std.mem.Allocator, bytes: []const u8) !std.json.Parsed(std.json.Value) {
    const doc = std.json.parseFromSlice(std.json.Value, a, bytes, .{
        .allocate = .alloc_always,
        .duplicate_field_behavior = .@"error",
    }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.BadRequest;
    errdefer doc.deinit();
    if (doc.value != .object) return error.BadRequest;
    return doc;
}

/// Reject malformed envelopes before dispatch.
pub fn parseRequest(a: std.mem.Allocator, bytes: []const u8) !Request {
    var wiping = WipingAllocator{ .backing = a };
    var doc = try parseFrameObject(wiping.allocator(), bytes);
    errdefer doc.deinit();
    const object = doc.value.object;
    if (object.count() > 32 or try requireU64(object, "v") != version) return error.BadRequest;
    const id = try requireU64(object, "id");
    if (id == 0) return error.BadRequest;
    const op = try requireEnum(Op, object, "op");

    // Do not retain a pointer to this stack wrapper; deinit rebinds it.
    doc.arena.child_allocator = a;
    return .{ .id = id, .op = op, .body = doc.value, .doc = doc };
}

/// Accept only a non-negative JSON integer token. `std.json` may report a legal
/// u64 (above i64.max) as `number_string`; reject JSON strings, floats,
/// signs, fractions and exponents so ids stay exact and unambiguous.
fn numberU64(value: std.json.Value) !u64 {
    return switch (value) {
        .integer => |i| if (i >= 0) @intCast(i) else error.BadRequest,
        .number_string => |text| blk: {
            if (text.len == 0 or text.len > 20) return error.BadRequest;
            for (text) |byte| if (byte < '0' or byte > '9') return error.BadRequest;
            break :blk std.fmt.parseInt(u64, text, 10) catch error.BadRequest;
        },
        else => error.BadRequest,
    };
}

// ---------------------------------------------------------------------------
// JSON string escaping and bounded text
// ---------------------------------------------------------------------------

fn appendString(buf: *std.ArrayList(u8), a: std.mem.Allocator, bytes: []const u8) !void {
    try buf.append(a, '"');
    // ASCII keys and deltas need no separate Unicode pass.
    var valid: ?bool = null;
    var start: usize = 0;
    var i: usize = 0;
    while (i < bytes.len) : (i += 1) {
        const byte = bytes[i];
        var tmp: [6]u8 = undefined;
        const escape: []const u8 = switch (byte) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            0...8, 11, 12, 14...31 => std.fmt.bufPrint(&tmp, "\\u{x:0>4}", .{byte}) catch unreachable,
            0x80...0xff => blk: {
                if (valid == null) valid = std.unicode.utf8ValidateSlice(bytes[i..]);
                if (valid.?) continue;
                const rune = @import("../util/display_text.zig").decode(bytes, i);
                if (rune.end == i + 1) break :blk "\\ufffd";
                i = rune.end - 1;
                continue;
            },
            else => continue,
        };
        try buf.appendSlice(a, bytes[start..i]);
        try buf.appendSlice(a, escape);
        start = i + 1;
    }
    try buf.appendSlice(a, bytes[start..]);
    try buf.append(a, '"');
}

fn appendInt(buf: *std.ArrayList(u8), a: std.mem.Allocator, value: anytype) !void {
    var tmp: [32]u8 = undefined;
    const text = std.fmt.bufPrint(&tmp, "{d}", .{value}) catch return error.OutOfMemory;
    try buf.appendSlice(a, text);
}

// ---------------------------------------------------------------------------
// Response assembly
// ---------------------------------------------------------------------------

pub const Raw = struct { json: []const u8 };

/// Closing any child always leaves a value in its parent. Only the current
/// container needs a separator flag, irrespective of nesting depth.
pub const Out = struct {
    a: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,
    depth: usize = 0,
    needs_comma: bool = false,

    pub fn init(a: std.mem.Allocator) Out {
        return .{ .a = a };
    }

    pub fn deinit(self: *Out) void {
        self.buf.deinit(self.a);
        self.* = undefined;
    }

    pub fn initOk(a: std.mem.Allocator, id: u64) !Out {
        var out = init(a);
        errdefer out.deinit();
        try out.ok(id);
        return out;
    }

    pub fn ok(self: *Out, id: u64) !void {
        try self.buf.appendSlice(self.a, "{\"v\":");
        try appendInt(&self.buf, self.a, version);
        try self.buf.appendSlice(self.a, ",\"id\":");
        try appendInt(&self.buf, self.a, id);
        try self.buf.appendSlice(self.a, ",\"ok\":true");
        self.needs_comma = true;
    }

    pub fn fail(self: *Out, id: u64, code: ErrorCode) !void {
        return self.failNamed(id, code, "");
    }

    /// Same rejection plus an optional local identifier. The receiver may
    /// refine the class only on an exact known pair; it never prints this text.
    pub fn failNamed(self: *Out, id: u64, code: ErrorCode, name: []const u8) !void {
        try self.buf.appendSlice(self.a, "{\"v\":");
        try appendInt(&self.buf, self.a, version);
        try self.buf.appendSlice(self.a, ",\"id\":");
        try appendInt(&self.buf, self.a, id);
        try self.buf.appendSlice(self.a, ",\"ok\":false,\"err\":\"");
        try self.buf.appendSlice(self.a, code.name());
        // Like `ok`, the root object stays open so callers can keep appending
        // fields; only `finish` closes it. Closing here produced a frame with a
        // trailing stray brace once the caller finished normally.
        try self.buf.append(self.a, '"');
        if (errorNameValid(name)) {
            try self.buf.appendSlice(self.a, ",\"name\":\"");
            try self.buf.appendSlice(self.a, name);
            try self.buf.append(self.a, '"');
        }
        self.needs_comma = true;
    }

    fn separate(self: *Out) !void {
        if (self.needs_comma) try self.buf.append(self.a, ',');
        self.needs_comma = true;
    }

    pub fn key(self: *Out, name: []const u8) !void {
        if (self.needs_comma) try self.buf.append(self.a, ',');
        try appendString(&self.buf, self.a, name);
        self.needs_comma = true;
        try self.buf.append(self.a, ':');
    }

    pub fn value(self: *Out, v: anytype) !void {
        const T = @TypeOf(v);
        if (T == Raw) return self.buf.appendSlice(self.a, v.json);
        switch (@typeInfo(T)) {
            .optional => {
                if (v) |inner| return self.value(inner);
                return self.buf.appendSlice(self.a, "null");
            },
            .bool => return self.buf.appendSlice(self.a, if (v) "true" else "false"),
            .int => |int| {
                if (int.signedness == .signed and v < 0) {
                    try self.buf.append(self.a, '-');
                    return appendInt(&self.buf, self.a, -v);
                }
                return appendInt(&self.buf, self.a, v);
            },
            .comptime_int => return appendInt(&self.buf, self.a, v),
            .@"enum" => return self.value(@tagName(v)),
            .array => |array| {
                if (array.child != u8) @compileError("unsupported protocol array type: " ++ @typeName(T));
                return appendString(&self.buf, self.a, &v);
            },
            .pointer => |ptr| {
                if (ptr.child == u8) return appendString(&self.buf, self.a, v);
                switch (@typeInfo(ptr.child)) {
                    .array => |array| {
                        if (array.child != u8) @compileError("unsupported protocol pointer type: " ++ @typeName(T));
                        return appendString(&self.buf, self.a, v);
                    },
                    else => @compileError("unsupported protocol pointer type: " ++ @typeName(T)),
                }
            },
            else => @compileError("unsupported protocol value type: " ++ @typeName(T)),
        }
    }

    pub fn field(self: *Out, name: []const u8, v: anytype) !void {
        try self.key(name);
        try self.value(v);
    }

    pub fn beginObject(self: *Out, name: []const u8) !void {
        try self.key(name);
        try self.beginObjectRaw();
    }

    fn openContainer(self: *Out, delimiter: u8) !void {
        try self.buf.append(self.a, delimiter);
        self.depth += 1;
        self.needs_comma = false;
    }

    fn closeContainer(self: *Out, delimiter: u8) !void {
        if (self.depth == 0) return error.BadRequest;
        try self.buf.append(self.a, delimiter);
        self.depth -= 1;
        self.needs_comma = true;
    }

    pub fn beginObjectRaw(self: *Out) !void {
        try self.openContainer('{');
    }

    pub fn endObject(self: *Out) !void {
        try self.closeContainer('}');
    }

    pub fn beginArray(self: *Out, name: []const u8) !void {
        try self.key(name);
        try self.openContainer('[');
    }

    pub fn endArray(self: *Out) !void {
        try self.closeContainer(']');
    }

    /// Append one scalar-encoded value as an array element. `value` writes raw
    /// bytes and never separates, which is what an object field needs after
    /// `key`; inside an array the separator is still required.
    pub fn arrayValue(self: *Out, v: anytype) !void {
        try self.separate();
        try self.value(v);
    }

    /// Start an object that is an array element, so consecutive elements are
    /// comma-separated. `beginObjectRaw` alone assumes the caller separated.
    pub fn beginObjectElement(self: *Out) !void {
        try self.separate();
        try self.beginObjectRaw();
    }

    /// Append one already-encoded JSON value as an array element.
    pub fn element(self: *Out, json: []const u8) !void {
        try self.separate();
        try self.buf.appendSlice(self.a, json);
    }

    const summary_hint = ",\"hide_replay_summary\":true";

    pub fn summaryHintSize(hide_summary: bool) usize {
        return if (hide_summary) summary_hint.len else 0;
    }

    /// Extend the page copy only. The stored event and its live delivery
    /// retain the original statistics. The budget excludes the separator.
    pub fn historyElement(self: *Out, json: []const u8, seq: ?u64, hide_summary: bool, limit: ?usize) !bool {
        if (json.len < 2 or json[json.len - 1] != '}') return error.BadRequest;
        const prefix = json[0 .. json.len - 1];
        var digits: [32]u8 = undefined;
        const suffix = if (seq) |position| std.fmt.bufPrint(&digits, ",\"seq\":{d}}}", .{position}) catch unreachable else "}";
        const len = prefix.len + summaryHintSize(hide_summary) + suffix.len;
        if (limit) |max| if (len > max -| self.buf.items.len) return false;
        try self.buf.ensureUnusedCapacity(self.a, len + @as(usize, @intFromBool(self.needs_comma)));
        try self.separate();
        self.buf.appendSliceAssumeCapacity(prefix);
        if (hide_summary) self.buf.appendSliceAssumeCapacity(summary_hint);
        self.buf.appendSliceAssumeCapacity(suffix);
        return true;
    }

    pub fn stringElement(self: *Out, text: []const u8) !void {
        try self.separate();
        try appendString(&self.buf, self.a, text);
    }

    /// Finish the frame. Rejects unbalanced builders and oversized responses.
    pub fn finish(self: *Out) ![]u8 {
        return self.finishPrefixed(.payload);
    }

    pub fn finishPrefixed(self: *Out, framing: Framing) ![]u8 {
        const prefix = @backingInt(framing);
        if (self.depth != 0 or prefix > self.buf.items.len) return error.BadRequest;
        try self.buf.append(self.a, '}');
        if (self.buf.items.len - prefix > max_response) {
            // Leave the buffer owned by the caller's `defer out.deinit()`; freeing
            // it here would double free on top of the poisoning `self.* = undefined`.
            return error.InputTooLarge;
        }
        return self.buf.toOwnedSlice(self.a);
    }
};

// ---------------------------------------------------------------------------
// Display events
// ---------------------------------------------------------------------------

/// Optional per-frame display metadata. A host attaches it so a remote client
/// can attribute an event without guessing: `epoch` is the controller epoch the
/// event belongs to, `truncated` reports presenter-side clipping and
/// `canonical_complete` is false when a canonical block list was bounded.
pub const EventMeta = struct {
    /// Live owner call number or cold replay ordinal; on user rows, the
    /// task's current watermark. Zero on a view means unadmitted.
    tool_ordinal: ?u64 = null,
    epoch: u64 = 0,
    truncated: bool = false,
    canonical_complete: bool = true,
};

fn validId(value: *const background.Id) bool {
    if (value.len > value.bytes.len) return false;
    const normalized = background.Id.from(value.slice());
    return std.mem.eql(u8, normalized.slice(), value.slice());
}

fn validCommand(value: *const background.Command) bool {
    if (value.len > value.bytes.len) return false;
    const normalized = background.Command.from(value.slice());
    return std.mem.eql(u8, normalized.slice(), value.slice());
}

fn encodeCaption(out: *Out, name: []const u8, maybe: ?background.Caption) !void {
    const value = maybe orelse return out.field(name, @as(?u8, null));
    if (value.id) |id| if (!validId(&id)) return error.BadRequest;
    if (value.command) |command| if (!validCommand(&command)) return error.BadRequest;
    try out.beginObject(name);
    try out.field("action", @tagName(value.action));
    if (value.id) |id| try out.field("id", id.slice()) else try out.field("id", @as(?u8, null));
    if (value.command) |command| try out.field("command", command.slice()) else try out.field("command", @as(?u8, null));
    try out.endObject();
}

pub fn encodeJobFields(out: *Out, job: background.Job) !void {
    if (job.id.len == 0 or !validId(&job.id) or !validCommand(&job.command)) return error.BadRequest;
    try out.field("id", job.id.slice());
    try out.field("command", job.command.slice());
    try out.field("started_ms", job.started_ms);
}

pub fn decodeJob(value: std.json.Value) !background.Job {
    if (value != .object or value.object.count() != 3) return error.BadRequest;
    const obj = value.object;
    const id = try decodeId(try requireText(obj, "id"));
    if (id.len == 0) return error.BadRequest;
    return .{ .id = id, .command = try decodeCommand(try requireText(obj, "command")), .started_ms = try requireU64(obj, "started_ms") };
}

fn encodeBackgroundTerminal(out: *Out, value: background.Terminal) !void {
    if (!validId(&value.id) or !validCommand(&value.command)) return error.BadRequest;
    try out.field("id", value.id.slice());
    try out.field("command", value.command.slice());
    try out.field("result", @tagName(value.result));
    try out.field("duration_ms", value.duration_ms);
    try out.field("exit_code", value.exit_code);
    try out.field("signal", value.signal);
    try out.field("failure", if (value.failure) |failure| @as(?[]const u8, @tagName(failure)) else null);
}

fn encodeField(out: *Out, name: []const u8, value: ?preview.Field) !void {
    const field = value orelse {
        try out.field(name, @as(?[]const u8, null));
        return;
    };
    try out.beginObject(name);
    try out.field("text", field.text);
    try out.field("trunc", field.truncated);
    try out.endObject();
}

/// Display identity: `generation` names one real attempt, `index` one call.
fn encodeDisplayKey(out: *Out, name: []const u8, key: ?p.ToolDisplayKey) !void {
    const value = key orelse {
        try out.field(name, @as(?[]const u8, null));
        return;
    };
    try out.beginObject(name);
    try out.field("gen", value.generation);
    try out.field("idx", value.index);
    try out.endObject();
}

fn encodeProgress(out: *Out, name: []const u8, value: ?write_preview.Progress) !void {
    const progress = value orelse {
        try out.field(name, @as(?[]const u8, null));
        return;
    };
    try out.beginObject(name);
    try out.field("added", progress.added);
    try out.field("deleted", progress.deleted);
    try out.endObject();
}

/// Optional display observations share the existing options map. Older
/// readers can still decode the file statistics and ignore the new fields.
fn encodeToolOptions(out: *Out, value: ?line_stats.File, progress: ?p.StageProgress, observation: ?*const r.Execution) !void {
    const ran = if (observation) |v| !v.denied and !v.canceled and !v.cleanup_failed else false;
    const success = ran and !observation.?.is_error;
    const test_passed = if (ran) observation.?.test_passed else null;
    const count = if (success) observation.?.search_count else null;
    const edit = if (success) observation.?.edit_preview else null;
    if (value == null and progress == null and test_passed == null and count == null and edit == null)
        return out.field("opts", @as(?[]const u8, null));
    try out.beginObject("opts");
    if (test_passed) |passed| try out.field("test_passed", passed);
    if (count) |n| try out.field("search_count", n);
    if (edit) |*pair| {
        try out.beginObject("edit");
        try out.field("before", pair.before.slice());
        try out.field("after", pair.after.slice());
        try out.endObject();
    }
    if (value) |stats| {
        try out.field("read", stats.read);
        try out.field("partial", stats.partial);
        if (stats.changes) |changes| {
            try out.beginObject("changes");
            try out.field("modified", changes.modified);
            try out.field("added", changes.added);
            try out.field("removed", changes.removed);
            try out.endObject();
        } else try out.field("changes", @as(?[]const u8, null));
    }
    try encodeStage(out, progress);
    try out.endObject();
}

/// Encode one runtime event as a standalone JSON object, appending to `buf`.
/// Only display-safe fields cross the wire; ids/keys are display association
/// only and never transport authority. No `permission.interrupt` pointer, no
/// native replay and no raw provider configuration is ever serialized.
fn appendEventWith(buf: *std.ArrayList(u8), a: std.mem.Allocator, event: r.Event, meta: ?EventMeta) !void {
    var out = Out{ .a = a, .buf = buf.* };
    // The builder appends into the caller's list; publish it on every exit.
    defer buf.* = out.buf;
    var truncated = if (meta) |value| value.truncated else false;
    const complete = if (meta) |value| value.canonical_complete else true;
    try out.beginObjectRaw();
    switch (event) {
        .state => |phase| {
            try out.field("t", "state");
            try out.field("phase", phase);
        },
        .context_snapshot => |snapshot| {
            try out.field("t", "ctx");
            try out.field("tokens", snapshot.tokens);
            try out.field("limit", snapshot.limit);
            try out.field("known", snapshot.known);
            try out.field("est", snapshot.estimated);
        },
        .text, .reasoning => |bytes| {
            // Only the fixed keys and tag are literals. Always escape the
            // streamed content and append metadata through the common path.
            const prefix = if (event == .text) "\"t\":\"text\",\"v\":" else "\"t\":\"reasoning\",\"v\":";
            try out.buf.appendSlice(a, prefix);
            try out.value(bytes);
            out.needs_comma = true;
        },
        .assistant_committed => |blocks| {
            try out.field("t", "assistant");
            try out.beginArray("blocks");
            var n: usize = 0;
            while (n < blocks.len) : (n += 1) {
                const block = blocks[n];
                var element = Out{ .a = a, .buf = std.ArrayList(u8).empty };
                defer element.deinit();
                try element.beginObjectRaw();
                switch (block) {
                    .text => |text| {
                        try element.field("k", "text");
                        try element.field("v", text);
                    },
                    .reasoning => |text| {
                        try element.field("k", "reasoning");
                        try element.field("v", text);
                    },
                    .tool_call => |call| {
                        try element.field("k", "tool_call");
                        try element.field("id", call.id);
                        try element.field("name", call.name);
                        try element.field("args", call.arguments);
                        try element.field("item", call.item_id);
                    },
                    .tool_result => |result| {
                        try element.field("k", "tool_result");
                        try element.field("id", result.call_id);
                        try element.field("v", if (result.denied) "" else result.text);
                        if (result.denied) try element.field("denied", true);
                        try element.field("is_error", result.is_error);
                        try element.field("canceled", result.canceled);
                        try element.field("trunc", result.truncated);
                    },
                }
                try element.endObject();
                try out.element(element.buf.items);
            }
            try out.endArray();
        },
        .user_committed => |value| {
            try out.field("t", "user");
            try out.field("id", value.id);
            try out.field("v", value.text);
        },
        .permission_cleared => |id| {
            try out.field("t", "permission_cleared");
            try out.field("id", id);
        },
        .tool_preview => |value| {
            try out.field("t", "preview");
            try out.field("i", value.index);
            try out.field("args", value.arguments);
            try out.field("write", value.write_file);
            try out.field("bytes", value.argument_bytes);
        },
        .tool_views => |value| {
            try out.field("t", "tool_views");
            try out.field("gen", value.generation);
            try out.field("phase", value.phase);
        },
        .tool_view => |view| {
            try out.field("t", "tool_view");
            try out.field("name", view.name);
            try out.field("gen", view.key.generation);
            try out.field("idx", view.key.index);
            try out.field("ready", view.ready);
            try out.beginObject("fields");
            try encodeField(&out, "path", view.fields.path);
            try encodeField(&out, "command", view.fields.command);
            try encodeField(&out, "action", view.fields.action);
            try encodeField(&out, "topic", view.fields.topic);
            try out.endObject();
            try encodeCaption(&out, "display", view.display);
            if (view.agent) |agent| {
                if (!validCommand(&agent)) return error.BadRequest;
                try out.field("agent", agent.slice());
            }
            try encodeProgress(&out, "wprog", view.write_progress);
        },
        .permission => |value| {
            try out.field("t", "permission");
            try out.field("id", value.id);
            try out.field("name", value.tool_name);
            try out.field("desc", value.description);
        },
        .batch_progress => |value| {
            if (value.id == 0 or value.index >= value.total or value.total > p.BatchProgress.max_commands) return error.BadRequest;
            const caption = @import("../util/batch_display.zig").caption(value.command);
            truncated = truncated or caption.clipped;
            try out.field("t", "batch_progress");
            try out.field("id", value.id);
            try out.field("index", value.index);
            try out.field("total", value.total);
            try out.field("command", caption.command.slice());
            try out.field("phase", value.phase);
            try out.field("started_ms", value.started_ms);
            try out.field("duration_ms", value.duration_ms);
            try out.field("exit_code", value.exit_code);
            try out.field("signal", value.signal);
        },
        .tool_started => |value| {
            try out.field("t", "tool_started");
            try out.field("id", value.id);
            try out.field("name", value.name);
            try out.field("ms", value.started_ms);
            if (value.progress != null) try encodeToolOptions(&out, null, value.progress, null);
            try encodeDisplayKey(&out, "key", value.display_key);
        },
        .tool_result => |value| {
            try out.field("t", "tool_result");
            try out.field("id", value.id);
            try out.field("name", value.name);
            try out.field("v", if (value.result.denied) "" else value.result.text);
            if (value.result.denied) try out.field("denied", true);
            try out.field("is_error", value.result.is_error);
            try out.field("canceled", value.result.canceled);
            try out.field("trunc", value.result.truncated);
            try out.field("cleanup", value.result.cleanup_failed);
            try out.field("ms", value.result.duration_ms);
            try encodeDisplayKey(&out, "key", value.display_key);
            try encodeCaption(&out, "display", value.result.display);
            if (value.result.agent) |agent| try encodeAgentCaption(&out, agent);
            try encodeToolOptions(&out, value.result.file_stats, value.result.progress, if (value.local) null else &value.result);
            if (value.local) try out.field("local", true);
        },
        .usage => |value| {
            try out.field("t", "usage");
            try out.field("purpose", value.purpose);
            try out.field("protocol", value.protocol);
            try out.beginObject("value");
            try appendUsage(&out, value.value);
            try out.endObject();
        },
        .retry_progress => |retry| {
            try out.field("t", "retry_progress");
            try out.field("ordinal", retry.ordinal);
            try out.field("delay_ms", retry.delay_ms);
        },
        .fallback => |protocol| {
            try out.field("t", "fallback");
            try out.field("protocol", protocol);
        },
        .compacted => |value| {
            try out.field("t", "compacted");
            try out.field("before", value.before);
            try out.field("after", value.after);
        },
        .compaction_failed => |failure| {
            try out.field("t", "compaction_failed");
            try out.field("code", failureCode(failure.err));
            const name = if (failure.name.len != 0) failure.name else @errorName(failure.err);
            if (errorNameValid(name)) try out.field("name", name);
        },
        .compaction_skipped => |value| {
            try out.field("t", "compaction_skipped");
            try out.field("reason", @tagName(value.reason));
        },
        .background_completed => |terminal| {
            try out.field("t", "background_completed");
            try encodeBackgroundTerminal(&out, terminal);
        },
        .finished => |terminal| {
            try out.field("t", "finished");
            if (terminal.archived_summary) try out.field("archived_summary", true);
            if (terminal.hide_replay_summary) try out.field("hide_replay_summary", true);
            try out.field("status", terminal.status);
            try out.field("failure", if (terminal.detail) |detail| failureCode(detail) else "other");
            try out.field("model_failure", terminal.model_failure);
            // Older clients interpret retry_available as proof of non-delivery.
            if (terminal.retry_available) {
                if (terminal.connection_lost or terminal.archived_summary)
                    try out.field("continue_available", true)
                else if (terminal.model_failure == .protocol)
                    try out.field("regenerate_available", true)
                else
                    try out.field("retry_available", true);
            }
            if (terminal.connection_lost) try out.field("connection_lost", true);
            try out.field("http", terminal.http_status);
            try out.field("duration_ms", terminal.duration_ms);
            try out.field("tool_calls", terminal.tool_calls);
            try out.field("files_edited", terminal.files_edited);
            if (terminal.file_ops.reads != 0) try out.field("file_reads", terminal.file_ops.reads);
            if (terminal.file_ops.edits != 0) try out.field("file_edits", terminal.file_ops.edits);
            try out.field("turn_commands", terminal.metrics.commands);
            try out.field("turn_tokens", terminal.metrics.tokens);
            if (terminal.metrics.tests_passed != 0) try out.field("test_runs_passed", terminal.metrics.tests_passed);
            if (terminal.metrics.tests_failed != 0) try out.field("test_runs_failed", terminal.metrics.tests_failed);
            if (terminal.metrics.changes) |changes| {
                try out.field("lines_added", changes.added);
                try out.field("lines_removed", changes.removed);
                try out.field("lines_modified", changes.modified);
            }
            const failure_text = terminal.failureText();
            // A local pre-send rejection has no provider prose; send its raw name
            // so the row shows the real cause instead of a placeholder class.
            if (failure_text.len != 0)
                try out.field("failure_message", failure_text)
            else if (terminal.detail) |detail|
                try out.field("failure_message", @errorName(detail));
            try out.beginObject("usage");
            try out.field("normal_calls", terminal.usage.normal_calls);
            try out.field("summary_calls", terminal.usage.summary_calls);
            try out.beginObject("normal");
            try appendUsage(&out, terminal.usage.normal);
            try out.endObject();
            try out.beginObject("summary");
            try appendUsage(&out, terminal.usage.summary);
            try out.endObject();
            try out.endObject();
            if (terminal.context_snapshot) |snapshot| {
                try out.beginObject("ctx");
                try out.field("tokens", snapshot.tokens);
                try out.field("limit", snapshot.limit);
                try out.field("known", snapshot.known);
                try out.field("est", snapshot.estimated);
                try out.endObject();
            } else try out.field("ctx", @as(?[]const u8, null));
        },
    }
    if (meta) |value| {
        try out.field("epoch", value.epoch);
        if (value.tool_ordinal) |n| try out.field("tool_ordinal", n);
    }
    // Display metadata uses collision-free names: `trunc` is a real
    // tool_result field and must keep its own meaning.
    if (truncated) try out.field("disp_trunc", true);
    if (!complete) try out.field("canon_complete", false);
    try out.endObject();
}

fn appendUsage(out: *Out, usage: p.Usage) !void {
    try out.field("input", usage.input_tokens);
    try out.field("output", usage.output_tokens);
    try out.field("cached", usage.cached_input_tokens);
    try out.field("cache_write", usage.cache_write_tokens);
    try out.field("reasoning", usage.reasoning_tokens);
    try out.field("total", usage.total_tokens);
}

/// Encode one event into a fresh, owned buffer (the display ring stores these).
pub fn encodeEvent(a: std.mem.Allocator, event: r.Event) ![]u8 {
    return encodeEventWith(a, event, null);
}

/// Encode one event together with its display metadata markers.
pub fn encodeEventMeta(a: std.mem.Allocator, event: r.Event, meta: EventMeta) ![]u8 {
    return encodeEventWith(a, event, meta);
}

fn encodeEventWith(a: std.mem.Allocator, event: r.Event, meta: ?EventMeta) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(a);
    try appendEventWith(&buf, a, event, meta);
    return buf.toOwnedSlice(a);
}

// ---------------------------------------------------------------------------
// Snapshot encoding
// ---------------------------------------------------------------------------

pub const QueuePreview = struct {
    id: u64 = 0,
    kind: QueueKind = .steering,
    text: []const u8 = "",
};

pub const Snapshot = struct {
    session: ids.Id,
    label: ?[]const u8 = null,
    project: []const u8,
    owner: enum { foreground, daemon },
    busy: bool = false,
    phase: ?r.State = null,
    task: u64 = 0,
    task_kind: TaskKind = .prompt,
    epoch: u64 = 0,
    attached: bool = false,
    pending_permission: ?u64 = null,
    queue_revision: u64 = 0,
    steering: u32 = 0,
    follow_up: u32 = 0,
    newest_id: ?u64 = null,
    newest_bytes: u64 = 0,
    previews: []const QueuePreview = &.{},
    context: ?r.ContextSnapshot = null,
    model: []const u8 = "",
    provider: ?[]const u8 = null,
    codex_login: codex_login.View = .{},
    background: background.View = .{},
    tasks: subtask.View = .{},
    todos: todo.List = .{},
    suggestion: @import("../core/suggestion.zig").View = .{},
    metadata_refresh: @import("../core/metadata_refresh.zig").Event = .{},
    recall: @import("../core/memory_recall.zig").Report = .{},
    usage_totals: @import("../core/session_usage.zig").Totals = .{},
    quota: @import("../core/quota.zig").View = .{},
    quota_binding: u64 = 0,
    log_error: ?anyerror = null,
    checkpoint_error: ?anyerror = null,
    title_error: ?anyerror = null,
    read_only: bool = false,
    truncated: bool = false,
    /// Startup-visible user prompts, independent of the display-history window.
    /// Bounded by the host; the frontend uses this once to seed input recall.
    input_history: []const []const u8 = &.{},
};

pub fn encodeSnapshot(out: *Out, snapshot: Snapshot) !void {
    try out.beginObject("snapshot");
    var id_buf: [32]u8 = undefined;
    @memcpy(&id_buf, &snapshot.session);
    try out.field("session", id_buf[0..]);
    try out.field("label", snapshot.label);
    try out.field("project", snapshot.project);
    try out.field("owner", @tagName(snapshot.owner));
    try out.field("busy", snapshot.busy);
    try out.field("phase", snapshot.phase);
    try out.field("task", snapshot.task);
    try out.field("task_kind", @tagName(snapshot.task_kind));
    try out.field("epoch", snapshot.epoch);
    try out.field("attached", snapshot.attached);
    try out.field("pending", snapshot.pending_permission);
    try out.field("queue_revision", snapshot.queue_revision);
    try out.field("steering", snapshot.steering);
    try out.field("follow_up", snapshot.follow_up);
    try out.field("newest_id", snapshot.newest_id);
    try out.field("newest_bytes", snapshot.newest_bytes);
    try out.beginArray("previews");
    for (snapshot.previews[0..@min(snapshot.previews.len, max_previews)]) |item| {
        try out.beginObjectElement();
        try out.field("id", item.id);
        try out.field("kind", @tagName(item.kind));
        try out.field("text", item.text);
        try out.endObject();
    }
    try out.endArray();
    if (snapshot.context) |context| {
        try out.beginObject("ctx");
        try out.field("tokens", context.tokens);
        try out.field("limit", context.limit);
        try out.field("known", context.known);
        try out.field("est", context.estimated);
        try out.endObject();
    } else try out.field("ctx", @as(?u8, null));
    try out.field("model", snapshot.model);
    try out.field("provider", snapshot.provider);
    try out.beginObject("codex_login");
    try out.field("generation", snapshot.codex_login.generation);
    try out.field("status", @tagName(snapshot.codex_login.status));
    if (snapshot.codex_login.url_len > snapshot.codex_login.url.len) return error.BadRequest;
    const url = snapshot.codex_login.authorizationUrl();
    if (url.len != 0 and (snapshot.codex_login.status != .pending or !codex_login.validAuthorizationUrl(url))) return error.BadRequest;
    try out.field("url", url);
    try out.field("failure", if (snapshot.codex_login.failure) |failure| @as(?[]const u8, @tagName(failure)) else null);
    try out.endObject();
    try out.field("quota_binding", snapshot.quota_binding);
    try encodeUsageView(out, snapshot.usage_totals, snapshot.quota);
    if (snapshot.log_error) |err| try out.field("journal_error", @errorName(err));
    if (snapshot.checkpoint_error) |err| try out.field("checkpoint_error", @errorName(err));
    if (snapshot.title_error) |err| try out.field("title_error", @errorName(err));
    try encodeBackgroundView(out, snapshot.background);
    try encodeTaskView(out, snapshot.tasks);
    if (snapshot.todos.len != 0) {
        try out.beginArray("todos");
        for (snapshot.todos.rows[0..snapshot.todos.len]) |*row| {
            try out.beginObjectElement();
            try out.field("content", row.text());
            try out.field("status", row.status);
            try out.endObject();
        }
        try out.endArray();
    }
    try encodeMetadataRefresh(out, snapshot.metadata_refresh);
    const recall = &snapshot.recall;
    if (recall.generation != 0) {
        try out.beginObject("memory_recall");
        try out.field("generation", recall.generation);
        try out.field("tokens", recall.tokens);
        try out.field("elapsed_ms", recall.elapsed_ms);
        try out.field("unavailable", recall.unavailable);
        try out.field("topics", recall.topics());
        try out.endObject();
    }
    const hint = snapshot.suggestion;
    if ((hint.status == .ready) != (hint.text.len != 0) or (hint.present() and hint.generation == 0)) return error.BadRequest;
    // Older clients require exactly three fields in the suggestion object.
    if (hint.diagnostic) |reason| {
        if (hint.status != .idle) return error.BadRequest;
        try out.field("suggestion_diagnostic", @tagName(reason));
    }
    if (hint.text.len > hint.text.bytes.len or (hint.status == .ready and @import("../core/suggestion.zig").Text.from(hint.text.slice()).len == 0)) return error.BadRequest;
    try out.beginObject("suggestion");
    try out.field("generation", hint.generation);
    try out.field("status", @tagName(hint.status));
    try out.field("text", hint.text.slice());
    try out.endObject();
    try out.field("read_only", snapshot.read_only);
    try out.field("truncated", snapshot.truncated);
    try out.beginArray("input_history");
    for (snapshot.input_history) |text| try out.stringElement(text);
    try out.endArray();
    try out.endObject();
}

pub fn encodeMetadataRefresh(out: *Out, refresh: @import("../core/metadata_refresh.zig").Event) !void {
    if (refresh.generation == 0) return out.field("metadata_refresh", @as(?u64, null));
    if (!refresh.valid()) return error.BadRequest;
    try out.beginObject("metadata_refresh");
    try out.field("generation", refresh.generation);
    try out.field("revision", refresh.revision);
    try out.field("origin", @tagName(refresh.origin));
    try out.field("phase", @tagName(refresh.phase));
    try out.field("result", @tagName(refresh.result));
    try out.endObject();
}

fn encodeUsageView(out: *Out, usage: @import("../core/session_usage.zig").Totals, quota: @import("../core/quota.zig").View) !void {
    try out.beginObject("usage_totals");
    inline for (.{ "input", "output", "total", "incomplete" }) |name| try out.field(name, @field(usage, name));
    try out.endObject();
    try out.beginObject("quota");
    try out.field("provider", if (quota.provider) |id| @as(?[]const u8, id.slug()) else null);
    inline for (.{ "status", "available", "updated_unix", "stale" }) |name| try out.field(name, @field(quota, name));
    inline for (.{ "cny", "usd" }) |name| {
        const amount = @field(quota, name);
        try out.field(name, if (amount) |v| @as(?[]const u8, v.text()) else null);
    }
    inline for (.{ "primary", "secondary", "monthly" }) |name| {
        if (@field(quota, name)) |w| {
            try out.beginObject(name);
            inline for (.{ "used_percent", "duration_seconds", "reset_unix" }) |key| try out.field(key, @field(w, key));
            try out.endObject();
        } else try out.field(name, @as(?u8, null));
    }
    try out.endObject();
}

fn encodeAgentCaption(out: *Out, value: subtask.Caption) !void {
    try out.beginObject("agent");
    inline for (.{ "title", "detail", "model" }) |key| {
        const label = &@field(value, key);
        if (!validCommand(label)) return error.BadRequest;
        try out.field(key, label.slice());
    }
    try out.endObject();
}

fn decodeAgentCaption(obj: std.json.ObjectMap) !?subtask.Caption {
    const value = obj.get("agent") orelse return null;
    if (value != .object or value.object.count() != 3) return error.BadRequest;
    return .{
        .title = try decodeCommand(try requireText(value.object, "title")),
        .detail = try decodeCommand(try requireText(value.object, "detail")),
        .model = try decodeCommand(try requireText(value.object, "model")),
    };
}

fn encodeTaskRows(out: *Out, rows: []const subtask.Row, archive: bool) !void {
    try out.beginArray(if (archive) "archive" else "rows");
    var previous: u64 = 0;
    for (rows) |*row| {
        if (archive and (row.phase == .running or row.phase == .stopping)) return error.BadRequest;
        if (row.id == 0 or (!archive and row.id <= previous) or !validCommand(&row.name) or !validCommand(&row.detail)) return error.BadRequest;
        if (row.tool_started_ms != null and row.phase != .running) return error.BadRequest;
        try out.beginObjectElement();
        try out.field("id", row.id);
        try out.field("name", row.name.slice());
        try out.field("phase", @tagName(row.phase));
        try out.field("detail", row.detail.slice());
        if (row.waiting_for_model) {
            if (row.phase != .running or row.tool_started_ms != null) return error.BadRequest;
            try out.field("waiting_for_model", true);
        }
        try out.field("unread", row.unread);
        try out.field("started_ms", row.started_ms);
        try out.field("tool_started_ms", row.tool_started_ms);
        try out.field("duration_ms", row.duration_ms);
        const activity = &row.activity;
        if (activity.count > subtask.recent_limit or (activity.thinking and (archive or row.phase != .running))) return error.BadRequest;
        try out.beginObject("activity");
        inline for (.{ "task", "model", "live" }) |key| {
            const label = &@field(activity, key);
            if (!validCommand(label)) return error.BadRequest;
            try out.field(key, label.slice());
        }
        try out.field("thinking", activity.thinking);
        try out.field("omitted", activity.omitted);
        try out.field("automatic", activity.automatic);
        try out.beginArray("recent");
        for (activity.recent[0..activity.count]) |*note| {
            if (!validCommand(&note.text) or note.text.len == 0) return error.BadRequest;
            try out.beginObjectElement();
            try out.field("kind", @tagName(note.kind));
            try out.field("text", note.text.slice());
            try out.endObject();
        }
        try out.endArray();
        try out.endObject();
        try out.endObject();
        previous = row.id;
        if (out.buf.items.len > max_response) return error.InputTooLarge;
    }
    try out.endArray();
}

fn taskRowShape(value: std.json.Value) bool {
    return value == .object and value.object.count() == 8 + @as(usize, @intFromBool(value.object.contains("activity"))) +
        @as(usize, @intFromBool(value.object.contains("waiting_for_model")));
}

fn decodeTaskActivity(value: std.json.Value, phase: subtask.Phase) !subtask.Activity {
    if (value != .object or value.object.count() != 7) return error.BadRequest;
    const obj = value.object;
    var activity: subtask.Activity = .{};
    inline for (.{ "task", "model", "live" }) |key| @field(activity, key) = try decodeCommand(try requireText(obj, key));
    activity.thinking = try requireBool(obj, "thinking");
    if (activity.thinking and phase != .running) return error.BadRequest;
    activity.omitted = try requireBool(obj, "omitted");
    activity.automatic = try requireBool(obj, "automatic");
    const entries = (try requireArray(obj, "recent")).items;
    if (entries.len > subtask.recent_limit) return error.BadRequest;
    for (entries) |entry| {
        if (entry != .object or entry.object.count() != 2) return error.BadRequest;
        const note = try decodeCommand(try requireText(entry.object, "text"));
        if (note.len == 0) return error.BadRequest;
        activity.push(try requireEnum(subtask.Note.Kind, entry.object, "kind"), note);
    }
    return activity;
}

pub fn decodeTaskRow(value: std.json.Value) !subtask.Row {
    if (!taskRowShape(value)) return error.BadRequest;
    const obj = value.object;
    const id = try requireU64(obj, "id");
    if (id == 0) return error.BadRequest;
    const phase = try requireEnum(subtask.Phase, obj, "phase");
    const tool_start = try nullableUint(u64, obj, "tool_started_ms");
    if (tool_start != null and phase != .running) return error.BadRequest;
    const waiting = try optionalBool(obj, "waiting_for_model") orelse false;
    if (waiting and (phase != .running or tool_start != null)) return error.BadRequest;
    return .{
        .id = id,
        .name = try decodeCommand(try requireText(obj, "name")),
        .phase = phase,
        .detail = try decodeCommand(try requireText(obj, "detail")),
        .activity = if (obj.get("activity")) |v| try decodeTaskActivity(v, phase) else .{},
        .unread = std.math.cast(usize, try requireU64(obj, "unread")) orelse return error.BadRequest,
        .started_ms = try nullableUint(u64, obj, "started_ms"),
        .waiting_for_model = waiting,
        .tool_started_ms = tool_start,
        .duration_ms = try nullableUint(u64, obj, "duration_ms"),
    };
}

pub fn encodeTaskView(out: *Out, view: subtask.View) !void {
    try out.beginObject("tasks");
    try out.field("revision", view.revision);
    try encodeTaskRows(out, view.rows, false);
    if (view.archive.len > subtask.archive_limit) return error.BadRequest;
    if (view.archive.len > 0) try encodeTaskRows(out, view.archive, true);
    try out.endObject();
}

const todo = @import("../core/todo.zig");

pub fn decodeTodos(field: ?std.json.Value) !todo.List {
    const value = field orelse return .{};
    if (value != .array or value.array.items.len > todo.max_items) return error.ProtocolError;
    var items: todo.Items = undefined;
    for (value.array.items, 0..) |item, i| {
        if (item != .object or item.object.count() != 2) return error.ProtocolError;
        const status = requireText(item.object, "status") catch return error.ProtocolError;
        items[i] = .{
            .content = requireText(item.object, "content") catch return error.ProtocolError,
            .status = std.meta.stringToEnum(todo.Status, status) orelse return error.ProtocolError,
        };
    }
    return todo.List.from(items[0..value.array.items.len]) catch return error.ProtocolError;
}

pub fn decodeTaskView(a: std.mem.Allocator, value: std.json.Value) !subtask.View {
    if (value != .object) return error.BadRequest;
    const obj = value.object;
    if (obj.count() != 2 + @as(usize, @intFromBool(obj.contains("archive")))) return error.BadRequest;
    const revision = try requireU64(obj, "revision");
    const rows = try decodeTaskRows(a, (try requireArray(obj, "rows")).items, false);
    errdefer a.free(rows);
    const archive = if (obj.contains("archive")) try decodeTaskRows(a, (try requireArray(obj, "archive")).items, true) else &.{};
    return .{ .revision = revision, .rows = rows, .archive = archive };
}

fn decodeTaskRows(a: std.mem.Allocator, entries: []const std.json.Value, archive: bool) ![]const subtask.Row {
    if (entries.len == 0) return &.{};
    if (archive and entries.len > subtask.archive_limit) return error.BadRequest;
    // Validate the first row fully and check the shape of the rest before
    // sizing an allocation of large, self-contained activity records.
    const first = try decodeTaskRow(entries[0]);
    for (entries[1..]) |entry| if (!taskRowShape(entry)) return error.BadRequest;
    const rows = try a.alloc(subtask.Row, entries.len);
    errdefer a.free(rows);
    var previous: u64 = 0;
    for (entries, rows, 0..) |entry, *row, i| {
        row.* = if (i == 0) first else try decodeTaskRow(entry);
        if (archive) {
            if (row.phase == .running or row.phase == .stopping) return error.BadRequest;
            for (rows[0..i]) |*prev| if (prev.id == row.id) return error.BadRequest;
        } else if (row.id <= previous) return error.BadRequest;
        previous = row.id;
    }
    return rows;
}

pub fn encodeBackgroundView(out: *Out, view: background.View) !void {
    try out.beginObject("background");
    try out.field("active_count", view.active_count);
    if ((view.active_count == 0) != (view.latest == null)) return error.BadRequest;
    if (view.latest) |job| {
        try out.beginObject("latest");
        try encodeJobFields(out, job);
        try out.endObject();
    } else try out.field("latest", @as(?u8, null));
    if (view.rows().len != @min(view.active_count, background.max_preview_rows)) return error.BadRequest;
    try out.beginArray("rows");
    for (view.rows()) |row| {
        try out.beginObjectElement();
        try encodeJobFields(out, row);
        try out.endObject();
    }
    try out.endArray();
    try out.endObject();
}

// ---------------------------------------------------------------------------
// Client-side decoding helpers
// ---------------------------------------------------------------------------

pub const DecodedEvent = struct {
    tool_ordinal: ?u64 = null,
    epoch: u64 = 0,
    event: r.Event,
    display_truncated: bool = false,
    canonical_complete: bool = true,
    /// Event payload slices and blocks borrow the document arena. Callers must
    /// deep-copy through `ui/session_client.ownEvent` before releasing it.
    doc: std.json.Parsed(std.json.Value),

    pub fn deinit(self: *DecodedEvent) void {
        self.doc.deinit();
        self.* = undefined;
    }
};

// Strict field readers. Missing required fields, wrong JSON types, quoted
// numbers, floats and exponents are rejected instead of defaulting to zero.

fn requireValue(object: std.json.ObjectMap, name: []const u8) !std.json.Value {
    return object.get(name) orelse error.BadRequest;
}

fn requireObject(object: std.json.ObjectMap, name: []const u8) !std.json.ObjectMap {
    return switch (try requireValue(object, name)) {
        .object => |value| value,
        else => error.BadRequest,
    };
}

fn optionalObject(object: std.json.ObjectMap, name: []const u8) !?std.json.ObjectMap {
    const value = object.get(name) orelse return null;
    return switch (value) {
        .null => null,
        .object => |inner| inner,
        else => error.BadRequest,
    };
}

fn requireArray(object: std.json.ObjectMap, name: []const u8) !std.json.Array {
    return switch (try requireValue(object, name)) {
        .array => |value| value,
        else => error.BadRequest,
    };
}

fn requireText(object: std.json.ObjectMap, name: []const u8) ![]const u8 {
    return switch (try requireValue(object, name)) {
        .string => |value| value,
        else => error.BadRequest,
    };
}

fn optionalText(object: std.json.ObjectMap, name: []const u8) !?[]const u8 {
    const value = object.get(name) orelse return null;
    return switch (value) {
        .null => null,
        .string => |inner| inner,
        else => error.BadRequest,
    };
}

fn optionalBool(object: std.json.ObjectMap, name: []const u8) !?bool {
    const value = object.get(name) orelse return null;
    return switch (value) {
        .null => null,
        .bool => |inner| inner,
        else => error.BadRequest,
    };
}

fn requireBool(object: std.json.ObjectMap, name: []const u8) !bool {
    return (try optionalBool(object, name)) orelse error.BadRequest;
}

/// Absent or `null` is unknown; a present value must be an exact integer.
fn optionalU64(object: std.json.ObjectMap, name: []const u8) !?u64 {
    const value = object.get(name) orelse return null;
    return switch (value) {
        .null => null,
        else => try numberU64(value),
    };
}

fn requireU64(object: std.json.ObjectMap, name: []const u8) !u64 {
    return numberU64(try requireValue(object, name));
}

/// Required wire field; JSON null is distinct from an omitted or invalid field.
fn nullableUint(comptime T: type, object: std.json.ObjectMap, name: []const u8) !?T {
    const value = try requireValue(object, name);
    if (value == .null) return null;
    return std.math.cast(T, try numberU64(value)) orelse error.BadRequest;
}

fn requireU32(object: std.json.ObjectMap, name: []const u8) !u32 {
    return std.math.cast(u32, try requireU64(object, name)) orelse error.BadRequest;
}

fn requireIndex(object: std.json.ObjectMap, name: []const u8) !usize {
    return std.math.cast(usize, try requireU64(object, name)) orelse error.BadRequest;
}

fn requireEnum(comptime T: type, object: std.json.ObjectMap, name: []const u8) !T {
    return std.meta.stringToEnum(T, try requireText(object, name)) orelse error.BadRequest;
}

/// Unknown optional tag names stay forward-compatible instead of failing a
/// whole display frame; required tags above are strict.
fn optionalEnum(comptime T: type, object: std.json.ObjectMap, name: []const u8) !?T {
    const text = (try optionalText(object, name)) orelse return null;
    return std.meta.stringToEnum(T, text);
}

const ToolViewsPhase = @FieldType(@FieldType(r.Event, "tool_views"), "phase");

fn decodeField(object: std.json.ObjectMap, name: []const u8) !?preview.Field {
    const inner = (try optionalObject(object, name)) orelse return null;
    return .{
        .text = try requireText(inner, "text"),
        .truncated = try optionalBool(inner, "trunc") orelse false,
    };
}

fn decodeFields(object: std.json.ObjectMap, name: []const u8) !preview.Snapshot {
    const inner = (try optionalObject(object, name)) orelse return .{};
    return .{
        .path = try decodeField(inner, "path"),
        .command = try decodeField(inner, "command"),
        .action = try decodeField(inner, "action"),
        .topic = try decodeField(inner, "topic"),
    };
}

fn decodeDisplayKey(object: std.json.ObjectMap, name: []const u8) !?p.ToolDisplayKey {
    const inner = (try optionalObject(object, name)) orelse return null;
    return .{
        .generation = try requireU64(inner, "gen"),
        .index = try requireIndex(inner, "idx"),
    };
}

fn decodeProgress(object: std.json.ObjectMap, name: []const u8) !?write_preview.Progress {
    const inner = (try optionalObject(object, name)) orelse return null;
    return .{
        .added = try optionalU64(inner, "added"),
        .deleted = try optionalU64(inner, "deleted"),
    };
}

fn encodeStage(out: *Out, stage: ?p.StageProgress) !void {
    const report = stage orelse return;
    try out.beginObject("progress");
    inline for (@typeInfo(p.StageProgress).@"struct".field_names) |name| {
        try out.field(name, @field(report, name));
    }
    try out.endObject();
}

fn decodeStage(object: std.json.ObjectMap) !?p.StageProgress {
    const options = try optionalObject(object, "opts") orelse return null;
    const inner = try optionalObject(options, "progress") orelse return null;
    const fields = @typeInfo(p.StageProgress).@"struct";
    if (inner.count() != fields.field_names.len) return error.BadRequest;
    var report: p.StageProgress = undefined;
    inline for (fields.field_names, fields.field_types) |name, T| {
        @field(report, name) = if (T == bool) try requireBool(inner, name) else std.math.cast(T, try requireU64(inner, name)) orelse return error.BadRequest;
    }
    return report;
}

fn decodeFileStats(object: std.json.ObjectMap, name: []const u8) !?line_stats.File {
    const inner = (try optionalObject(object, name)) orelse return null;
    if (!inner.contains("read") and !inner.contains("partial") and !inner.contains("changes")) return null;
    const changes: ?line_stats.Changes = if (try optionalObject(inner, "changes")) |value| .{
        .modified = try requireU64(value, "modified"),
        .added = try requireU64(value, "added"),
        .removed = try requireU64(value, "removed"),
    } else null;
    return .{
        .read = try optionalU64(inner, "read"),
        .partial = try optionalBool(inner, "partial") orelse false,
        .changes = changes,
    };
}

fn decodeUsage(object: std.json.ObjectMap) !p.Usage {
    return .{
        .input_tokens = try optionalU64(object, "input"),
        .output_tokens = try optionalU64(object, "output"),
        .cached_input_tokens = try optionalU64(object, "cached"),
        .cache_write_tokens = try optionalU64(object, "cache_write"),
        .reasoning_tokens = try optionalU64(object, "reasoning"),
        .total_tokens = try optionalU64(object, "total"),
    };
}

fn decodeBlock(value: std.json.Value) !p.Block {
    const object = switch (value) {
        .object => |inner| inner,
        else => return error.BadRequest,
    };
    const kind = try requireText(object, "k");
    if (std.mem.eql(u8, kind, "text")) return .{ .text = try requireText(object, "v") };
    if (std.mem.eql(u8, kind, "reasoning")) return .{ .reasoning = try requireText(object, "v") };
    if (std.mem.eql(u8, kind, "tool_call")) {
        return .{ .tool_call = .{
            .id = try requireText(object, "id"),
            .name = try requireText(object, "name"),
            .arguments = try requireText(object, "args"),
            .item_id = try optionalText(object, "item"),
        } };
    }
    if (std.mem.eql(u8, kind, "tool_result")) {
        return .{ .tool_result = .{
            .call_id = try requireText(object, "id"),
            .text = try requireText(object, "v"),
            .denied = try optionalBool(object, "denied") orelse false,
            .is_error = try optionalBool(object, "is_error") orelse false,
            .canceled = try optionalBool(object, "canceled") orelse false,
            .truncated = try optionalBool(object, "trunc") orelse false,
        } };
    }
    return error.BadRequest;
}

fn decodeId(text: []const u8) !background.Id {
    if (text.len > 64 or !std.unicode.utf8ValidateSlice(text)) return error.BadRequest;
    const id = background.Id.from(text);
    if (!std.mem.eql(u8, id.slice(), text)) return error.BadRequest;
    return id;
}

fn decodeCommand(text: []const u8) !background.Command {
    if (text.len > 512 or !std.unicode.utf8ValidateSlice(text)) return error.BadRequest;
    const command = background.Command.from(text);
    if (!std.mem.eql(u8, command.slice(), text)) return error.BadRequest;
    return command;
}

fn checkToolEventFields(object: std.json.ObjectMap, allowed: []const []const u8) !void {
    var keys = object.iterator();
    while (keys.next()) |entry| {
        var known = false;
        for (allowed) |key| {
            if (std.mem.eql(u8, entry.key_ptr.*, key)) {
                known = true;
                break;
            }
        }
        if (!known) return error.BadRequest;
    }
    if (object.contains("seq")) _ = try requireU64(object, "seq");
}

fn decodeCaption(object: std.json.ObjectMap) !?background.Caption {
    const inner = switch (try requireValue(object, "display")) {
        .null => return null,
        .object => |v| v,
        else => return error.BadRequest,
    };
    if (inner.count() != 3) return error.BadRequest;
    const id: ?background.Id = switch (try requireValue(inner, "id")) {
        .null => null,
        .string => |s| try decodeId(s),
        else => return error.BadRequest,
    };
    const command: ?background.Command = switch (try requireValue(inner, "command")) {
        .null => null,
        .string => |s| try decodeCommand(s),
        else => return error.BadRequest,
    };
    return .{ .action = try requireEnum(background.Action, inner, "action"), .id = id, .command = command };
}

fn decodeBackgroundTerminal(object: std.json.ObjectMap) !background.Terminal {
    var keys = object.iterator();
    while (keys.next()) |entry| {
        var known = false;
        for ([_][]const u8{ "t", "id", "command", "result", "duration_ms", "exit_code", "signal", "failure", "epoch", "seq", "disp_trunc", "canon_complete" }) |key| {
            if (std.mem.eql(u8, entry.key_ptr.*, key)) {
                known = true;
                break;
            }
        }
        if (!known) return error.BadRequest;
    }
    if (object.contains("epoch")) _ = try requireU64(object, "epoch");
    if (object.contains("seq")) _ = try requireU64(object, "seq");
    if (object.contains("disp_trunc")) _ = try requireBool(object, "disp_trunc");
    if (object.contains("canon_complete")) _ = try requireBool(object, "canon_complete");
    const exit_code: ?u8 = switch (try requireValue(object, "exit_code")) {
        .null => null,
        else => |v| std.math.cast(u8, try numberU64(v)) orelse return error.BadRequest,
    };
    const signal: ?u32 = switch (try requireValue(object, "signal")) {
        .null => null,
        else => |v| std.math.cast(u32, try numberU64(v)) orelse return error.BadRequest,
    };
    const failure: ?background.Failure = switch (try requireValue(object, "failure")) {
        .null => null,
        .string => |s| std.meta.stringToEnum(background.Failure, s) orelse return error.BadRequest,
        else => return error.BadRequest,
    };
    return .{ .id = try decodeId(try requireText(object, "id")), .command = try decodeCommand(try requireText(object, "command")), .result = try requireEnum(background.Result, object, "result"), .duration_ms = try requireU64(object, "duration_ms"), .exit_code = exit_code, .signal = signal, .failure = failure };
}

/// Decode one encoded event into a borrowed `r.Event` plus the document that
/// owns every slice. Blocks are allocated from the document arena, so text and
/// blocks share one lifetime and an error path frees all of them. The client
/// deep-copies this through `ui/session_client.ownEvent` before display.
pub fn decodeEvent(a: std.mem.Allocator, json: []const u8) !DecodedEvent {
    const doc = try parseFrameObject(a, json);
    errdefer doc.deinit();
    return decodeEventObject(doc.value.object, doc.arena.allocator(), doc);
}

/// Decode an already-parsed watch page entry without stringify/reparse. The
/// returned event may borrow text from `value`; the client deep-copies it
/// through `ui/session_client.ownEvent` before the page is released.
pub fn decodeEventValue(a: std.mem.Allocator, value: std.json.Value) !DecodedEvent {
    const object = switch (value) {
        .object => |fields| fields,
        else => return error.BadRequest,
    };
    var arena = try a.create(std.heap.ArenaAllocator);
    arena.* = .init(a);
    errdefer {
        arena.deinit();
        a.destroy(arena);
    }
    const doc = std.json.Parsed(std.json.Value){ .arena = arena, .value = value };
    return decodeEventObject(object, arena.allocator(), doc);
}

fn decodeEventObject(object: std.json.ObjectMap, arena: std.mem.Allocator, doc: std.json.Parsed(std.json.Value)) !DecodedEvent {
    const display_truncated = try optionalBool(object, "disp_trunc") orelse false;
    const canonical_complete = try optionalBool(object, "canon_complete") orelse true;
    const epoch = try optionalU64(object, "epoch") orelse 0;

    const kind = try requireText(object, "t");
    var event: r.Event = undefined;
    if (std.mem.eql(u8, kind, "state")) {
        event = .{ .state = try requireEnum(r.State, object, "phase") };
    } else if (std.mem.eql(u8, kind, "ctx")) {
        event = .{ .context_snapshot = .{
            .tokens = try requireU64(object, "tokens"),
            .limit = try requireU64(object, "limit"),
            .known = try optionalBool(object, "known") orelse true,
            .estimated = try optionalU64(object, "est") orelse 0,
        } };
    } else if (std.mem.eql(u8, kind, "text")) {
        event = .{ .text = try requireText(object, "v") };
    } else if (std.mem.eql(u8, kind, "reasoning")) {
        event = .{ .reasoning = try requireText(object, "v") };
    } else if (std.mem.eql(u8, kind, "user")) {
        event = .{ .user_committed = .{
            .id = try requireU64(object, "id"),
            .text = try requireText(object, "v"),
        } };
    } else if (std.mem.eql(u8, kind, "permission")) {
        // `interrupt` is a process-local Inbox pointer and never crosses the wire.
        event = .{ .permission = .{
            .id = try requireU64(object, "id"),
            .tool_name = try requireText(object, "name"),
            .description = try requireText(object, "desc"),
        } };
    } else if (std.mem.eql(u8, kind, "permission_cleared")) {
        event = .{ .permission_cleared = try requireU64(object, "id") };
    } else if (std.mem.eql(u8, kind, "preview")) {
        const argument_bytes = if (try optionalU64(object, "bytes")) |value|
            std.math.cast(usize, value) orelse return error.BadRequest
        else
            null;
        event = .{ .tool_preview = .{
            .index = try requireIndex(object, "i"),
            .arguments = try requireText(object, "args"),
            .write_file = try optionalBool(object, "write") orelse false,
            .argument_bytes = argument_bytes,
        } };
    } else if (std.mem.eql(u8, kind, "tool_views")) {
        event = .{ .tool_views = .{
            .generation = try requireU64(object, "gen"),
            .phase = try requireEnum(ToolViewsPhase, object, "phase"),
        } };
    } else if (std.mem.eql(u8, kind, "tool_view")) {
        try checkToolEventFields(object, &.{ "t", "gen", "idx", "name", "fields", "display", "agent", "wprog", "ready", "tool_ordinal", "epoch", "seq", "disp_trunc", "canon_complete" });
        event = .{ .tool_view = .{
            .key = .{
                .generation = try requireU64(object, "gen"),
                .index = try requireIndex(object, "idx"),
            },
            .name = try requireText(object, "name"),
            .fields = try decodeFields(object, "fields"),
            .agent = if (try optionalText(object, "agent")) |label| try decodeCommand(label) else null,
            .display = try decodeCaption(object),
            .write_progress = try decodeProgress(object, "wprog"),
            .ready = try optionalBool(object, "ready") orelse false,
        } };
    } else if (std.mem.eql(u8, kind, "batch_progress")) {
        try checkToolEventFields(object, &.{ "t", "id", "index", "total", "command", "phase", "started_ms", "duration_ms", "exit_code", "signal", "epoch", "seq", "disp_trunc", "canon_complete" });
        const id = try requireU64(object, "id");
        const index = try requireU64(object, "index");
        const total = try requireU64(object, "total");
        if (id == 0 or index >= total or total > p.BatchProgress.max_commands) return error.BadRequest;
        const command = try requireText(object, "command");
        const safe = @import("../util/batch_display.zig").caption(command);
        if (safe.clipped or command.len == 0 or !std.mem.eql(u8, command, safe.command.slice())) return error.BadRequest;
        event = .{ .batch_progress = .{
            .id = id,
            .index = @intCast(index),
            .total = @intCast(total),
            .command = command,
            .phase = try requireEnum(p.BatchProgress.Phase, object, "phase"),
            .started_ms = try nullableUint(u64, object, "started_ms"),
            .duration_ms = try nullableUint(u64, object, "duration_ms"),
            .exit_code = try nullableUint(u8, object, "exit_code"),
            .signal = try nullableUint(u32, object, "signal"),
        } };
    } else if (std.mem.eql(u8, kind, "tool_started")) {
        event = .{ .tool_started = .{
            .id = try requireU64(object, "id"),
            .name = try requireText(object, "name"),
            .started_ms = try optionalU64(object, "ms"),
            .progress = try decodeStage(object),
            .display_key = try decodeDisplayKey(object, "key"),
        } };
    } else if (std.mem.eql(u8, kind, "tool_result")) {
        try checkToolEventFields(object, &.{ "t", "id", "name", "key", "v", "is_error", "denied", "canceled", "trunc", "cleanup", "display", "agent", "opts", "ms", "local", "tool_ordinal", "epoch", "seq", "disp_trunc", "canon_complete" });
        const options = try optionalObject(object, "opts");
        const edit = if (options) |opts| try optionalObject(opts, "edit") else null;
        event = .{ .tool_result = .{
            .id = try requireU64(object, "id"),
            .name = try requireText(object, "name"),
            .display_key = try decodeDisplayKey(object, "key"),
            .result = .{
                .text = try requireText(object, "v"),
                .denied = try optionalBool(object, "denied") orelse false,
                .is_error = try optionalBool(object, "is_error") orelse false,
                .canceled = try optionalBool(object, "canceled") orelse false,
                .truncated = try optionalBool(object, "trunc") orelse false,
                .cleanup_failed = try optionalBool(object, "cleanup") orelse false,
                .display = try decodeCaption(object),
                .agent = try decodeAgentCaption(object),
                .file_stats = try decodeFileStats(object, "opts"),
                .test_passed = if (options) |opts| try optionalBool(opts, "test_passed") else null,
                .search_count = if (options) |opts| try optionalU64(opts, "search_count") else null,
                .edit_preview = if (edit) |pair| @import("../util/tool_observations.zig").Edit.init(
                    try requireText(pair, "before"),
                    try requireText(pair, "after"),
                ) orelse return error.BadRequest else null,
                .progress = try decodeStage(object),
                .duration_ms = try optionalU64(object, "ms"),
            },
            .local = try optionalBool(object, "local") orelse false,
        } };
    } else if (std.mem.eql(u8, kind, "usage")) {
        event = .{ .usage = .{
            .purpose = try requireEnum(p.Purpose, object, "purpose"),
            .protocol = try requireEnum(p.Protocol, object, "protocol"),
            .value = try decodeUsage(try requireObject(object, "value")),
        } };
    } else if (std.mem.eql(u8, kind, "retry_progress")) {
        const ordinal = try requireU64(object, "ordinal");
        if (ordinal == 0 or ordinal > p.RetryProgress.max_retries) return error.BadRequest;
        event = .{ .retry_progress = .{ .ordinal = @intCast(ordinal), .delay_ms = try requireU32(object, "delay_ms") } };
    } else if (std.mem.eql(u8, kind, "fallback")) {
        event = .{ .fallback = try requireEnum(p.Protocol, object, "protocol") };
    } else if (std.mem.eql(u8, kind, "compacted")) {
        event = .{ .compacted = .{
            .before = try requireIndex(object, "before"),
            .after = try requireIndex(object, "after"),
        } };
    } else if (std.mem.eql(u8, kind, "compaction_failed")) {
        const failure = failureFromName(try requireText(object, "code"));
        const name = try optionalText(object, "name") orelse "";
        event = .{ .compaction_failed = .{
            .err = Failure.toError(failure) orelse error.RemoteFailure,
            .name = if (errorNameValid(name)) name else "",
        } };
    } else if (std.mem.eql(u8, kind, "compaction_skipped")) {
        event = .{ .compaction_skipped = .{ .reason = try requireEnum(r.CompactionSkipReason, object, "reason") } };
    } else if (std.mem.eql(u8, kind, "assistant")) {
        const array = try requireArray(object, "blocks");
        const count = array.items.len;
        // Arena-owned: same lifetime as the decoded text, freed by `doc.deinit`.
        const blocks = try arena.alloc(p.Block, count);
        for (array.items[0..count], 0..) |item, i| blocks[i] = try decodeBlock(item);
        event = .{ .assistant_committed = blocks };
    } else if (std.mem.eql(u8, kind, "background_completed")) {
        event = .{ .background_completed = try decodeBackgroundTerminal(object) };
    } else if (std.mem.eql(u8, kind, "finished")) {
        event = .{ .finished = try decodeTerminalChecked(object) };
    } else return error.BadRequest;

    const ordinal = try optionalU64(object, "tool_ordinal");
    if (ordinal) |n| switch (event) {
        .tool_view, .user_committed => {},
        .tool_started, .tool_result => if (n == 0) return error.BadRequest,
        else => return error.BadRequest,
    };
    return .{
        .tool_ordinal = ordinal,
        .epoch = epoch,
        .event = event,
        .display_truncated = display_truncated,
        .canonical_complete = canonical_complete,
        .doc = doc,
    };
}

fn failureFromName(name: []const u8) Failure {
    return std.meta.stringToEnum(Failure, name) orelse .other;
}

/// Strict terminal decoding: required status/usage/counts are validated so a
/// truncated frame cannot fabricate zero usage or a successful status.
fn decodeTerminalChecked(object: std.json.ObjectMap) !r.Terminal {
    const status = try requireEnum(r.Status, object, "status");
    const detail: ?anyerror = if (status == .success) null else blk: {
        const name = try requireText(object, "failure");
        break :blk Failure.toError(failureFromName(name));
    };
    const totals = try requireObject(object, "usage");
    const usage: r.UsageTotals = .{
        .normal_calls = try requireU32(totals, "normal_calls"),
        .summary_calls = try requireU32(totals, "summary_calls"),
        .normal = try decodeUsage(try requireObject(totals, "normal")),
        .summary = try decodeUsage(try requireObject(totals, "summary")),
    };
    const context: ?r.ContextSnapshot = if (try optionalObject(object, "ctx")) |value| .{
        .tokens = try requireU64(value, "tokens"),
        .limit = try requireU64(value, "limit"),
        .known = try optionalBool(value, "known") orelse true,
        .estimated = try optionalU64(value, "est") orelse 0,
    } else null;
    // Counts are display-only and absent on frames from older daemons.
    const tool_calls = std.math.cast(u32, try optionalU64(object, "tool_calls") orelse 0) orelse return error.BadRequest;
    const files_edited: ?u32 = if (try optionalU64(object, "files_edited")) |n| std.math.cast(u32, n) orelse return error.BadRequest else null;
    const archived = try optionalBool(object, "archived_summary") orelse false;
    const lost = try optionalBool(object, "connection_lost") orelse false;
    const retry = try optionalBool(object, "retry_available") orelse false;
    const continuation = try optionalBool(object, "continue_available") orelse false;
    const regenerate = try optionalBool(object, "regenerate_available") orelse false;
    if (continuation and (retry or (!lost and !archived))) return error.BadRequest;
    var terminal: r.Terminal = .{
        .status = status,
        .archived_summary = archived,
        .hide_replay_summary = try optionalBool(object, "hide_replay_summary") orelse false,
        .detail = detail,
        .model_failure = try optionalEnum(p.FailureKind, object, "model_failure"),
        .retry_available = retry or continuation or regenerate,
        .connection_lost = lost,
        .http_status = if (try optionalU64(object, "http")) |code| @intCast(@min(code, 999)) else null,
        .duration_ms = try optionalU64(object, "duration_ms"),
        .tool_calls = tool_calls,
        .files_edited = files_edited,
        .file_ops = .{
            .reads = std.math.cast(u32, try optionalU64(object, "file_reads") orelse 0) orelse return error.BadRequest,
            .edits = std.math.cast(u32, try optionalU64(object, "file_edits") orelse 0) orelse return error.BadRequest,
        },
        .metrics = .{
            .commands = try optionalU64(object, "turn_commands") orelse 0,
            .tokens = try optionalU64(object, "turn_tokens"),
            .tests_passed = std.math.cast(u32, try optionalU64(object, "test_runs_passed") orelse 0) orelse return error.BadRequest,
            .tests_failed = std.math.cast(u32, try optionalU64(object, "test_runs_failed") orelse 0) orelse return error.BadRequest,
            .changes = if (try optionalU64(object, "lines_added")) |added| .{
                .added = added,
                .removed = try optionalU64(object, "lines_removed") orelse return error.BadRequest,
                .modified = try optionalU64(object, "lines_modified") orelse return error.BadRequest,
            } else null,
        },
        .usage = usage,
        .context_snapshot = context,
    };
    if (regenerate and (retry or continuation or lost or archived or status != .failed or
        terminal.model_failure != .protocol or terminal.http_status != 200)) return error.BadRequest;
    // 原始失败原因按原样带回前端；超长或非法 UTF-8 视为非法帧，不在解码时截断。
    if (try optionalText(object, "failure_message")) |text| {
        if (text.len > r.failure_message_max or !std.unicode.utf8ValidateSlice(text)) return error.BadRequest;
        terminal.setFailureText(text);
    }
    return terminal;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

// Strict parser used by the wire tests: a whole reply must be valid JSON with
// no duplicate keys. Substring assertions cannot catch a missing comma.
