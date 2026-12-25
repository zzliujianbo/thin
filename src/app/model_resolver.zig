//! Pure cache-only registry resolution. Disk declarations and runtime options
//! are separate: discovery never writes a manual model patch or changes default.
const std = @import("std");
const cfg = @import("../core/config.zig");
const metadata = @import("model_metadata.zig");
const catalog = @import("provider_catalog.zig");
const Allocator = std.mem.Allocator;

pub const Selection = struct {
    connection: cfg.Provider,
    model: cfg.Model,
    provider_name: []const u8,
    context_official: bool,
};

fn ownModel(a: Allocator, value: cfg.Model) !cfg.Model {
    var result = value;
    result.name = try a.dupe(u8, value.name);
    if (value.reasoning_effort) |text| result.reasoning_effort = try a.dupe(u8, text);
    if (value.reasoning) |declaration| {
        var owned = declaration;
        inline for (@typeInfo(@TypeOf(declaration.map)).@"struct".field_names) |field| {
            if (@field(declaration.map, field)) |text| @field(owned.map, field) = try a.dupe(u8, text);
        }
        result.reasoning = owned;
    }
    return result;
}

fn ownConnection(a: Allocator, value: cfg.Provider) !cfg.Provider {
    var result = value;
    result.base_url = try a.dupe(u8, value.base_url);
    result.api_key_env = try a.dupe(u8, value.api_key_env);
    if (value.api_key) |key| result.api_key = try a.dupe(u8, key);
    return result;
}

fn officialContext(cache: *const metadata.Cache, entry: catalog.Entry, tokens: u32) bool {
    return metadata.capacityFor(cache, entry) == tokens;
}

const Protocol = @import("../core/protocol.zig").Protocol;

/// Reject an unknown or contradictory protocol before any candidate is built.
fn validateProtocol(discovered: ?Protocol, explicit: ?Protocol) !void {
    if (explicit) |api| {
        if (discovered) |known| if (known != .auto and known != api) return error.IncompatibleModelProtocol;
        return;
    }
    const api = discovered orelse return error.UnknownModelProtocol;
    if (api == .auto) return error.UnknownModelProtocol;
}

const ResolvedModel = struct { connection: cfg.Provider, model: cfg.Model, official: bool };
fn resolveOne(config: cfg.Config, shared: *const metadata.Cache, provider: cfg.NamedProvider, raw_id: []const u8, historical: bool) !ResolvedModel {
    const cache = shared.forConnection(provider.connection);
    const patch = provider.patchFor(raw_id);
    const explicit = if (patch) |manual| manual.protocol else null;
    var entry: ?catalog.Entry = null;
    // Only a recognized endpoint URL authorizes looking up catalog records.
    if (provider.connection.catalogId()) |service| {
        if (provider.connection.kind) |hint| if (hint != service) return error.ProviderEndpointMismatch;
        // The built-in OpenRouter adapter is Chat. As with other providers,
        // a complete local declaration need not be in the public directory.
        if (service == .openrouter) {
            if (explicit != null and explicit.? != .chat) return error.IncompatibleModelProtocol;
            if (patch) |manual| if (!historical and (manual.reasoning != null or manual.reasoning_effort != null)) return error.IncompatibleReasoningProtocol;
        }
        if (!historical and patch == null and metadata.hasDirectory(cache, service)) {
            const row = cache.directory.find(service, raw_id) orelse return error.DefaultModelUnavailable;
            if (cache.directory.rows[row].available != true) return error.DefaultModelUnavailable;
        }
        entry = metadata.restoreEntry(cache, service, raw_id);
    }
    if (entry == null and patch == null) return error.DefaultModelUnavailable;
    try validateProtocol(if (entry) |item| item.model.protocol else null, explicit);
    var model: cfg.Model = if (entry) |item| item.model else .{ .name = raw_id, .context_tokens = 0 };
    var official = false;
    if (entry) |item| {
        var route = item;
        if (explicit) |protocol| route.model.protocol = protocol;
        model.protocol = route.model.protocol;
        // storedEntry's generic 32768 is for display, not evidence that
        // an arbitrary discovered model has a usable window. Only an exact,
        // compatible offline preset may supply a conservative local fallback.
        model.context_tokens = 0;
        for (catalog.entries) |preset| {
            if (preset.provider == item.provider and preset.model.protocol == model.protocol and
                std.mem.eql(u8, preset.model.name, raw_id))
            {
                model.context_tokens = preset.model.context_tokens;
                break;
            }
        }
        if (metadata.contextFor(cache, route)) |capacity| {
            model.context_tokens = capacity;
            official = officialContext(cache, route, capacity);
        }
        model.reasoning = metadata.entryDeclaration(cache, route);
        model.reasoning_source = .metadata;
        model.reasoning_effort = null;
        model.output_tokens = metadata.outputFor(cache, route);
        model.output_source = .metadata;
    }
    if (patch) |manual| {
        model = manual.apply(model);
        if (entry == null and model.reasoning == null) {
            if (metadata.bailianDeclaration(provider.connection, model)) |declaration| {
                model.reasoning = declaration;
                model.reasoning_source = .metadata;
            }
        }
        if (manual.context_tokens != null) official = false;
    }
    // Codex is a Responses variant selected by provider.
    if (cfg.isCodexProvider(provider.connection) and model.protocol == .auto) model.protocol = .responses;
    // Only the current declaration authorizes auto. An archive is history, not
    // authority to probe a protocol or borrow stale request capabilities.
    if (model.protocol == .auto and explicit == null) return error.UnknownModelProtocol;
    if (model.context_tokens == 0) return error.UnknownModelContext;
    var candidate = config;
    candidate.provider = provider.connection;
    candidate.model = model;
    candidate.selection_pending = false;
    candidate.selected_provider = provider.name;
    try cfg.validate(candidate);
    return .{ .connection = provider.connection, .model = model, .official = official };
}

/// The shared provider/raw-id index is not account identity. Only a successful
/// listing made with this exact Codex login has membership authority for it.
/// Public metadata and ordinary declarations retain their existing semantics.
pub fn ownsCodexDirectory(cache: *const metadata.Cache, provider: cfg.NamedProvider) bool {
    const source = cache.codex_source orelse return false;
    if (!cfg.isCodexProvider(provider.connection) or !metadata.hasDirectory(cache, .openai_codex)) return false;
    const login = provider.connection.codex_oauth orelse return false;
    return std.mem.eql(u8, &source, &metadata.codexSource(provider.name, login.access_token));
}

/// With no bound directory, use only the alias's own model declaration -- no
/// membership, window or protocol from another login. A known own directory
/// can delist a model, including one with a manual capability override.
pub fn suggestionDeclaration(cache: *const metadata.Cache, provider: cfg.NamedProvider, raw_id: []const u8, owns_directory: bool) !?cfg.Model {
    if (cfg.providers.Id.fromUrl(provider.connection.base_url) != .openai_codex) return null;
    if (owns_directory) {
        const row = cache.directory.find(.openai_codex, raw_id) orelse return error.DefaultModelUnavailable;
        if (cache.directory.rows[row].available != true) return error.DefaultModelUnavailable;
        return null; // The normal directory resolution is applicable.
    }
    const patch = provider.patchFor(raw_id) orelse return error.DefaultModelUnavailable;
    var model = patch.apply(.{ .name = raw_id, .protocol = .responses, .context_tokens = 0 });
    if (model.protocol == .auto and cfg.isCodexProvider(provider.connection)) model.protocol = .responses;
    if (model.protocol != .responses) return error.IncompatibleModelProtocol;
    if (model.context_tokens == 0) return error.UnknownModelContext;
    try cfg.validateModel(model);
    return model;
}

pub fn resolveSuggestion(a: Allocator, config: cfg.Config, cache: *const metadata.Cache, provider: cfg.NamedProvider, raw_id: []const u8) !Selection {
    const manual = (try suggestionDeclaration(cache, provider, raw_id, ownsCodexDirectory(cache, provider))) orelse
        return resolve(a, config, cache, provider.name, raw_id, false);
    return .{ .connection = try ownConnection(a, provider.connection), .provider_name = try a.dupe(u8, provider.name), .model = try ownModel(a, manual), .context_official = false };
}

/// Results borrow no movable config/cache storage; allocate in an owned arena.
pub fn resolve(a: Allocator, config: cfg.Config, cache: *const metadata.Cache, provider_name: []const u8, raw_id: []const u8, historical: bool) !Selection {
    const registry = config.registry orelse return error.DefaultProviderUnavailable;
    const provider = registry.find(provider_name) orelse return error.DefaultProviderUnavailable;
    const selected = try resolveOne(config, cache, provider, raw_id, historical);
    return .{
        .connection = try ownConnection(a, selected.connection),
        .model = try ownModel(a, selected.model),
        .provider_name = try a.dupe(u8, provider_name),
        .context_official = selected.official,
    };
}

pub fn apply(config: *cfg.Config, selection: Selection) void {
    config.provider = selection.connection;
    config.model = selection.model;
    config.selected_provider = selection.provider_name;
    config.selection_pending = false;
}

/// Return the context provenance from the very selection applied to the config.
pub fn applyDefault(a: Allocator, config: *cfg.Config, cache: *const metadata.Cache) !bool {
    const registry = config.registry orelse return error.DefaultProviderUnavailable;
    const slash = std.mem.findScalar(u8, registry.default, '/') orelse return error.InvalidDefaultModel;
    const selection = try resolve(a, config.*, cache, registry.default[0..slash], registry.default[slash + 1 ..], false);
    apply(config, selection);
    return selection.context_official;
}

pub fn isUnresolved(err: anyerror) bool {
    return switch (err) {
        error.DefaultProviderUnavailable, error.DefaultModelUnavailable, error.UnknownModelProtocol, error.UnknownModelContext => true,
        else => false,
    };
}
