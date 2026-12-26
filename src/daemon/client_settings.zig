//! Own the settings document and all array views for a single publication.
const std = @import("std");
const core_config = @import("../core/config.zig");
const shared = @import("../presentation.zig");
const util_json = @import("../util/json.zig");
const settings_model_picker = @import("../ui/settings_model_picker.zig");
const picker_module = @import("../ui/model_picker.zig");
const protocol = @import("protocol.zig");
const quota_view = @import("../core/quota.zig");
const valueU64 = util_json.valueU64;
const snapshot = @import("client_snapshot.zig");
const valueBool = snapshot.valueBool;
const quotaBinding = snapshot.quotaBinding;
const decodeQuota = snapshot.decodeQuota;
const storageFailure = snapshot.storageFailure;

/// Wire protocol id type used by `core/config.Model.protocol`.
const ProtocolKind = @TypeOf(@as(core_config.Model, undefined).protocol);

/// Public, nonsecret settings projection. Scalars are copied; string and model
/// slices point into `doc`, which stays alive until the next settings reply.
pub const Pub = struct {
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

// The capability notice already occupies the hint row. Expiring an
// initial default behind it must not repaint a passively resized editor.
// The notice itself (including its id and text) is still compared in full.
fn skipRootField(key: []const u8, object: std.json.ObjectMap) bool {
    if (std.mem.eql(u8, key, "id") or std.mem.eql(u8, key, "context")) return true;
    if (!std.mem.eql(u8, key, "pending_effort")) return false;
    const notice = object.get("settings_notice") orelse return false;
    if (notice != .object) return false;
    const kind = notice.object.get("kind") orelse return false;
    return kind == .string and std.mem.eql(u8, kind.string, "capability_pending");
}

/// Compare settings that can affect presentation. Always retain the
/// complete new document even when it does not warrant a repaint.
pub fn publicSettingsEqual(left: std.json.Value, right: std.json.Value, depth: usize) bool {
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
                if (depth == 0 and skipRootField(key, v)) continue;
                count += 1;
                const matching = other.get(key) orelse break :blk false;
                if (!publicSettingsEqual(entry.value_ptr.*, matching, depth + 1)) break :blk false;
            }
            var other_count: usize = 0;
            var other_it = other.iterator();
            while (other_it.next()) |entry| {
                const key = entry.key_ptr.*;
                if (depth == 0 and skipRootField(key, other)) continue;
                other_count += 1;
            }
            break :blk count == other_count;
        },
    };
}

pub fn decode(a: std.mem.Allocator, object: std.json.ObjectMap, setup: bool) !Pub {
    var next: Pub = .{};
    next.doc = resp_doc: {
        // The caller's document is released after this call; keep a deep
        // clone under an owned arena without stringify/parse.
        const arena = try a.create(std.heap.ArenaAllocator);
        arena.* = .init(a);
        const value = util_json.clone(arena.allocator(), .{ .object = object }) catch |err| {
            arena.deinit();
            a.destroy(arena);
            return err;
        };
        break :resp_doc .{ .arena = arena, .value = value };
    };
    // A later catalog can fail after an earlier one was already assigned to
    // `next`, so the error path releases the whole partial projection
    // (arrays plus doc). `parseModels` errdefers only its own unassigned
    // temporaries, so nothing handed over here is freed twice.
    errdefer release(a, next);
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
    if (setup) next.setup_quota = try decodeQuota(view);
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
    try parseProxyModels(a, &next, read.field(view, "proxy_models"));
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
    try parseModels(a, &next, read.field(view, "models"), .models);
    try parseModels(a, &next, read.field(view, "image_models"), .image_models);
    try parseModels(a, &next, read.field(view, "suggestion_models"), .suggestion_models);
    try parseProviders(a, &next, read.field(view, "providers"));

    return next;
}

pub fn release(a: std.mem.Allocator, value: Pub) void {
    if (value.models.len != 0) a.free(value.models);
    if (value.image_models.len != 0) a.free(value.image_models);
    if (value.suggestion_models.len != 0) a.free(value.suggestion_models);
    // Only the name array is owned here; each name is a window into
    // `doc`, which is released below.
    if (value.proxy_models.len != 0) a.free(value.proxy_models);
    if (value.providers.len != 0) a.free(value.providers);
    if (value.context_official.len != 0) a.free(value.context_official);
    if (value.disabled.len != 0) a.free(value.disabled);
    if (value.doc) |doc| {
        var owned = doc;
        owned.deinit();
    }
}

// Settings sub-decoding
// ---------------------------------------------------------------------------

fn effortBit(effort: shared.ReasoningEffort) ?u8 {
    for (shared.activity.effort_order, 0..) |level, index| {
        if (level == effort) return @as(u8, 1) << @intCast(index);
    }
    return null;
}

pub fn parseEfforts(value: std.json.Value) shared.activity.EffortSet {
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

pub fn parseConfigured(value: std.json.Value) u8 {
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

pub fn parseLimits(value: std.json.Value, base: core_config.Limits) core_config.Limits {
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
                .source = switch (object.get("source") orelse .null) {
                    .string => |s| std.meta.stringToEnum(picker_module.Provider.Source, s) orelse .unknown,
                    else => .unknown,
                },
                .service = switch (object.get("service") orelse .null) {
                    .string => |s| std.meta.stringToEnum(core_config.providers.Id, s),
                    else => null,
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
