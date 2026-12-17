//! Decode bounded snapshot fields. Stream ordering and ownership transfer belong to Client.
const std = @import("std");
const core_config = @import("../core/config.zig");
const r = @import("../core/runtime.zig");
const util_json = @import("../util/json.zig");
const session_client = @import("../ui/session_client.zig");
const protocol = @import("protocol.zig");
const background = @import("../core/background_status.zig");
const subtask = @import("../core/subagent_status.zig");
const suggestion = @import("../core/suggestion.zig");
const codex_login = @import("../core/codex_login.zig");
const valueU64 = util_json.valueU64;

pub fn decodeBackgroundView(a: std.mem.Allocator, value: std.json.Value) !background.View {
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

pub const quota_view = @import("../core/quota.zig");

fn quotaUint(comptime T: type, value: ?std.json.Value) !?T {
    const v = value orelse return error.ProtocolError;
    if (v == .null) return null;
    return std.math.cast(T, valueU64(v) orelse return error.ProtocolError) orelse error.ProtocolError;
}

pub fn decodeQuota(obj: std.json.ObjectMap) !quota_view.View {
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

pub fn decodeSessionTotals(obj: std.json.ObjectMap) !@import("../core/session_usage.zig").Totals {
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

pub const refresh_event = @import("../core/metadata_refresh.zig");

fn refreshTag(comptime T: type, object: std.json.ObjectMap, key: []const u8) !T {
    const value = object.get(key) orelse return error.ProtocolError;
    if (value != .string) return error.ProtocolError;
    return std.meta.stringToEnum(T, value.string) orelse error.ProtocolError;
}

pub fn decodeRefresh(obj: std.json.ObjectMap) !refresh_event.Event {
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

pub fn decodeRecall(obj: std.json.ObjectMap) !@import("../core/memory_recall.zig").Report {
    const field = obj.get("memory_recall") orelse return .{};
    if (field != .object) return error.ProtocolError;
    const data = field.object;
    var report: @import("../core/memory_recall.zig").Report = .{
        .generation = try quotaUint(u64, data.get("generation")) orelse return error.ProtocolError,
        .tokens = try quotaUint(u16, data.get("tokens")) orelse return error.ProtocolError,
        .elapsed_ms = try quotaUint(u32, data.get("elapsed_ms")) orelse return error.ProtocolError,
        .unavailable = valueBool(data.get("unavailable") orelse return error.ProtocolError) orelse return error.ProtocolError,
    };
    const names = data.get("topics") orelse return error.ProtocolError;
    if (names != .string or names.string.len > report.names.len or report.tokens > 2000 or report.generation == 0) return error.ProtocolError;
    var it = std.mem.tokenizeScalar(u8, names.string, ' ');
    while (it.next()) |name| {
        @import("../tools/memory.zig").validTopic(name) catch return error.ProtocolError;
        if (report.count >= 6) return error.ProtocolError;
        report.add(name);
    }
    return report;
}

pub fn decodeSuggestion(obj: std.json.ObjectMap) !suggestion.View {
    const value = obj.get("suggestion") orelse return error.ProtocolError;
    if (value != .object or value.object.count() != 3) return error.ProtocolError;
    const generation = valueU64(value.object.get("generation") orelse return error.ProtocolError) orelse return error.ProtocolError;
    const tag = value.object.get("status") orelse return error.ProtocolError;
    const text = value.object.get("text") orelse return error.ProtocolError;
    if (tag != .string or text != .string) return error.ProtocolError;
    const status = std.meta.stringToEnum(suggestion.Status, tag.string) orelse return error.ProtocolError;
    if (obj.get("suggestion_diagnostic")) |reason| {
        if (reason != .string or generation == 0 or status != .idle or text.string.len != 0) return error.ProtocolError;
        const diagnostic = std.meta.stringToEnum(suggestion.Diagnostic, reason.string) orelse return error.ProtocolError;
        return .{ .generation = generation, .diagnostic = diagnostic };
    }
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
pub fn storageFailure(value: ?std.json.Value) !?anyerror {
    const field = value orelse return null;
    if (field == .null) return null;
    if (field != .string) return error.ProtocolError;
    return @as(?anyerror, protocol.namedStorageError(field.string) orelse error.StorageFailure);
}

pub fn valueBool(value: std.json.Value) ?bool {
    return switch (value) {
        .bool => |b| b,
        else => null,
    };
}

const max_preview_bytes = 96;

pub const BoundQuota = struct { binding: u64 = 0, view: quota_view.View = .{} };

pub const SnapshotCache = struct {
    quota: BoundQuota = .{},
    recall: @import("../core/memory_recall.zig").Report = .{},
    usage_totals: @import("../core/session_usage.zig").Totals = .{ .incomplete = true },
    log_error: ?anyerror = null,
    checkpoint_error: ?anyerror = null,
    title_error: ?anyerror = null,
    suggestion: suggestion.View = .{},
    metadata_refresh: refresh_event.Event = .{},
    background: background.View = .{},
    tasks: subtask.View = .{},
    todos: @import("../core/todo.zig").List = .{},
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

pub fn quotaBinding(object: std.json.ObjectMap) u64 {
    return valueU64(object.get("quota_binding") orelse return 0) orelse 0;
}

pub fn decodeActivity(cache: *SnapshotCache, object: std.json.ObjectMap) !void {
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
}
