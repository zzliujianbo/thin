//! Official provider metadata is best-effort and bounded. No credentials or
//! response bodies are persisted. The caller owns cancellation and deadlines.
const std = @import("std");
const fs = @import("../platform/filesystem.zig");
const providers = @import("../core/providers.zig");
const cfg = @import("../core/config.zig");
const catalog = @import("provider_catalog.zig");
const thinking = @import("../core/thinking.zig");
const activity = @import("../presentation/activity.zig");
const json_bound = @import("json_bound.zig");
const models_dev = @import("models_dev.zig");
const directory = @import("model_directory.zig");
const Protocol = @import("../core/protocol.zig").Protocol;

pub const file_name = "model-metadata.json";

fn boundJson(allocator: std.mem.Allocator, bytes: []const u8) !void {
    return json_bound.validate(allocator, bytes);
}
const max_tokens = 16 * 1024 * 1024;
/// A single authenticated listing, not a provider-wide catalog. Bind to the
/// exact alias and credential used by the successful request. Even same-account
/// token rotation conservatively requires a new listing for discovered models.
const CodexSource = [64]u8;
pub fn codexSource(alias: []const u8, token: []const u8) CodexSource {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("thin:codex-listing:v1\x00");
    hash.update(alias);
    hash.update("\x00");
    hash.update(token);
    return std.fmt.bytesToHex(hash.finalResult(), .lower);
}

pub const Listing = struct {
    codex_source: ?CodexSource = null,
    workspace: providers.BailianWorkspace = .{},
    directory: directory.Directory = .{},
    directory_mask: u8 = 0,
    dev_done: bool = false,
    pub fn deinit(self: *Listing, a: std.mem.Allocator) void {
        self.directory.deinit(a);
    }
};
pub const Cache = struct {
    codex_source: ?CodexSource = null,
    workspace: providers.BailianWorkspace = .{},
    directory: directory.Directory = .{},
    /// A successful official listing (even empty) supersedes offline presets.
    directory_mask: u8 = 0,
    refresh: [providers.Id.all.len + 1]Refresh = @splat(.{}),
    // One published directory per service. Never apply a different
    // workspace's membership or token limits, including during a refresh.
    pub fn forConnection(self: *const Cache, connection: cfg.Provider) *const Cache {
        if (connection.catalogId() == .bailian) {
            const workspace = providers.BailianWorkspace.fromUrl(connection.base_url).?;
            if (!std.mem.eql(u8, workspace.id(), self.workspace.id())) return &empty_cache;
        }
        return self;
    }

    pub fn deinit(self: *Cache, a: std.mem.Allocator) void {
        self.directory.deinit(a);
    }
};
const empty_cache: Cache = .{};

/// Static Chat controls also apply to an exact, manually configured
/// workspace URL without enrolling that connection in directory discovery.
pub fn bailianDeclaration(provider: cfg.Provider, model: cfg.Model) ?thinking.Declaration {
    if (model.protocol != .chat or providers.BailianWorkspace.fromUrl(provider.base_url) == null) return null;
    if (provider.kind) |kind| if (kind != .bailian) return null;
    const profile = @import("../core/bailian.zig").find(model.name) orelse return null;
    return profile.control.declaration();
}

/// Shared cache-only resolution for interactive and headless entry. No network,
/// capacity mutation or cross-provider inference. User overrides stay local.
pub fn declarationForConfig(cache: *const Cache, config: cfg.Config) ?thinking.Declaration {
    if (bailianDeclaration(config.provider, config.model)) |decl| return decl;
    const index = dynamicIndex(cache, config) orelse return null;
    return rowDeclaration(cache, config, index);
}

pub fn applyReasoning(cache: *const Cache, config: *cfg.Config) void {
    if (config.model.reasoning_source == .explicit and config.model.reasoning != null) return;
    if (config.model.reasoning_source == .metadata) {
        config.model.reasoning = null;
        config.model.reasoning_effort = null;
    }
    const declaration = declarationForConfig(cache, config.*);
    if (declaration) |value| {
        config.model.reasoning = value;
        config.model.reasoning_source = .metadata;
    }
}

fn preset(id: providers.Id, name: []const u8) ?catalog.Entry {
    for (catalog.entries) |entry| if (entry.provider == id and std.mem.eql(u8, entry.model.name, name)) return entry;
    return null;
}

pub fn hasDirectory(cache: *const Cache, id: providers.Id) bool {
    return cache.directory_mask & bit(id) != 0;
}

fn resolvedProtocol(cache: *const Cache, index: usize) Protocol {
    const row = cache.directory.rows[index];
    if (row.protocol != .auto) return row.protocol;
    if (models_dev.providerName(row.provider) != null and row.dev_protocol != .auto) return row.dev_protocol;
    if (preset(row.provider, cache.directory.name(index))) |entry| return entry.model.protocol;
    // This exact service exposes Chat Completions, not a model-name heuristic.
    if (row.provider == .deepseek) return .chat;
    return .auto;
}

fn storedEntry(cache: *const Cache, index: usize) catalog.Entry {
    const row = cache.directory.rows[index];
    const known = preset(row.provider, cache.directory.name(index));
    var entry: catalog.Entry = .{
        .provider = row.provider,
        .selector = cache.directory.selector(index),
        .model = .{
            .name = cache.directory.name(index),
            .context_tokens = if (known) |value| value.model.context_tokens else if (row.provider == .openai_codex) 0 else 32768,
            .protocol = resolvedProtocol(cache, index),
            .output_tokens = rowOutput(row, resolvedProtocol(cache, index)),
            .output_source = .metadata,
        },
    };
    entry.model.context_tokens = contextFor(cache, entry) orelse entry.model.context_tokens;
    return entry;
}

pub fn dynamicEntry(cache: *const Cache, id: providers.Id, name: []const u8) ?catalog.Entry {
    if (!hasDirectory(cache, id)) return null;
    const index = cache.directory.find(id, name) orelse return null;
    if (cache.directory.rows[index].available != true) return null;
    return storedEntry(cache, index);
}

pub fn findEntry(cache: *const Cache, selector: []const u8) ?catalog.Entry {
    const slash = std.mem.findScalar(u8, selector, '/') orelse return null;
    const id = providers.Id.fromSlug(selector[0..slash]) orelse return null;
    if (hasDirectory(cache, id)) return dynamicEntry(cache, id, selector[slash + 1 ..]);
    return catalog.find(selector);
}

/// Cached historical identity remains restorable after delisting. No new request
/// or protocol guessing is performed by selection restoration.
pub fn restoreEntry(cache: *const Cache, id: providers.Id, name: []const u8) ?catalog.Entry {
    if (cache.directory.find(id, name)) |index| return storedEntry(cache, index);
    return preset(id, name);
}

pub fn capacityFor(cache: *const Cache, entry: catalog.Entry) ?u32 {
    if (cache.directory.find(entry.provider, entry.model.name)) |index| {
        const row = cache.directory.rows[index];
        if (row.available == true) return row.tokens;
    }
    return null;
}

fn validContext(n: ?u32) ?u32 {
    const value = n orelse return null;
    return if (value > 0 and value <= max_tokens) value else null;
}

/// Exact provider/raw-ID/protocol resolution. Official windows retain priority;
/// models.dev windows never populate the official capacityFor provenance slot.
/// Callers applying this to configuration must verify the actual endpoint URL;
/// provider kind or a same-name custom endpoint alone is not route identity.
/// Selection-time only: callers own freezing active/resumed model windows.
pub fn contextFor(cache: *const Cache, entry: catalog.Entry) ?u32 {
    const protocol = entry.model.protocol;
    if (protocol == .auto) return null;
    if (cache.directory.find(entry.provider, entry.model.name)) |index| {
        const row = cache.directory.rows[index];
        if (row.protocol != .auto and row.protocol != protocol) return null;
        if (row.available == true) {
            if (validContext(row.tokens)) |n| return n;
        }
        if (models_dev.providerName(row.provider) != null and row.dev_protocol == protocol) return validContext(row.dev_context_tokens);
        return null;
    }
    return null;
}

fn validOutput(n: ?u32) ?u32 {
    const value = n orelse return null;
    return if (value > 0 and value <= 1024 * 1024) value else null;
}

fn compatibleRoute(row: directory.Record, protocol: Protocol) bool {
    return protocol != .auto and (row.protocol == .auto or row.protocol == protocol);
}

fn rowOutput(row: directory.Record, protocol: Protocol) ?u32 {
    if (row.provider == .openai_codex) return null;
    if (!compatibleRoute(row, protocol)) return null;
    if (row.protocol == protocol) {
        if (validOutput(row.output_tokens)) |n| return n;
    }
    if (models_dev.providerName(row.provider) != null and row.dev_protocol == protocol) return validOutput(row.dev_output_tokens);
    return null;
}

/// Verified exact-route capability; never infers output from context or peers.
pub fn outputFor(cache: *const Cache, entry: catalog.Entry) ?u32 {
    const index = cache.directory.find(entry.provider, entry.model.name) orelse return null;
    return rowOutput(cache.directory.rows[index], entry.model.protocol);
}

/// Shared cache-only resolver. Session owns freezing an accepted task's budget.
pub fn applyOutput(cache: *const Cache, config: *cfg.Config) void {
    if (config.model.output_source == .explicit and config.model.output_tokens != null) return;
    if (config.model.output_source == .metadata) config.model.output_tokens = null;
    // Unlike a manually selected official catalog entry, a configured route
    // must prove the actual URL identity; kind alone is only a hint.
    const id = config.provider.catalogId() orelse return;
    if (config.provider.kind) |hint| if (hint != id) return;
    const index = dynamicIndex(cache, config.*) orelse return;
    const protocol = if (config.model.protocol == .auto and cfg.chatOnly(config.provider.base_url, config.model)) .chat else config.model.protocol;
    if (rowOutput(cache.directory.rows[index], protocol)) |n| {
        config.model.output_tokens = n;
        config.model.output_source = .metadata;
    }
}

fn dynamicIndex(cache: *const Cache, config: cfg.Config) ?usize {
    const id = config.provider.catalogId() orelse return null;
    if (config.provider.kind) |hint| if (hint != id) return null;
    return cache.forConnection(config.provider).directory.find(id, config.model.name);
}

fn rowDeclaration(cache: *const Cache, config: cfg.Config, index: usize) ?thinking.Declaration {
    const row = cache.directory.rows[index];
    const protocol = if (config.model.protocol == .auto and cfg.chatOnly(config.provider.base_url, config.model)) .chat else config.model.protocol;
    if (protocol == .auto) return null;
    const format: thinking.Format = if (protocol == .anthropic) .anthropic else if (row.provider == .deepseek) .deepseek else .standard;
    // Source authority belongs to the verified provider, not fetch success.
    const official = switch (row.provider) {
        .deepseek, .openai_codex => true,
        .opencode_go, .opencode_zen, .openai => false,
        .openrouter, .bailian => return null, // Neither listing declares supported effort levels.
    };
    const route = if (official) (if (row.protocol != .auto) row.protocol else switch (row.provider) {
        .deepseek => Protocol.chat,
        .openai_codex => Protocol.responses,
        else => unreachable,
    }) else resolvedProtocol(cache, index);
    if (protocol != route) return null;
    if (official) {
        const profile = row.reasoning orelse return null;
        var declaration = profile.declaration();
        // Official supported levels are logical; use the official or verified
        // provider route to determine their concrete wire format.
        if (row.protocol == .auto and declaration.format != format) {
            declaration.format = format;
            if (declaration.map.off != null) declaration.map.off = switch (format) {
                .standard => "none",
                .deepseek => "off",
                .bailian => return null,
                .anthropic => "disabled",
            };
        }
        if (declaration.format == format) {
            declaration.validate() catch return null;
            return declaration;
        }
    }
    if (official) return null;
    if (row.dev_protocol != .auto and row.dev_protocol != protocol) return null;
    if (row.dev_reasoning) |profile| {
        const declaration = profile.declaration();
        if (declaration.format == format) {
            declaration.validate() catch return null;
            return declaration;
        }
    }
    return null;
}

pub fn entryDeclaration(cache: *const Cache, entry: catalog.Entry) ?thinking.Declaration {
    const config: cfg.Config = .{ .provider = catalog.connection(entry.provider), .model = entry.model };
    return declarationForConfig(cache, config);
}

/// Merge only a joined provider's owned result. Credential filtering still
/// happens at publication/commit, independently for each provider.
pub fn mergeOfficial(a: std.mem.Allocator, target: *Listing, source: *const Listing, id: providers.Id) !void {
    // A source that overflows the shared pool must not consume its capacity or
    // partially overwrite records belonging to other successful provider jobs.
    var merged = try target.directory.clone(a);
    errdefer merged.deinit(a);
    for (source.directory.rows[0..source.directory.count], 0..) |row, i| {
        if (row.provider != id) continue;
        const old = if (merged.find(id, source.directory.name(i))) |index| merged.rows[index] else null;
        try merged.copyRecord(a, &source.directory, i);
        if (old) |previous| {
            const dest = &merged.rows[merged.find(id, source.directory.name(i)).?];
            dest.dev_protocol = previous.dev_protocol;
            dest.dev_reasoning = previous.dev_reasoning;
            dest.dev_output_tokens = previous.dev_output_tokens;
            dest.dev_context_tokens = previous.dev_context_tokens;
            dest.dev_present = previous.dev_present;
        }
    }
    target.directory.deinit(a);
    target.directory = merged;
    target.directory_mask |= source.directory_mask & bit(id);
    if (id == .bailian) target.workspace = source.workspace;
}

pub fn mergeDev(a: std.mem.Allocator, target: *Listing, source: *const Listing) !void {
    if (!source.dev_done) return;
    var merged = try target.directory.clone(a);
    errdefer merged.deinit(a);
    for (merged.rows[0..merged.count]) |*row| {
        row.dev_protocol = .auto;
        row.dev_reasoning = null;
        row.dev_output_tokens = null;
        row.dev_context_tokens = null;
        row.dev_present = false;
    }
    for (source.directory.rows[0..source.directory.count], 0..) |source_row, index| {
        if (!source_row.dev_present or models_dev.providerName(source_row.provider) == null) continue;
        const row = try merged.upsert(a, source_row.provider, source.directory.name(index));
        row.dev_protocol = source_row.dev_protocol;
        row.dev_reasoning = source_row.dev_reasoning;
        row.dev_output_tokens = source_row.dev_output_tokens;
        row.dev_context_tokens = source_row.dev_context_tokens;
        row.dev_present = true;
    }
    target.directory.deinit(a);
    target.directory = merged;
    target.dev_done = true;
}

pub const Generations = [providers.Id.all.len + 1]u64;
pub const Claim = struct { cache: Cache, mask: u8, generations: Generations };
pub const Commit = struct { cache: Cache, accepted: u8 };
pub const max_generation: u64 = std.math.maxInt(i64);

pub const dev_bit: u8 = 0x80;
pub const provider_mask: u8 = all_mask;

pub fn bit(id: providers.Id) u8 {
    return @as(u8, 1) << @intCast(@backingInt(id));
}
const all_mask: u8 = blk: {
    var mask: u8 = 0;
    for (providers.Id.all) |id| mask |= bit(id);
    if (mask & dev_bit != 0) @compileError("Provider bits overlap the models.dev source");
    break :blk mask;
};

fn capacity(value: std.json.Value) !?u32 {
    return switch (value) {
        .null => null,
        .integer => |n| if (n > 0 and n <= max_tokens) @intCast(n) else error.InvalidMetadata,
        else => error.InvalidMetadata,
    };
}

fn parseEffort(value: std.json.Value, provider: providers.Id, protocol: @import("../core/protocol.zig").Protocol) !?thinking.Declaration {
    if (value != .object or protocol == .auto) return error.InvalidMetadata;
    const supported = value.object.get("supported_levels") orelse return error.InvalidMetadata;
    if (supported != .array or supported.array.items.len > 16) return error.InvalidMetadata;
    if (supported.array.items.len == 0) return null;
    const format: thinking.Format = if (protocol == .anthropic) .anthropic else if (provider == .deepseek) .deepseek else .standard;
    var map: thinking.LevelMap = .{};
    if (format == .deepseek) map.off = "off";
    var mapped: usize = 0;
    var seen: [16][]const u8 = undefined;
    var seen_count: usize = 0;
    for (supported.array.items) |item| {
        if (item != .string or item.string.len == 0 or item.string.len > 32) return error.InvalidMetadata;
        for (seen[0..seen_count]) |previous| if (std.mem.eql(u8, previous, item.string)) return error.InvalidMetadata;
        seen[seen_count] = item.string;
        seen_count += 1;
        // Decode the provider's wire spelling at the metadata boundary only.
        const level: activity.ReasoningEffort = if (std.mem.eql(u8, item.string, "none")) .off else activity.ReasoningEffort.fromName(item.string);
        switch (level) {
            .off => {
                map.off = if (format == .anthropic) "disabled" else if (format == .deepseek) "off" else if (std.mem.eql(u8, item.string, "off")) "off" else "none";
                mapped += 1;
            },
            .minimal => {
                map.minimal = "minimal";
                mapped += 1;
            },
            .low => {
                map.low = "low";
                mapped += 1;
            },
            .medium => {
                map.medium = "medium";
                mapped += 1;
            },
            .high => {
                map.high = "high";
                mapped += 1;
            },
            .xhigh => {
                map.xhigh = "xhigh";
                mapped += 1;
            },
            .max => {
                map.max = "max";
                mapped += 1;
            },
            else => {}, // Unknown provider-specific levels are not exposed as effort choices.
        }
    }
    if (mapped == 0) return null;
    const declaration: thinking.Declaration = .{ .format = format, .map = map };
    try declaration.validate();
    return declaration;
}

fn containsString(list: ?std.json.Value, expected: []const u8) bool {
    const value = list orelse return false;
    if (value != .array) return false;
    var found = false;
    for (value.array.items) |item| {
        if (item != .string) return false;
        if (std.mem.eql(u8, item.string, expected)) found = true;
    }
    return found;
}

fn tokenCount(field: ?std.json.Value, limit: u32) ?u32 {
    const value = field orelse return null;
    return if (value == .integer and value.integer > 0 and value.integer <= limit) @intCast(value.integer) else null;
}

/// OpenRouter lists endpoints across modalities. Only positive declarations
/// of text in/out, tool calling and a usable model window qualify a row.
fn addOpenRouterModel(a: std.mem.Allocator, result: *Listing, record: std.json.Value, id: []const u8) !void {
    const arch = record.object.get("architecture") orelse return;
    if (arch != .object or !containsString(arch.object.get("input_modalities"), "text") or
        !containsString(arch.object.get("output_modalities"), "text") or
        !containsString(record.object.get("supported_parameters"), "tools")) return;
    const context = tokenCount(record.object.get("context_length"), max_tokens) orelse return;
    if (context < 2) return;
    const row = try result.directory.upsert(a, .openrouter, id);
    row.protocol = .chat;
    row.available = true;
    row.tokens = context;
    row.input_image = containsString(arch.object.get("input_modalities"), "image");
    if (record.object.get("top_provider")) |top| {
        if (top == .object) row.output_tokens = tokenCount(top.object.get("max_completion_tokens"), @min(context, 1024 * 1024));
    }
    // pricing is USD per token. There is no price field in the cache; never
    // reinterpret a rate as per-million, a token limit, or account balance.
}

/// Parse only the verified source's shape; no cross-provider heuristics.
pub fn parseListing(a: std.mem.Allocator, body: []const u8, id: providers.Id) !Listing {
    if (id == .openai_codex) return parseCodexListing(a, body);
    try boundJson(a, body);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{ .duplicate_field_behavior = .@"error", .max_value_len = body.len });
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidMetadata;
    if (parsed.value.object.get("object")) |kind| {
        if (kind != .string or !std.mem.eql(u8, kind.string, "list")) return error.InvalidMetadata;
    }
    const data = parsed.value.object.get("data") orelse return error.InvalidMetadata;
    if (data != .array) return error.InvalidMetadata;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(a);
    var result: Listing = .{ .directory_mask = bit(id) };
    errdefer result.deinit(a);
    for (data.array.items) |record| {
        if (record != .object) return error.InvalidMetadata;
        const name = record.object.get("id") orelse return error.InvalidMetadata;
        if (name != .string or name.string.len == 0) return error.InvalidMetadata;
        for (name.string) |c| if (c < 0x20 or c == 0x7f) return error.InvalidMetadata;
        const entry = try seen.getOrPut(a, name.string);
        if (entry.found_existing) return error.InvalidMetadata;
        if (id == .openrouter) {
            try addOpenRouterModel(a, &result, record, name.string);
            continue;
        }
        if (id == .bailian) {
            // Keep every returned ID. An ID alone carries no protocol or
            // window: unknown routes stay visible but disabled in the picker.
            (try result.directory.upsert(a, id, name.string)).available = true;
            continue;
        }
        if (id == .openai) {
            // This list spans multiple endpoint families. Only check membership.
            if (preset(id, name.string) != null) (try result.directory.upsert(a, id, name.string)).available = true;
            continue;
        }
        const n = if (record.object.get("context_window")) |v| try capacity(v) else null;
        const row = try result.directory.upsert(a, id, name.string);
        row.available = true;
        row.tokens = n;
        if (record.object.get("protocol")) |v| {
            if (v == .string) row.protocol = std.meta.stringToEnum(Protocol, v.string) orelse .auto;
        }
        const known = preset(id, name.string);
        const protocol: Protocol = if (row.protocol != .auto) row.protocol else if (known) |value| value.model.protocol else if (id == .deepseek) .chat else .auto;
        if (record.object.get("effort")) |effort| {
            if (try parseEffort(effort, id, if (protocol == .auto) .chat else protocol)) |declaration| row.reasoning = try directory.Profile.from(declaration);
        }
    }
    return result;
}

/// Codex catalog is authenticated discovery, not a guarantee of entitlement.
fn parseCodexListing(a: std.mem.Allocator, body: []const u8) !Listing {
    try boundJson(a, body);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{ .duplicate_field_behavior = .@"error", .max_value_len = body.len });
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidMetadata;
    const models = parsed.value.object.get("models") orelse return error.InvalidMetadata;
    if (models != .array) return error.InvalidMetadata;
    var result: Listing = .{ .directory_mask = bit(.openai_codex) };
    errdefer result.deinit(a);
    for (models.array.items) |item| {
        if (item != .object) return error.InvalidMetadata;
        const slug = item.object.get("slug") orelse return error.InvalidMetadata;
        if (slug != .string) return error.InvalidMetadata;
        try directory.validateId(slug.string);
        if (result.directory.find(.openai_codex, slug.string) != null) return error.InvalidMetadata;
        const row = try result.directory.upsert(a, .openai_codex, slug.string);
        row.protocol = .responses;
        const visibility = item.object.get("visibility") orelse .null;
        row.available = visibility == .string and std.mem.eql(u8, visibility.string, "list");
        if (item.object.get("input_modalities")) |modalities| {
            if (modalities == .array and modalities.array.items.len <= 32) {
                var valid = true;
                var image = false;
                for (modalities.array.items) |modality| {
                    if (modality != .string) {
                        valid = false;
                        break;
                    }
                    if (std.mem.eql(u8, modality.string, "image")) image = true;
                }
                if (valid) row.input_image = image;
            }
        }
        row.tokens = tokenCount(item.object.get("context_window"), max_tokens) orelse tokenCount(item.object.get("max_context_window"), max_tokens);
        if (item.object.get("supported_reasoning_levels")) |levels| {
            if (levels != .array or levels.array.items.len > 16) return error.InvalidMetadata;
            var map: thinking.LevelMap = .{};
            for (levels.array.items) |level| {
                if (level != .object) return error.InvalidMetadata;
                const effort = level.object.get("effort") orelse return error.InvalidMetadata;
                if (effort != .string or effort.string.len == 0 or effort.string.len > 32) return error.InvalidMetadata;
                if (std.mem.eql(u8, effort.string, "none") or std.mem.eql(u8, effort.string, "off")) {
                    if (map.off != null and !std.mem.eql(u8, map.off.?, effort.string)) return error.InvalidMetadata;
                    map.off = if (std.mem.eql(u8, effort.string, "none")) "none" else "off";
                }
                inline for (.{ "minimal", "low", "medium", "high", "xhigh", "max" }) |name| {
                    if (std.mem.eql(u8, effort.string, name)) @field(map, name) = name;
                }
            }
            const declaration: thinking.Declaration = .{ .format = .standard, .map = map };
            if (declaration.validate()) |_| row.reasoning = try directory.Profile.from(declaration) else |_| {}
            if (item.object.get("default_reasoning_level")) |default| {
                if (default == .string) {
                    const name = if (std.mem.eql(u8, default.string, "none")) "off" else default.string;
                    const effort = activity.ReasoningEffort.fromName(name);
                    if (effort != .unknown and effort != .unspecified) {
                        var advertised = if (effort == .off) map.off != null and std.mem.eql(u8, map.off.?, default.string) else false;
                        inline for (.{ "minimal", "low", "medium", "high", "xhigh", "max" }) |field| {
                            if (std.mem.eql(u8, default.string, field) and @field(map, field) != null) advertised = true;
                        }
                        if (advertised) row.default_reasoning = effort;
                    }
                }
            }
        }
    }
    return result;
}

const curl = @import("../llm/curl_http.zig");

/// Borrowed for one fetch. Discovery is not inference: any explicit proxy
/// applies, without consulting proxy.models. No ambient process env lookup.
pub const Request = struct {
    io: std.Io,
    env: *const std.process.Environ.Map,
    explicit_url: ?[]const u8 = null,
    workspace: providers.BailianWorkspace = .{},
    timeout_ms: u32,
    cancel: *const p.Cancellation,
    // Unit fixtures inspect the selected route and exact wire inputs without
    // resolving fixed production hostnames.
    test_wire: if (@import("builtin").is_test) ?TestWire else void = if (@import("builtin").is_test) null else {},

    const TestWire = struct {
        context: *anyopaque,
        get: *const fn (*anyopaque, *const curl.Client, []const u8, []const std.http.Header) anyerror!void,
    };
};

/// Isolated client, fixed official URL, no redirects or credential discovery.
/// The borrowed caller key is not mutated; the owned header copy is wiped.
pub fn fetch(a: std.mem.Allocator, req: Request, id: providers.Id, key: ?[]const u8) !Listing {
    if (id == .openai_codex) return error.CodexCredentialRequired;
    if (id == .bailian and req.workspace.len != 0) return fetchWorkspace(a, req, key orelse return error.ApiKeyNotFound);
    const body = try fetchUrl(a, req, listingUrl(id), listingKey(id, key));
    defer a.free(body);
    return parseListing(a, body, id);
}

// https://help.aliyun.com/zh/model-studio/list-models
// The workspace directory includes feature and window metadata and is paged.
// Every page shares the original deadline. Only a complete result is published.
fn fetchWorkspace(a: std.mem.Allocator, req: Request, key: []const u8) !Listing {
    const start = std.Io.Clock.awake.now(req.io);
    var result: Listing = .{ .directory_mask = bit(.bailian), .workspace = req.workspace };
    errdefer result.deinit(a);
    var page: usize = 1;
    var total: ?usize = null;
    while (true) : (page += 1) {
        if (req.cancel.isRequested()) return error.Canceled;
        const elapsed = @max(0, start.untilNow(req.io, .awake).toMilliseconds());
        if (elapsed >= req.timeout_ms) return error.RequestTimeout;
        var current = req;
        current.timeout_ms -= @intCast(elapsed);
        const url = try std.fmt.allocPrint(a, "https://{s}" ++ providers.BailianWorkspace.host_suffix ++ "/api/v1/models?page_no={d}&page_size=100", .{ req.workspace.id(), page });
        defer a.free(url);
        const body = try fetchUrl(a, current, url, key);
        defer a.free(body);
        const count = try addWorkspacePage(a, &result, body, page);
        if (total != null and count != total.?) return error.InvalidMetadata;
        total = count;
        if (result.directory.count == count) return result;
    }
}

fn addWorkspacePage(a: std.mem.Allocator, result: *Listing, body: []const u8, page: usize) !usize {
    try boundJson(a, body);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{ .duplicate_field_behavior = .@"error", .max_value_len = body.len });
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidMetadata;
    const ok = parsed.value.object.get("success") orelse return error.InvalidMetadata;
    const output = parsed.value.object.get("output") orelse return error.InvalidMetadata;
    if (ok != .bool or !ok.bool or output != .object) return error.InvalidMetadata;
    const total = output.object.get("total") orelse return error.InvalidMetadata;
    const number = output.object.get("page_no") orelse return error.InvalidMetadata;
    const rows = output.object.get("models") orelse return error.InvalidMetadata;
    if (total != .integer or total.integer < 0 or number != .integer or number.integer != page or rows != .array) return error.InvalidMetadata;
    if (result.directory.count + rows.array.items.len > total.integer or
        (rows.array.items.len == 0 and total.integer != 0)) return error.InvalidMetadata;
    for (rows.array.items) |record| {
        if (record != .object) return error.InvalidMetadata;
        const name = record.object.get("model") orelse return error.InvalidMetadata;
        if (name != .string or result.directory.find(.bailian, name.string) != null) return error.InvalidMetadata;
        const row = try result.directory.upsert(a, .bailian, name.string);
        row.available = true;
        if (!containsString(record.object.get("capabilities"), "TG") or
            !containsString(record.object.get("features"), "function-calling")) continue;
        row.protocol = .chat;
        const info = record.object.get("model_info") orelse continue;
        if (info != .object) continue;
        const window = tokenCount(info.object.get("context_window"), max_tokens) orelse continue;
        if (window < 2) continue;
        row.tokens = window;
        row.output_tokens = tokenCount(info.object.get("max_output_tokens"), @min(window, 1024 * 1024));
    }
    return @intCast(total.integer);
}

const codex_auth = @import("../core/codex_auth.zig");
const p = @import("../core/protocol.zig");
const codex_listing_url = providers.Id.openai_codex.baseUrl() ++ "/models?client_version=" ++ @import("version.zig").number;

/// The refresh worker borrows the credential through this synchronous request.
/// Fixed official URL; no credential discovery, redirects or retries.
pub fn fetchCodexListing(a: std.mem.Allocator, req: Request, credential: *const codex_auth.RequestCredential) !Listing {
    return fetchCodexAt(a, req, credential, codex_listing_url);
}

// Private transport seam, reachable by tests only; production URL is fixed.
fn fetchCodexAt(a: std.mem.Allocator, req: Request, credential: *const codex_auth.RequestCredential, url: []const u8) !Listing {
    if (req.cancel.isRequested()) return error.Canceled;
    if (req.timeout_ms == 0) return error.RequestTimeout;
    const start = std.Io.Clock.awake.now(req.io);
    for ([_][]const u8{ credential.access_token, credential.account_id }) |value| {
        if (value.len == 0 or value.len > 8192) return error.InvalidCredential;
        for (value) |byte| if (byte <= 0x20 or byte >= 0x7f) return error.InvalidCredential;
    }
    const authorization = try std.fmt.allocPrint(a, "Bearer {s}", .{credential.access_token});
    defer {
        std.crypto.secureZero(u8, authorization);
        a.free(authorization);
    }
    const headers = common_headers ++ [_]std.http.Header{
        .{ .name = "Authorization", .value = authorization },
        .{ .name = "chatgpt-account-id", .value = credential.account_id },
        .{ .name = "originator", .value = "thin" },
    };
    const body = try get(a, req, url, &headers);
    defer a.free(body);
    var listing = try parseListing(a, body, .openai_codex);
    errdefer listing.deinit(a);
    if (req.cancel.isRequested()) return error.Canceled;
    if (start.untilNow(req.io, .awake).toMilliseconds() >= req.timeout_ms) return error.RequestTimeout;
    return listing;
}

/// Public catalog: no credentials and no provider listing key. Parsing is the
/// same bounded models.dev parser used by tests; unusable profiles stay unknown.
pub fn fetchDev(a: std.mem.Allocator, req: Request) !Listing {
    const body = try fetchUrl(a, req, models_dev.url, null);
    defer a.free(body);
    return parseDev(a, body);
}

pub fn parseDev(a: std.mem.Allocator, body: []const u8) !Listing {
    return .{ .dev_done = true, .directory = try models_dev.parseDirectory(a, body) };
}

fn listingUrl(id: providers.Id) []const u8 {
    return switch (id) {
        .deepseek => comptime providers.Id.deepseek.baseUrl() ++ "/models",
        .openai => comptime providers.Id.openai.baseUrl() ++ "/models",
        .openrouter => comptime providers.Id.openrouter.baseUrl() ++ "/models",
        .bailian => comptime providers.Id.bailian.baseUrl() ++ "/models",
        .opencode_go => "https://opencode.ai/inference/go/v1/models",
        .opencode_zen => "https://opencode.ai/inference/v1/models",
        .openai_codex => comptime providers.Id.openai_codex.baseUrl() ++ "/models",
    };
}

fn listingKey(id: providers.Id, key: ?[]const u8) ?[]const u8 {
    // OpenCode and OpenRouter listing endpoints are public, not inference calls.
    return if (id == .deepseek or id == .openai or id == .bailian) key else null;
}

/// Private transport seam for owned loopback tests. Production callers can only
/// reach it through fetch's fixed official endpoint, never through user URLs.
fn fetchUrl(a: std.mem.Allocator, req: Request, url: []const u8, key: ?[]const u8) ![]const u8 {
    try cfg.validateKeySource(.{ .base_url = url, .api_key = key });
    const authorization = if (key) |k| try std.fmt.allocPrint(a, "Bearer {s}", .{k}) else null;
    defer if (authorization) |header| {
        std.crypto.secureZero(u8, header);
        a.free(header);
    };
    if (authorization) |value| {
        const headers = common_headers ++ [_]std.http.Header{.{ .name = "Authorization", .value = value }};
        return get(a, req, url, &headers);
    }
    return get(a, req, url, &common_headers);
}

const common_headers = [_]std.http.Header{
    .{ .name = "User-Agent", .value = "ThinAgent-metadata-check/1.0" },
    .{ .name = "Accept-Encoding", .value = "identity" },
    .{ .name = "Accept", .value = "application/json" },
};

fn get(a: std.mem.Allocator, req: Request, url: []const u8, headers: []const std.http.Header) ![]const u8 {
    if (req.cancel.isRequested()) return error.Canceled;
    if (req.timeout_ms == 0) return error.RequestTimeout;
    var client = try curl.Client.initModel(a, req.io, req.env, url, req.explicit_url, true);
    defer client.deinit();
    if (@import("builtin").is_test) if (req.test_wire) |wire| {
        try wire.get(wire.context, &client, url, headers);
        return error.TestWireIntercepted;
    };
    // Reject non-200 heads before buffering. Successful catalogs have no size cap.
    const response = client.metadataGet(a, url, headers, req.timeout_ms, req.cancel) catch |err| {
        if (err == error.CurlTransport and client.last_curl_code == 18) return error.IncompleteMetadata;
        if (err == error.Timeout) return error.RequestTimeout;
        return err;
    };
    return response.body;
}

const ModelRecord = struct {
    provider: providers.Id,
    id: []const u8,
    context_window: ?u32 = null,
    output_tokens: ?u32 = null,
    dev_output_tokens: ?u32 = null,
    dev_context_tokens: ?u32 = null,
    available: ?bool = null,
    input_image: ?bool = null,
    default_reasoning: ?activity.ReasoningEffort = null,
    protocol: Protocol = .auto,
    dev_protocol: Protocol = .auto,
    reasoning: ?thinking.Declaration = null,
    dev_reasoning: ?thinking.Declaration = null,
    dev_present: bool = false,
};
pub const max_timestamp_ms: u64 = 253402300799999;
pub const Policy = struct {
    ttl_ms: u32 = 14400000,
    cooldown_ms: u32 = 300000,
};
pub const Refresh = struct {
    generation: u64 = 0,
    last_attempt_ms: ?u64 = null,
    last_success_ms: ?u64 = null,
    successful: bool = false,
};
const source_bits: [providers.Id.all.len + 1]u8 = blk: {
    var bits: [providers.Id.all.len + 1]u8 = undefined;
    for (providers.Id.all, 0..) |id, i| bits[i] = bit(id);
    bits[providers.Id.all.len] = dev_bit;
    break :blk bits;
};

pub fn wallNow(io: std.Io) u64 {
    return @intCast(@max(0, @min(max_timestamp_ms, std.Io.Clock.real.now(io).toMilliseconds())));
}

/// Future timestamps are due for one repair claim. That claim resets the future
/// success and persists the current clock, preventing both storms and starvation.
pub fn eligible(cache: *const Cache, requested: u8, now: u64, policy: Policy) u8 {
    var mask: u8 = 0;
    for (source_bits, cache.refresh) |source, timing| {
        if (requested & source == 0) continue;
        const attempt = timing.last_attempt_ms orelse {
            mask |= source;
            continue;
        };
        const success = timing.last_success_ms;
        if (attempt > now or (success != null and success.? > now)) {
            mask |= source;
            continue;
        }
        const base = if (timing.successful and success != null) success.? else attempt;
        const delay = if (timing.successful and success != null) policy.ttl_ms else policy.cooldown_ms;
        if (now - base >= delay) mask |= source;
    }
    return mask;
}

/// The last refresh slot is always models.dev. Official providers are appended
/// before it: OpenAI in v18, OpenRouter in v20, Bailian in v21.
/// v19 also binds Codex membership to the successful listing's alias/credential.
/// v22 scopes the Bailian listing to its Beijing workspace. v21 was public.
pub const cache_version: u32 = 22;

fn cachedProviderCount(version: i64) usize {
    return if (version < 18) 4 else if (version < 20) 5 else if (version < 21) 6 else providers.Id.all.len;
}

const Document = struct {
    version: u32 = cache_version,
    codex_source: ?[]const u8 = null,
    bailian_workspace: ?[]const u8 = null,
    directory_mask: u8 = 0,
    models: []const ModelRecord = &.{},
    refresh: []const Refresh = &.{},
};

fn parseCache(a: std.mem.Allocator, bytes: []const u8) !Cache {
    try json_bound.validate(a, bytes);
    // Typed JSON integer parsing also accepts numeric strings. Cache capability
    // fields deliberately require JSON integer tokens, not that coercion. This
    // raw pass also classifies an older integer schema so a claim can rebuild
    // instead of being blocked by the stale document.
    {
        var raw = try std.json.parseFromSlice(std.json.Value, a, bytes, .{ .duplicate_field_behavior = .@"error", .max_value_len = bytes.len });
        defer raw.deinit();
        if (raw.value == .object) {
            const version = raw.value.object.get("version") orelse return error.InvalidMetadata;
            if (version != .integer) return error.InvalidMetadata;
            if (version.integer < 0) return error.InvalidMetadata;
            const v16 = version.integer == 16;
            if (version.integer < 16) return error.OutdatedMetadataCache;
            if (version.integer > cache_version) return error.InvalidMetadata;
            if (raw.value.object.get("codex_source")) |source| {
                if (version.integer < 19) return error.InvalidMetadata;
                if (source != .null) {
                    if (source != .string or source.string.len != 64) return error.InvalidMetadata;
                    for (source.string) |c| if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) return error.InvalidMetadata;
                }
            }
            const count = cachedProviderCount(version.integer);
            if (raw.value.object.get("directory_mask")) |mask| {
                if (mask != .integer or mask.integer < 0 or mask.integer >= @as(i64, 1) << @intCast(count)) return error.InvalidMetadata;
            }
            if (raw.value.object.get("refresh")) |timings| {
                if (timings != .array or timings.array.items.len != count + 1) return error.InvalidMetadata;
                for (timings.array.items) |timing| {
                    if (timing != .object) return error.InvalidMetadata;
                    if (timing.object.get("generation")) |value| switch (value) {
                        .integer => |n| if (n < 0 or n > max_generation) return error.InvalidMetadata,
                        else => return error.InvalidMetadata,
                    };
                    for ([_][]const u8{ "last_attempt_ms", "last_success_ms" }) |key| {
                        if (timing.object.get(key)) |value| switch (value) {
                            .null => {},
                            .integer => |n| if (n < 0 or n > max_timestamp_ms) return error.InvalidMetadata,
                            else => return error.InvalidMetadata,
                        };
                    }
                }
            }
            if (raw.value.object.get("models")) |models| {
                if (models == .array) for (models.array.items) |*model| {
                    if (model.* != .object) return error.InvalidMetadata;
                    if (v16) {
                        for ([_][]const u8{ "dev_input_price_threshold", "dev_input_price_flat_limit" }) |key| {
                            const field = model.object.fetchSwapRemove(key) orelse continue;
                            switch (field.value) {
                                .null => {},
                                .integer => |n| if (n <= 0 or n > max_tokens) return error.InvalidMetadata,
                                else => return error.InvalidMetadata,
                            }
                        }
                    }
                    for ([_][]const u8{ "context_window", "dev_context_tokens" }) |key| {
                        if (model.object.get(key)) |value| switch (value) {
                            .null => {},
                            .integer => |n| if (n <= 0 or n > max_tokens) return error.InvalidMetadata,
                            else => return error.InvalidMetadata,
                        };
                    }
                    for ([_][]const u8{ "output_tokens", "dev_output_tokens" }) |key| {
                        if (model.object.get(key)) |value| switch (value) {
                            .null => {},
                            .integer => |n| if (n <= 0 or n > 1024 * 1024) return error.InvalidMetadata,
                            else => return error.InvalidMetadata,
                        };
                    }
                };
            }
            if (v16) {
                const doc = try std.json.parseFromValueLeaky(Document, raw.arena.allocator(), raw.value, .{});
                return cacheFromDocument(a, doc);
            }
        }
    }
    var parsed = try std.json.parseFromSlice(Document, a, bytes, .{ .duplicate_field_behavior = .@"error", .max_value_len = bytes.len });
    defer parsed.deinit();
    return cacheFromDocument(a, parsed.value);
}

fn cacheFromDocument(a: std.mem.Allocator, doc: Document) !Cache {
    if (doc.directory_mask & ~all_mask != 0) return error.InvalidMetadata;
    var result: Cache = .{ .directory_mask = doc.directory_mask, .codex_source = if (doc.codex_source) |hex| hex[0..64].* else null };
    if (doc.bailian_workspace) |label| {
        if (doc.version < 22 or label.len == 0 or !hasDirectory(&result, .bailian)) return error.InvalidMetadata;
        result.workspace = providers.BailianWorkspace.parse(label) catch return error.InvalidMetadata;
    }
    const count = cachedProviderCount(doc.version);
    if (doc.refresh.len != 0) {
        @memcpy(result.refresh[0..count], doc.refresh[0..count]);
        result.refresh[providers.Id.all.len] = doc.refresh[count];
        // v21 dropped all IDs outside the old Qwen subset. Refresh that
        // directory once on upgrade without touching other providers' TTLs.
        if (doc.version == 21 and hasDirectory(&result, .bailian)) {
            result.refresh[@backingInt(providers.Id.bailian)].last_attempt_ms = null;
        }
    }
    errdefer result.deinit(a);
    for (doc.models) |record| {
        if (@backingInt(record.provider) >= count) return error.InvalidMetadata;
        if (record.context_window) |n| if (n == 0 or n > max_tokens) return error.InvalidMetadata;
        if (result.directory.find(record.provider, record.id) != null) return error.InvalidMetadata;
        const row = try result.directory.upsert(a, record.provider, record.id);
        row.tokens = record.context_window;
        row.dev_context_tokens = record.dev_context_tokens;
        if (record.output_tokens != null and validOutput(record.output_tokens) == null) return error.InvalidMetadata;
        if (record.dev_output_tokens != null and validOutput(record.dev_output_tokens) == null) return error.InvalidMetadata;
        row.output_tokens = record.output_tokens;
        row.dev_output_tokens = record.dev_output_tokens;
        row.available = record.available;
        row.input_image = record.input_image;
        row.default_reasoning = record.default_reasoning;
        if (row.default_reasoning == .unknown or row.default_reasoning == .unspecified) return error.InvalidMetadata;
        row.protocol = record.protocol;
        row.dev_protocol = record.dev_protocol;
        row.dev_present = record.dev_present;
        if (record.reasoning) |declaration| row.reasoning = try directory.Profile.from(declaration);
        if (record.dev_reasoning) |declaration| row.dev_reasoning = try directory.Profile.from(declaration);
    }
    return result;
}

/// Anchored, no-follow, nonblocking open; reject nonregular files before reading.
pub fn load(root: *fs.Root) !Cache {
    const fd = fs.openAt(root.dir.handle, file_name, .{ .NOFOLLOW = true, .CLOEXEC = true, .NONBLOCK = true }, 0);
    if (fd < 0) {
        if (fs.errno() == .NOENT) return .{};
        return fs.osError();
    }
    defer fs.closeFd(fd);
    const file = fs.fileFromFd(fd);
    const stat = try file.stat(root.io);
    if (stat.kind != .file) return error.NotRegularFile;
    const size = std.math.cast(usize, stat.size) orelse return error.FileTooBig;
    const buffer = try root.allocator.alloc(u8, try std.math.add(usize, size, 1));
    defer root.allocator.free(buffer);
    const len = try file.readPositionalAll(root.io, buffer, 0);
    if (len != stat.size) return error.FileChanged;
    return parseCache(root.allocator, buffer[0..len]);
}

fn lock(root: *fs.Root) !c_int {
    const fd = try fs.openDirectory(root.dir.handle, ".");
    errdefer fs.closeFd(fd);
    if (!try fs.tryPublicationLock(root.io, fd)) return error.MetadataStoreBusy;
    return fd;
}

fn save(root: *fs.Root, cache: Cache) !void {
    if (cache.directory_mask & ~all_mask != 0) return error.InvalidMetadata;
    for (cache.refresh) |timing| {
        if (timing.generation > max_generation) return error.InvalidMetadata;
        if (timing.last_attempt_ms) |n| if (n > max_timestamp_ms) return error.InvalidMetadata;
        if (timing.last_success_ms) |n| if (n > max_timestamp_ms) return error.InvalidMetadata;
    }
    for (cache.directory.rows[0..cache.directory.count]) |row| {
        if (row.default_reasoning == .unknown or row.default_reasoning == .unspecified) return error.InvalidMetadata;
        if (row.tokens != null and validContext(row.tokens) == null) return error.InvalidMetadata;
        if (row.dev_context_tokens != null and validContext(row.dev_context_tokens) == null) return error.InvalidMetadata;
        if (row.output_tokens != null and validOutput(row.output_tokens) == null) return error.InvalidMetadata;
        if (row.dev_output_tokens != null and validOutput(row.dev_output_tokens) == null) return error.InvalidMetadata;
    }
    const models = try root.allocator.alloc(ModelRecord, cache.directory.count);
    defer root.allocator.free(models);
    for (cache.directory.rows[0..cache.directory.count], 0..) |row, index| models[index] = .{
        .provider = row.provider,
        .id = cache.directory.name(index),
        .context_window = row.tokens,
        .output_tokens = row.output_tokens,
        .dev_output_tokens = row.dev_output_tokens,
        .dev_context_tokens = row.dev_context_tokens,
        .available = row.available,
        .input_image = row.input_image,
        .default_reasoning = row.default_reasoning,
        .protocol = row.protocol,
        .dev_protocol = row.dev_protocol,
        .reasoning = if (row.reasoning) |profile| profile.declaration() else null,
        .dev_reasoning = if (row.dev_reasoning) |profile| profile.declaration() else null,
        .dev_present = row.dev_present,
    };
    var writer: std.Io.Writer.Allocating = .init(root.allocator);
    defer writer.deinit();
    try std.json.Stringify.value(Document{ .directory_mask = cache.directory_mask, .bailian_workspace = if (cache.workspace.len != 0) cache.workspace.id() else null, .codex_source = if (cache.codex_source) |*hex| hex else null, .models = models, .refresh = &cache.refresh }, .{}, &writer.writer);
    try writer.writer.writeByte('\n');
    try root.writeMode(file_name, writer.written(), true, 0o600);
}

/// Persist the attempt before network work, even if the worker later fails.
pub fn claim(root: *fs.Root, requested: u8, manual: bool) !Claim {
    return claimAt(root, requested, manual, wallNow(root.io), .{});
}

pub fn claimAt(root: *fs.Root, requested: u8, manual: bool, now: u64, policy: Policy) !Claim {
    if (now > max_timestamp_ms) return error.InvalidMetadata;
    if (requested & ~(all_mask | dev_bit) != 0) return error.InvalidMetadata;
    const fd = try lock(root);
    defer fs.closeFd(fd);
    var cache = load(root) catch |err| switch (err) {
        // Only incompatible older schemas are rebuilt by a claim.
        error.OutdatedMetadataCache => blk: {
            // The random baseline invalidates publications still in flight from
            // before the rebuild and leaves headroom for later increments.
            var bytes: [8]u8 = undefined;
            try root.io.randomSecure(&bytes);
            const generation = (std.mem.readInt(u64, &bytes, .little) & ((@as(u64, 1) << 61) - 1)) | (@as(u64, 1) << 61);
            var fresh: Cache = .{};
            for (&fresh.refresh) |*timing| timing.generation = generation;
            break :blk fresh;
        },
        else => return err,
    };
    errdefer cache.deinit(root.allocator);
    const mask = if (manual) requested else eligible(&cache, requested, now, policy);
    if (mask != 0) {
        for (source_bits, &cache.refresh) |source, *timing| {
            if (mask & source == 0) continue;
            if (timing.last_success_ms) |success| if (success > now) {
                timing.last_success_ms = null;
            };
            if (timing.generation == max_generation) return error.MetadataGenerationExhausted;
            timing.generation += 1;
            timing.last_attempt_ms = now;
            timing.successful = false;
        }
        try save(root, cache);
    }
    var generations: Generations = undefined;
    for (cache.refresh, 0..) |timing, i| generations[i] = timing.generation;
    return .{ .cache = cache, .mask = mask, .generations = generations };
}

/// Reload under lock: unsuccessful provider capabilities and timing stay intact.
pub fn commit(root: *fs.Root, succeeded: u8, listing: Listing) !Cache {
    return commitAt(root, succeeded, listing, wallNow(root.io));
}

pub fn commitAt(root: *fs.Root, succeeded: u8, listing: Listing, now: u64) !Cache {
    if (now > max_timestamp_ms) return error.InvalidMetadata;
    if (succeeded & ~all_mask != 0) return error.InvalidMetadata;
    const fd = try lock(root);
    defer fs.closeFd(fd);
    return commitLocked(root, try load(root), succeeded, listing, now);
}

/// Production publication: reject obsolete source results before any mutation.
/// Official and public claims are independent, including same-millisecond claims.
pub fn commitClaimedAt(root: *fs.Root, succeeded: u8, listing: Listing, generations: Generations, now: u64) !Commit {
    if (now > max_timestamp_ms or succeeded & ~all_mask != 0) return error.InvalidMetadata;
    const fd = try lock(root);
    defer fs.closeFd(fd);
    const cache = try load(root);
    var accepted = succeeded | (if (listing.dev_done) dev_bit else @as(u8, 0));
    for (source_bits, cache.refresh, generations) |source, timing, expected| {
        if (expected == 0 or timing.generation != expected) accepted &= ~source;
    }
    var filtered = listing;
    filtered.dev_done = accepted & dev_bit != 0;
    return .{ .cache = try commitLocked(root, cache, accepted & all_mask, filtered, now), .accepted = accepted };
}

fn commitLocked(root: *fs.Root, previous: Cache, succeeded: u8, listing: Listing, now: u64) !Cache {
    var cache = previous;
    errdefer cache.deinit(root.allocator);
    const refreshed = succeeded & listing.directory_mask;
    if (refreshed & bit(.openai_codex) != 0) cache.codex_source = listing.codex_source;
    if (refreshed & bit(.bailian) != 0) cache.workspace = listing.workspace;
    for (cache.directory.rows[0..cache.directory.count]) |*row| {
        if (refreshed & bit(row.provider) != 0) {
            row.available = false;
            row.input_image = null;
            row.default_reasoning = null;
            row.tokens = null;
            row.output_tokens = null;
            row.protocol = .auto;
            row.reasoning = null;
        }
        if (listing.dev_done) {
            row.dev_protocol = .auto;
            row.dev_reasoning = null;
            row.dev_output_tokens = null;
            row.dev_context_tokens = null;
            row.dev_present = false;
        }
    }
    for (listing.directory.rows[0..listing.directory.count], 0..) |source, index| {
        const official = refreshed & bit(source.provider) != 0 and source.available != null;
        if (!official and !(listing.dev_done and source.dev_present)) continue;
        const row = try cache.directory.upsert(root.allocator, source.provider, listing.directory.name(index));
        if (official) {
            row.available = source.available;
            row.input_image = source.input_image;
            row.default_reasoning = source.default_reasoning;
            row.tokens = source.tokens;
            row.output_tokens = source.output_tokens;
            row.protocol = source.protocol;
            row.reasoning = source.reasoning;
        }
        if (listing.dev_done and source.dev_present) {
            row.dev_protocol = source.dev_protocol;
            row.dev_reasoning = source.dev_reasoning;
            row.dev_output_tokens = source.dev_output_tokens;
            row.dev_context_tokens = source.dev_context_tokens;
            row.dev_present = true;
        }
    }
    cache.directory_mask |= refreshed;
    for (source_bits, &cache.refresh) |source, *timing| {
        if ((succeeded | (if (listing.dev_done) dev_bit else @as(u8, 0))) & source == 0) continue;
        timing.last_success_ms = now;
        timing.successful = true;
    }
    if (succeeded != 0 or listing.dev_done) try save(root, cache);
    return cache;
}

// One owned loopback connection per fixture. No environment routing or real key.
