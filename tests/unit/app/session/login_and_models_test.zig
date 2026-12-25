test "dynamic official IDs select for all providers and reject unknown protocols without probing" {
    const a = std.testing.allocator;
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const home = sandbox.path();
    try writeOfficialMetadataTestConfig(sandbox.tmp.dir, .deepseek);
    var session = try Session.initWithOptions(a, std.testing.io, &sandbox.env, home, .{}, .{});
    defer session.deinit();
    for (legacyMetadataTestProviders) |id| try session.connection().configureProvider(id, "fake-dynamic-key");
    session.metadata_cache.directory_mask = legacyMetadataTestMask;
    for (legacyMetadataTestProviders) |id| {
        const row = try session.metadata_cache.directory.upsert(a, id, "new/vendor-model");
        row.available = true;
        row.tokens = 131072;
        row.protocol = if (id == .deepseek) .chat else .responses;
        const unknown = try session.metadata_cache.directory.upsert(a, id, "new-unknown");
        unknown.available = true;
    }
    const models = try session.buildModels(session.global_config.?.value);
    session.freeDisplayCatalog(session.display_models);
    session.display_models = models;
    var state = session.connection().current();
    try std.testing.expectEqual(@as(usize, 6), state.models.len);
    try std.testing.expectEqual(legacyMetadataTestProviders.len, state.suggestion_models.len);
    for (state.suggestion_models) |model| {
        try std.testing.expect(std.mem.endsWith(u8, model.name, "/new/vendor-model"));
        try std.testing.expect(model.protocol == .chat or model.protocol == .responses);
    }
    for (state.models, 0..) |model, index| {
        try std.testing.expectEqual(model.protocol == .auto, state.model_disabled[index]);
        try std.testing.expectEqual(model.context_tokens == 131072, state.model_context_official[index]);
    }
    for (legacyMetadataTestProviders) |id| {
        const selector = try std.fmt.allocPrint(a, "{s}/new/vendor-model", .{id.slug()});
        defer a.free(selector);
        try session.connection().selectModel(selector);
        try std.testing.expectEqual(id, session.mutableConfig().provider.kind.?);
        try std.testing.expectEqualStrings("new/vendor-model", session.mutableConfig().model.name);
        try std.testing.expectEqual(@as(u32, 131072), session.mutableConfig().model.context_tokens);
        try std.testing.expect(session.active_context_official);
        try session.connection().selectModel("new/vendor-model");
        // Missing presets may be restored from history, but are not new choices.
        for (catalog.entries) |entry| if (entry.provider == id) {
            try std.testing.expectError(error.DefaultModelUnavailable, session.connection().selectModel(entry.selector));
            break;
        };
    }
    const before = session.mutableConfig().model;
    try std.testing.expectError(error.UnknownModelProtocol, session.connection().selectModel("opencode-go/new-unknown"));
    // Raw lookup uses the current provider, not a global raw-ID guess.
    const current_id = session.mutableConfig().provider.kind.?;
    if (current_id != .deepseek) try std.testing.expectError(error.UnknownModelProtocol, session.connection().selectModel("new-unknown"));
    try std.testing.expectEqualStrings(before.name, session.mutableConfig().model.name);
    const current_row = &session.metadata_cache.directory.rows[session.metadata_cache.directory.find(current_id, before.name).?];
    current_row.tokens = 65536;
    current_row.protocol = .chat;
    // A cache change alone cannot recompute any part of the published model rows.
    state = session.connection().current();
    var found_published = false;
    for (state.models, state.model_context_official) |candidate, official| {
        if (std.mem.eql(u8, candidate.name, session.selected_alias.?)) {
            found_published = true;
            try std.testing.expect(official);
            try std.testing.expectEqual(before.context_tokens, candidate.context_tokens);
        }
    }
    try std.testing.expect(found_published);
    try std.testing.expect(state.context_official);
    try std.testing.expectEqual(before.protocol, session.mutableConfig().model.protocol);
    try std.testing.expectEqual(before.context_tokens, state.context_limit);
    try session.connection().configureProvider(current_id, "fake-rotated-dynamic-key");
    try session.connection().selectModel(session.selected_alias.?);
    try std.testing.expectEqual(before.protocol, session.mutableConfig().model.protocol);
    try std.testing.expectEqual(before.context_tokens, session.mutableConfig().model.context_tokens);
    state = session.connection().current();
    try std.testing.expectEqual(before.context_tokens, state.context_limit);
}
test "per-agent status rows are supported before app creation" {
    const a = std.testing.allocator;
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const home = sandbox.path();
    try writeOfficialMetadataTestConfig(sandbox.tmp.dir, .opencode_go);
    var session = try Session.init(a, std.testing.io, &sandbox.env, home, .{});
    defer session.deinit();
    try std.testing.expect(session.app == null);
    try std.testing.expect(!Session.pollModels(&session, false));
    try std.testing.expect(!Session.pollModels(&session, true));
}
test "OpenAI API login saves a separate key without replacing Codex and selects the API model locally" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    try writeSessionTestConfig(fixture.tmp.dir, session_codex_metadata_config);
    var session = try fixture.open(.{});
    defer session.deinit();
    const connection = session.connection();
    try std.testing.expectEqual(metadata.bit(.openai_codex), connection.current().configured_providers);
    try std.testing.expectError(error.AmbiguousApiKey, connection.configureProvider(.openai_codex, "fixture-api-key"));
    try connection.configureProvider(.openai, "fixture-api-key");
    const logged = connection.current();
    try std.testing.expectEqualStrings("chatgpt/gpt-fixture", logged.selection_name.?);
    try std.testing.expectEqual(metadata.bit(.openai_codex) | metadata.bit(.openai), logged.configured_providers);
    try std.testing.expect(session.metadata_job == null and session.codex_job == null);
    var disk = try session.store.loadExisting();
    defer cfg.release(&disk);
    const registry = disk.value.registry.?;
    try std.testing.expectEqualStrings("chatgpt/gpt-fixture", registry.default);
    const api = registry.find("openai").?.connection;
    const codex = registry.find("chatgpt").?.connection;
    try std.testing.expectEqualStrings(ProviderId.openai.baseUrl(), api.base_url);
    try std.testing.expectEqualStrings("fixture-api-key", api.api_key.?);
    try std.testing.expect(api.codex_oauth == null and codex.api_key == null);
    try std.testing.expectEqualStrings("fixture-refresh", codex.codex_oauth.?.refresh_token);
    // A shipped preset is selectable immediately, without polling /models.
    try connection.selectModel("openai/gpt-5.4");
    const active = session.app.?.config.value;
    try std.testing.expectEqualStrings("openai", active.selected_provider.?);
    try std.testing.expectEqualStrings("fixture-api-key", active.provider.api_key.?);
    try std.testing.expect(active.model.protocol == .responses and active.provider.codex_oauth == null);
}
test "Bailian login preserves the default and refreshes only the authenticated DashScope directory" {
    const t = std.testing;
    const Fixture = struct {
        fn fetch(a: std.mem.Allocator, _: metadata.Request, id: ProviderId, key: ?[]const u8) !metadata.Listing {
            if (id != .bailian or !std.mem.eql(u8, key orelse "", "fixture-bailian")) return error.UnexpectedRequest;
            return metadata.parseListing(a,
                \\{"data":[{"id":"qwen-plus"},{"id":"qwen3.8-max"},{"id":"text-embedding-v4"},{"id":"glm-5.3"},{"id":"kimi/kimi-k2.6"},{"id":"deepseek-v4-pro"},{"id":"MiniMax/MiniMax-M4"}]}
            , id);
        }
    };
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    var session = try fixture.open(.{ .auto_refresh_models = true });
    defer session.deinit();
    session.metadata_fetch = Fixture.fetch;
    session.metadata_dev_fetch = MetadataFixture.dev;
    const conn = session.connection();
    try conn.configureProvider(.bailian, "fixture-bailian");
    var disk = try session.store.loadExisting();
    defer cfg.release(&disk);
    const registry = disk.value.registry.?;
    try t.expectEqualStrings("archive/saved", registry.default);
    const provider = registry.find("bailian").?.connection;
    try t.expectEqualStrings(ProviderId.bailian.baseUrl(), provider.base_url);
    try t.expectEqualStrings("fixture-bailian", provider.api_key.?);
    try t.expect(provider.api_key_env.len == 0 and provider.kind == .bailian);
    try t.expect(Session.pollModels(&session, true));
    try t.expectEqual(metadata.bit(.bailian), session.metadata_job.?.requested);
    MetadataFixture.finish(&session);
    try t.expect(Session.pollModels(&session, true));
    try t.expect(session.metadata_refresh.result == .official_updated);
    try t.expectError(error.DefaultModelUnavailable, conn.selectModel("bailian/qwen-max"));
    try conn.selectModel("bailian/qwen3.8-max");
    const active = session.app.?.config.value;
    try t.expectEqualStrings("qwen3.8-max", active.model.name);
    try t.expect(active.model.protocol == .chat and active.model.reasoning != null);
    try t.expectEqualStrings("Bearer fixture-bailian", session.app.?.client.authorization);
    try t.expectEqualDeep(quota.View{ .provider = .bailian, .status = .unsupported }, conn.current().quota);
    try t.expect(conn.current().effort_levels.contains(.xhigh));
    try t.expectEqual(presentation.ReasoningEffort.low, try Session.cycleEffort(&session));
    try conn.setEffort(.xhigh);
    try t.expectEqualStrings("xhigh", session.app.?.config.value.model.reasoning_effort.?);
    const state = conn.current();
    for (state.models, 0..) |choice, i| {
        if (!std.mem.eql(u8, choice.name, "bailian/text-embedding-v4")) continue;
        try t.expect(state.model_disabled[i]);
        break;
    } else return error.MissingDirectoryEntry;
    try t.expectError(error.UnknownModelProtocol, conn.selectModel("bailian/text-embedding-v4"));
    for ([_][]const u8{ "deepseek-v4-pro", "kimi/kimi-k2.6", "MiniMax/MiniMax-M4", "glm-5.3" }) |name| {
        var buf: [128]u8 = undefined;
        try conn.selectModel(try std.fmt.bufPrint(&buf, "bailian/{s}", .{name}));
        try t.expectEqualStrings(name, session.app.?.config.value.model.name);
        try t.expect(conn.current().effort_levels.count() > 1);
    }
    try t.expect(!conn.current().effort_levels.contains(.off));
    try t.expectError(error.UnsupportedReasoningEffort, conn.setEffort(.off));
}

test "Bailian environment key resolves an offline model without sharing it with a lookalike endpoint" {
    const t = std.testing;
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    try writeSessionTestConfig(fixture.tmp.dir,
        \\{"llm":{"default":"work/qwen-plus","providers":{
        \\ "work":{"base_url":"https://dashscope.aliyuncs.com/compatible-mode/v1","api_key_env":"DASHSCOPE_API_KEY"},
        \\ "workspace":{"base_url":"https://ws-123.cn-beijing.maas.aliyuncs.com/compatible-mode/v1","api_key_env":"WORKSPACE_KEY","models":{"qwen-plus":{"protocol":"chat","context_tokens":65536}}},
        \\ "other":{"kind":"bailian","base_url":"https://dashscope.aliyuncs.com.example/compatible-mode/v1"}
        \\}}}
    );
    try fixture.env.put("DASHSCOPE_API_KEY", "fixture-env-key");
    try fixture.env.put("WORKSPACE_KEY", "fixture-workspace-key");
    var session = try fixture.open(.{});
    defer session.deinit();
    const conn = session.connection();
    try t.expectEqualStrings("work/qwen-plus", conn.current().selection_name.?);
    try t.expectEqualStrings("Bearer fixture-env-key", session.app.?.client.authorization);
    try t.expectError(error.DefaultModelUnavailable, conn.selectModel("other/qwen-plus"));
    try t.expectError(error.DefaultModelUnavailable, conn.selectModel("workspace/qwen-flash"));
    try conn.selectModel("workspace/qwen-plus");
    try t.expectEqualStrings("Bearer fixture-workspace-key", session.app.?.client.authorization);
    try t.expect(conn.current().effort_levels.contains(.low));
    try t.expectEqual(presentation.ReasoningEffort.low, try Session.cycleEffort(&session));
    try t.expectEqual(@as(u32, 65536), session.app.?.config.value.model.context_tokens);
    const listing_key = try session.keyFor(.bailian);
    defer t.allocator.free(listing_key);
    try t.expectEqualStrings("fixture-env-key", listing_key);
    try t.expect(session.metadata_job == null);
}

test "OpenRouter official worker claims public listing without copying an inference key" {
    const Fixture = struct {
        fn fetch(_: std.mem.Allocator, _: metadata.Request, id: ProviderId, key: ?[]const u8) !metadata.Listing {
            try std.testing.expect(id == .openrouter and key == null);
            return .{ .directory_mask = metadata.bit(id) };
        }
    };
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var job: MetadataJob = .{
        .allocator = std.testing.allocator,
        .env = &env,
        .io = std.testing.io,
        .fetch = Fixture.fetch,
        .dev_fetch = metadata.fetchDev,
        .requested = metadata.bit(.openrouter) | metadata.bit(.openai),
        .started_ms = @intCast(std.Io.Clock.awake.now(std.testing.io).toMilliseconds()),
    };
    defer job.listing.deinit(std.testing.allocator);
    job.run();
    try std.testing.expectEqual(metadata.bit(.openrouter), job.succeeded);
}

test "OpenRouter login preserves named accounts and selects the entire slash-containing raw ID" {
    const t = std.testing;
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    try writeSessionTestConfig(fixture.tmp.dir,
        \\{"llm":{"default":"chatgpt/saved","providers":{
        \\  "chatgpt":{"kind":"openai_codex","base_url":"https://chatgpt.com/backend-api/codex","codex_oauth":{"access_token":"fixture-access","refresh_token":"fixture-refresh","expires_at_ms":123456789},"models":{"saved":{"protocol":"responses","context_tokens":32768}}},
        \\  "openai":{"kind":"openai","base_url":"https://api.openai.com/v1","api_key_env":"OPENAI_API_KEY"},
        \\  "router-work":{"kind":"openrouter","base_url":"https://openrouter.ai/api/v1","api_key_env":"OPENROUTER_API_KEY"}
        \\}}}
    );
    try fixture.env.put("OPENAI_API_KEY", "fixture-platform");
    var session = try fixture.open(.{});
    defer session.deinit();
    const connection = session.connection();
    const before = metadata.bit(.openai_codex) | metadata.bit(.openai);
    try t.expectEqual(before, connection.current().configured_providers);
    const selector = "router-work/openai/gpt-4o-mini";
    try t.expectError(error.ApiKeyNotFound, connection.selectModel(selector));
    try t.expectError(error.ApiKeyNotFound, session.keyFor(.openrouter));
    try connection.configureProvider(.openrouter, "fixture-router");
    const logged = connection.current();
    try t.expectEqual(before | metadata.bit(.openrouter), logged.configured_providers);
    try t.expectEqualStrings("chatgpt/saved", logged.selection_name.?);
    for (logged.models, logged.model_disabled) |model, disabled| {
        if (std.mem.eql(u8, model.name, selector)) {
            try t.expect(!disabled);
            break;
        }
    } else return error.MissingOpenRouterCandidate;
    var disk = try session.store.loadExisting();
    defer cfg.release(&disk);
    const registry = disk.value.registry.?;
    try t.expectEqualStrings("chatgpt/saved", registry.default);
    try t.expect(registry.find("openrouter") == null);
    try t.expectEqualStrings("fixture-router", registry.find("router-work").?.connection.api_key.?);
    try t.expectEqualStrings("fixture-refresh", registry.find("chatgpt").?.connection.codex_oauth.?.refresh_token);
    try connection.selectModel(selector);
    try t.expectEqualStrings(selector, connection.current().selection_name.?);
    const active = session.app.?.config.value;
    try t.expectEqualStrings("openai/gpt-4o-mini", active.model.name);
    try t.expectEqualStrings(ProviderId.openrouter.baseUrl(), active.provider.base_url);
    try t.expect(active.model.protocol == .chat and active.provider.codex_oauth == null);
    try t.expectEqualStrings("Bearer fixture-router", session.app.?.client.authorization);
    // The same suffix is a different, fully qualified choice on the direct provider.
    try connection.selectModel("openai/gpt-4o-mini");
    try t.expectEqualStrings("gpt-4o-mini", session.app.?.config.value.model.name);
    try t.expectEqualStrings("Bearer fixture-platform", session.app.?.client.authorization);
    try t.expect(session.metadata_job == null and session.codex_job == null and !session.app.?.journal.started);
}
test "login refresh opt out remains offline and explicit profiles survive availability filtering" {
    const a = std.testing.allocator;
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const home = sandbox.path();
    try writeOfficialMetadataTestConfig(sandbox.tmp.dir, .opencode_go);
    var session = try Session.init(a, std.testing.io, &sandbox.env, home, .{});
    defer session.deinit();
    try session.connection().configureProvider(.opencode_go, "fake-go-offline");
    try std.testing.expect(!Session.pollModels(&session, true));
    try std.testing.expect(session.metadata_job == null and session.metadata_login_pending == 0);
    for (session.metadata_cache.directory.rows[0..session.metadata_cache.directory.count]) |*row| {
        if (row.provider == .opencode_go) row.available = false;
    }
    session.metadata_cache.directory_mask = metadata.bit(.opencode_go);
    var explicit = try cfg.parse(a,
        \\{"llm":{"default":"opencode-go/kimi-k3","providers":{"opencode-go":{"base_url":"https://opencode.ai/zen/go/v1","kind":"opencode_go","models":{"kimi-k3":{"context_tokens":65536,"protocol":"chat"}}}}}}
    );
    defer cfg.release(&explicit);
    // An explicit registry patch remains selectable after the official source
    // marks every preset unavailable; opting out must still launch no fetch.
    const choices = try session.buildModels(explicit.value);
    defer session.freeDisplayCatalog(choices);
    const models = choices.items(.model);
    try std.testing.expectEqual(@as(usize, 1), models.len);
    try std.testing.expectEqualStrings("opencode-go/kimi-k3", models[0].name);
    try std.testing.expectEqual(@as(u32, 65536), models[0].context_tokens);
}
test "display candidates own names and explicit wires across cache and config replacement" {
    const a = std.testing.allocator;
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const home = sandbox.path();
    try writeOfficialMetadataTestConfig(sandbox.tmp.dir, .opencode_go);
    var session = try Session.initWithOptions(a, std.testing.io, &sandbox.env, home, .{}, .{});
    defer session.deinit();
    try session.connection().configureProvider(.opencode_go, "fake-owned-display-key");
    session.metadata_cache.directory_mask = metadata.bit(.opencode_go);
    const row = try session.metadata_cache.directory.upsert(a, .opencode_go, "owned-cache-name");
    row.available = true;
    row.protocol = .chat;
    var profile_name = "owned-profile".*;
    var effort = "high".*;
    var wire = "custom-wire".*;
    var global = session.global_config.?.value;
    // Deliberately stack-backed registry declaration: buildModels must own its
    // published names and wire strings, just as for a released config arena.
    global.registry = .{ .default = "opencode-go/owned-profile", .providers = &.{.{
        .name = "opencode-go",
        .connection = catalog.connection(.opencode_go),
        .models = &.{.{ .name = &profile_name, .patch = .{
            .context_tokens = 32768,
            .protocol = .chat,
            .reasoning_effort = &effort,
            .reasoning = .{ .map = .{ .high = &wire } },
        } }},
    }} };
    const choices = try session.buildModels(global);
    defer session.freeDisplayCatalog(choices);
    const models = choices.items(.model);
    try std.testing.expectEqual(@as(usize, 2), models.len);
    // A movable Session/cache and a released config arena are equivalent to
    // replacing these backing bytes. Published rows must own separate storage.
    @memset(session.metadata_cache.directory.names, 'X');
    profile_name[0] = 'X';
    effort[0] = 'X';
    wire[0] = 'X';
    try std.testing.expectEqualStrings("opencode-go/owned-cache-name", models[1].name);
    try std.testing.expectEqualStrings("opencode-go/owned-profile", models[0].name);
    try std.testing.expectEqualStrings("high", models[0].reasoning_effort.?);
    try std.testing.expectEqualStrings("custom-wire", models[0].reasoning.?.map.high.?);
}
test "raw explicit profile hides only the same provider dynamic identity" {
    const a = std.testing.allocator;
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const home = sandbox.path();
    try writeOfficialMetadataTestConfig(sandbox.tmp.dir, .opencode_go);
    var session = try Session.initWithOptions(a, std.testing.io, &sandbox.env, home, .{}, .{});
    defer session.deinit();
    try session.connection().configureProvider(.opencode_go, "fake-go-profile-key");
    try session.connection().configureProvider(.opencode_zen, "fake-zen-profile-key");
    session.metadata_cache.directory_mask = metadata.bit(.opencode_go) | metadata.bit(.opencode_zen);
    for ([_]ProviderId{ .opencode_go, .opencode_zen }) |id| {
        const row = try session.metadata_cache.directory.upsert(a, id, "shared-profile");
        row.available = true;
        row.protocol = .chat;
        row.tokens = 32768;
    }
    var explicit = try cfg.parse(a,
        \\{"llm":{"default":"opencode-go/shared-profile","providers":{"opencode-go":{"base_url":"https://opencode.ai/zen/go/v1","kind":"opencode_go","models":{"shared-profile":{"context_tokens":32768,"protocol":"chat"}}},"opencode-zen":{"base_url":"https://opencode.ai/zen/v1","kind":"opencode_zen"}}}}
    );
    defer cfg.release(&explicit);
    const choices = try session.buildModels(explicit.value);
    defer session.freeDisplayCatalog(choices);
    const models = choices.items(.model);
    // Same raw ID and capacity. Only the first alias has an explicit override.
    try std.testing.expectEqualSlices(bool, &.{ false, true }, choices.items(.context_official));
    try std.testing.expectEqual(@as(usize, 2), models.len);
    try std.testing.expectEqualStrings("opencode-go/shared-profile", models[0].name);
    try std.testing.expectEqualStrings("opencode-zen/shared-profile", models[1].name);
}
test "explicit user reasoning overrides metadata and survives default persistence" {
    const a = std.testing.allocator;
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const home = sandbox.path();
    try writeOfficialMetadataTestConfig(sandbox.tmp.dir, .opencode_go);
    var source = try Session.initWithOptions(a, std.testing.io, &sandbox.env, home, .{}, .{});
    defer source.deinit();
    // A manual registry patch is explicit; value/name similarity to metadata must not erase it.
    var parsed = try cfg.parse(a,
        \\{"llm":{"default":"opencode-go/gpt-6-luna","providers":{"opencode-go":{"base_url":"https://opencode.ai/zen/go/v1","kind":"opencode_go","models":{"gpt-6-luna":{"protocol":"responses","context_tokens":32768,"reasoning_effort":"high","reasoning":{"map":{"high":"user-intensive"}}}}}}}}
    );
    defer cfg.release(&parsed);
    _ = try model_resolver.applyDefault(parsed.arena.allocator(), &parsed.value, &source.metadata_cache);
    var config = parsed.value;
    source.metadata_cache.directory_mask |= metadata.bit(.opencode_go);
    const row = try source.metadata_cache.directory.upsert(a, .opencode_go, "gpt-6-luna");
    row.available = true;
    row.protocol = .responses;
    row.dev_present = true;
    row.dev_protocol = .responses;
    row.reasoning = try @import("model_directory.zig").Profile.from(.{ .map = .{ .low = "low" } });
    row.dev_reasoning = try @import("model_directory.zig").Profile.from(.{ .map = .{ .max = "max" } });
    source.applyReasoningMetadata(&config);
    try std.testing.expectEqual(cfg.ReasoningSource.explicit, config.model.reasoning_source);
    try std.testing.expectEqualStrings("user-intensive", source.capabilitiesFor(config).wire("high").effort.?);
    const persisted = config.model.persisted();
    try std.testing.expectEqualStrings("user-intensive", persisted.reasoning.?.map.high.?);
    try std.testing.expectEqualStrings("high", persisted.reasoning_effort.?);
    var clone = try cfg.clone(a, config);
    defer cfg.release(&clone);
    try std.testing.expectEqualStrings("user-intensive", clone.value.model.reasoning.?.map.high.?);
}
test "derived reasoning stays frozen and foreign profiles cannot revive it after refresh or restart" {
    const a = std.testing.allocator;
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const home = sandbox.path();
    try writeOfficialMetadataTestConfig(sandbox.tmp.dir, .opencode_go);
    var source = try Session.initWithOptions(a, std.testing.io, &sandbox.env, home, .{}, .{});
    defer source.deinit();
    try source.connection().configureProvider(.opencode_go, "fake-provenance-go");
    var listing = try metadata.parseDev(a, @embedFile("models_dev_fixture.json"));
    defer listing.deinit(a);
    source.metadata_cache.deinit(a);
    source.metadata_cache = try metadata.commit(&source.store.root, 0, listing);
    try source.connection().selectModel("opencode-go/gpt-6-luna");
    try source.connection().setEffort(.max);
    try std.testing.expectEqual(cfg.ReasoningSource.metadata, source.app.?.config.value.model.reasoning_source);
    try std.testing.expectEqualStrings("max", source.app.?.config.value.model.reasoning.?.map.max.?);
    // A rejected preference write must not clear the active derived effort/map.
    const preference = try sandbox.tmp.dir.readFileAlloc(std.testing.io, ".thin/config.json", a, .limited(65536));
    defer a.free(preference);
    try sandbox.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".thin/config.json", .data = "{}" });
    if (source.connection().setEffort(.low)) |_| return error.ExpectedPreferenceFailure else |_| {}
    try std.testing.expectEqualStrings("max", source.app.?.config.value.model.reasoning_effort.?);
    try std.testing.expectEqualStrings("max", source.app.?.config.value.model.reasoning.?.map.max.?);
    try sandbox.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".thin/config.json", .data = preference });
    {
        var disk = try source.store.loadExisting();
        defer cfg.release(&disk);
        try std.testing.expectEqualStrings("opencode-go/gpt-6-luna", disk.value.registry.?.default);
        // The derived profile must not be materialized as a manual disk patch.
        try std.testing.expect(disk.value.registry.?.find("opencode-go").?.patchFor("gpt-6-luna") == null);
        try std.testing.expect(disk.value.model.reasoning == null and disk.value.model.reasoning_effort == null);
    }
    const foreign_only =
        \\{"opencode-go":{"npm":"@ai-sdk/openai-compatible","models":{"gpt-6-luna":{"reasoning":true,"provider":{"npm":"@ai-sdk/openai"}}}},"one":{"npm":"@ai-sdk/openai","models":{"gpt-6-luna":{"reasoning_options":[{"type":"effort","values":["high"]}]}}},"two":{"npm":"@ai-sdk/openai","models":{"gpt-6-luna":{"reasoning_options":[{"type":"effort","values":["high"]}]}}}}
    ;
    var foreign_listing = try metadata.parseDev(a, foreign_only);
    defer foreign_listing.deinit(a);
    source.metadata_cache.deinit(a);
    source.metadata_cache = try metadata.commit(&source.store.root, 0, foreign_listing);
    const public_row = LayeredMetadataFixture.row(&source.metadata_cache.directory, .opencode_go, "gpt-6-luna");
    try std.testing.expect(public_row.dev_present and public_row.dev_reasoning == null);
    {
        var candidate_arena = std.heap.ArenaAllocator.init(a);
        defer candidate_arena.deinit();
        var candidate = source.global_config.?.value;
        model_resolver.apply(&candidate, try model_resolver.resolve(candidate_arena.allocator(), candidate, &source.metadata_cache, "opencode-go", "gpt-6-luna", false));
        try std.testing.expect(!source.capabilitiesFor(candidate).known);
    }
    // Until an explicit selection, the active runtime retains its frozen map.
    try std.testing.expect(source.capabilitiesFor(source.app.?.config.value).known);
    try std.testing.expectEqualStrings("max", source.app.?.config.value.model.reasoning.?.map.max.?);
    try source.connection().selectModel("opencode-go/gpt-6-luna");
    const model = source.app.?.config.value.model;
    try std.testing.expect(model.reasoning == null and model.reasoning_effort == null);
    try std.testing.expectEqual(presentation.ReasoningEffort.max, source.preferred_effort.?);
    for ([_]@import("../core/protocol.zig").Purpose{ .normal, .summary }) |purpose| {
        var base = @import("../tests/adapter_test_support.zig").request(.responses);
        base.purpose = purpose;
        const request = @import("../core/runtime.zig").withReasoning(source.app.?.config.value, base);
        try std.testing.expect(request.reasoning_effort == null and request.thinking == null);
    }
    {
        var again = try Session.initWithOptions(a, std.testing.io, &sandbox.env, home, .{}, .{});
        defer again.deinit();
        try std.testing.expect(!again.capabilitiesFor(again.mutableConfig().*).known);
        try std.testing.expect(again.mutableConfig().model.reasoning == null);
        try std.testing.expect(again.mutableConfig().model.reasoning_effort == null);
        try std.testing.expectEqual(presentation.ReasoningEffort.max, again.preferred_effort.?);
    }
    // Former preset maps (including Luna/Zen) also stay unknown with no source.
    source.metadata_cache.deinit(a);
    source.metadata_cache = .{};
    for (catalog.entries) |entry| {
        const config: cfg.Config = .{ .provider = catalog.connection(entry.provider), .model = entry.model };
        if (entry.provider == .bailian) {
            // Bailian publishes effort support separately from the ID list.
            const route = @import("../core/bailian.zig").find(entry.model.name).?;
            const expected = route.control.declaration();
            try std.testing.expectEqualDeep(expected, metadata.entryDeclaration(&source.metadata_cache, entry));
            try std.testing.expectEqual(expected != null, source.capabilitiesFor(config).known);
            var foreign = config;
            foreign.provider.base_url = "https://dashscope.aliyuncs.com.example/compatible-mode/v1";
            try std.testing.expect(!source.capabilitiesFor(foreign).known);
        } else {
            try std.testing.expect(!source.capabilitiesFor(config).known);
            try std.testing.expect(metadata.entryDeclaration(&source.metadata_cache, entry) == null);
        }
    }
}
test "provider reasoning source Go ignores legacy official effort" {
    const a = std.testing.allocator;
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const home = sandbox.path();
    try writeOfficialMetadataTestConfig(sandbox.tmp.dir, .opencode_go);
    var session = try Session.init(a, std.testing.io, &sandbox.env, home, .{});
    defer session.deinit();

    const entry = catalog.find("opencode-go/gpt-6-luna").?;
    const config: cfg.Config = .{ .provider = catalog.connection(.opencode_go), .model = entry.model };
    session.metadata_cache.directory_mask |= metadata.bit(.opencode_go);
    const row = try session.metadata_cache.directory.upsert(a, .opencode_go, "gpt-6-luna");
    row.available = true;
    row.protocol = .responses;
    row.reasoning = try @import("model_directory.zig").Profile.from(.{ .format = .standard, .map = .{ .low = "low", .high = "high" } });
    try std.testing.expect(!session.capabilitiesFor(config).known);
    // Go uses public data even if a legacy official profile is present.
    row.dev_present = true;
    row.dev_protocol = .responses;
    row.dev_reasoning = try @import("model_directory.zig").Profile.from(.{ .format = .standard, .map = .{ .low = "low", .max = "max", .off = "none" } });
    const fallback = session.capabilitiesFor(config);
    try std.testing.expectEqualStrings("low", fallback.map.low.?);
    try std.testing.expectEqualStrings("max", fallback.map.max.?);
    try std.testing.expectEqualStrings("none", fallback.map.off.?);
    row.dev_reasoning = null;
    try std.testing.expect(!session.capabilitiesFor(config).known); // Missing metadata stays unknown.
}

test "Bailian workspace login scopes refresh, cache, offline thinking and re-selection" {
    const t = std.testing;
    const Fixture = struct {
        fn fetch(a: std.mem.Allocator, req: metadata.Request, id: ProviderId, key: ?[]const u8) !metadata.Listing {
            if (id != .bailian or !std.mem.eql(u8, key orelse "", "fixture-space") or
                !std.mem.eql(u8, req.workspace.id(), "llm-123")) return error.UnexpectedRequest;
            return metadata.parseListing(a,
                \\{"data":[{"id":"qwen-plus"},{"id":"work-only"}]}
            , id);
        }
    };
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    var session = try fixture.open(.{ .auto_refresh_models = true });
    defer session.deinit();
    session.metadata_fetch = Fixture.fetch;
    const conn = session.connection();
    const workspace = try cfg.providers.BailianWorkspace.parse("llm-123");
    try conn.configureProviderAt(.bailian, "fixture-space", workspace);
    var disk = try session.store.loadExisting();
    defer cfg.release(&disk);
    const provider = disk.value.registry.?.find("bailian").?.connection;
    const url = "https://llm-123.cn-beijing.maas.aliyuncs.com/compatible-mode/v1";
    try t.expectEqualStrings(url, provider.base_url);
    try t.expectEqualStrings("fixture-space", provider.api_key.?);
    try conn.selectModel("bailian/qwen-plus");
    try t.expectEqualStrings(url, conn.current().base_url);
    try t.expectEqual(presentation.ReasoningEffort.low, try Session.cycleEffort(&session));
    try t.expect(Session.pollModels(&session, true));
    MetadataFixture.finish(&session);
    try t.expect(Session.pollModels(&session, true));
    try t.expect(session.metadata_refresh.result == .official_updated);
    try t.expectEqualDeep(workspace, session.metadata_cache.workspace);
    try t.expectError(error.DefaultModelUnavailable, conn.selectModel("bailian/glm-5.3"));
    try conn.configureProvider(.bailian, "fixture-public");
    try t.expectEqualStrings(url, conn.current().base_url);
    for (conn.current().models) |item| try t.expect(!std.mem.eql(u8, item.name, "bailian/work-only"));
    try conn.selectModel("bailian/qwen-plus");
    try t.expectEqualStrings(ProviderId.bailian.baseUrl(), conn.current().base_url);
    try t.expectEqualStrings("Bearer fixture-public", session.app.?.client.authorization);
    try conn.selectModel("bailian/glm-5.3");
}

test "Bailian login updates and refreshes the requested workspace without repurposing the active alias" {
    const t = std.testing;
    const Fixture = struct {
        fn fetch(a: std.mem.Allocator, req: metadata.Request, id: ProviderId, key: ?[]const u8) !metadata.Listing {
            if (id != .bailian or !std.mem.eql(u8, key orelse "", "new-private") or
                !std.mem.eql(u8, req.workspace.id(), "llm-b")) return error.UnexpectedRequest;
            return metadata.parseListing(a, "{\"data\":[{\"id\":\"glm-5.3\"}]}", id);
        }
    };
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    try writeSessionTestConfig(fixture.tmp.dir,
        \\{"llm":{"default":"personal/qwen-plus","providers":{
        \\ "personal":{"base_url":"https://dashscope.aliyuncs.com/compatible-mode/v1","api_key":"keep-public"},
        \\ "office":{"base_url":"https://llm-b.cn-beijing.maas.aliyuncs.com/compatible-mode/v1","kind":"bailian","api_key":"old-private"}
        \\}}}
    );
    var session = try fixture.open(.{ .auto_refresh_models = true });
    defer session.deinit();
    session.metadata_fetch = Fixture.fetch;
    const conn = session.connection();
    try conn.configureProviderAt(.bailian, "new-private", try cfg.providers.BailianWorkspace.parse("llm-b"));
    var disk = try session.store.loadExisting();
    defer cfg.release(&disk);
    const registry = disk.value.registry.?;
    try t.expectEqualStrings("personal/qwen-plus", registry.default);
    try t.expectEqualStrings("keep-public", registry.find("personal").?.connection.api_key.?);
    try t.expectEqualStrings(ProviderId.bailian.baseUrl(), registry.find("personal").?.connection.base_url);
    try t.expectEqualStrings("new-private", registry.find("office").?.connection.api_key.?);
    try t.expectEqualStrings("Bearer keep-public", session.app.?.client.authorization);
    try t.expect(Session.pollModels(&session, true));
    MetadataFixture.finish(&session);
    try t.expect(Session.pollModels(&session, true));
    try t.expectEqual(@as(usize, 1), session.metadata_cache.directory.count);
    try t.expectEqualStrings("llm-b", session.metadata_cache.workspace.id());
    try conn.selectModel("office/glm-5.3");
    try t.expectEqualStrings("Bearer new-private", session.app.?.client.authorization);
    try conn.selectModel("personal/qwen-plus");
    try t.expectEqualStrings("Bearer keep-public", session.app.?.client.authorization);
    const key = try session.keyFor(.bailian);
    defer t.allocator.free(key);
    try t.expectEqualStrings("keep-public", key);

    // A third workspace gets its own built-in slot without changing either alias.
    try conn.configureProviderAt(.bailian, "new-third", try cfg.providers.BailianWorkspace.parse("llm-c"));
    var latest = try session.store.loadExisting();
    defer cfg.release(&latest);
    const aliases = latest.value.registry.?;
    try t.expectEqualStrings("keep-public", aliases.find("personal").?.connection.api_key.?);
    try t.expectEqualStrings("new-private", aliases.find("office").?.connection.api_key.?);
    try t.expectEqualStrings("new-third", aliases.find("bailian").?.connection.api_key.?);
    try t.expectEqualStrings("llm-c", session.metadataWorkspace().id());
}

test "Bailian pending selection cannot be activated on a different workspace by logging in" {
    const t = std.testing;
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    try writeSessionTestConfig(fixture.tmp.dir,
        \\{"llm":{"default":"bailian/qwen-plus","providers":{
        \\ "bailian":{"base_url":"https://dashscope.aliyuncs.com/compatible-mode/v1","kind":"bailian"}
        \\}}}
    );
    var session = try fixture.open(.{});
    defer session.deinit();
    try t.expect(session.app == null and !session.mutableConfig().selection_pending);
    const conn = session.connection();
    try conn.configureProviderAt(.bailian, "new-workspace", try cfg.providers.BailianWorkspace.parse("llm-next"));
    try t.expect(session.app == null);
    try conn.selectModel("bailian/qwen-plus");
    try t.expectEqualStrings("https://llm-next.cn-beijing.maas.aliyuncs.com/compatible-mode/v1", conn.current().base_url);
    try t.expectEqualStrings("Bearer new-workspace", session.app.?.client.authorization);
}

test "logout drops the live and saved key, preserves history and reconnects on login" {
    const t = std.testing;
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    var session = try fixture.open(.{});
    defer session.deinit();
    const conn = session.connection();
    try conn.configure("fake-original");
    try seedSessionTestHistory(&session);
    const app = session.app.?;
    try conn.configureProvider(.deepseek, "fake-unrelated");
    try conn.logout("archive");
    try t.expect(conn.current().runtime == null);
    try t.expectEqual(.login_required, conn.current().settings_notice.?.kind);
    try t.expectEqualStrings("archive/saved", conn.current().selection_name.?);
    try t.expectEqualStrings("deepseek", conn.current().model_providers[0].name);
    try t.expectEqual(@as(usize, 1), conn.current().model_providers.len);
    try t.expectEqual(@as(usize, 0), app.client.authorization.len);
    try t.expect(app.config.value.provider.api_key == null);
    try t.expectError(error.Unavailable, session.beginOwnerTask());
    try t.expectError(error.ApiKeyNotFound, conn.selectModel("archive/saved"));
    try t.expectError(error.ApiKeyNotFound, conn.logout("archive"));
    try expectSessionTestHistory(&session);
    {
        var disk = try session.store.loadExisting();
        defer cfg.release(&disk);
        const registry = disk.value.registry.?;
        try t.expectEqualStrings("archive/saved", registry.default);
        try t.expect(registry.find("archive").?.connection.api_key == null);
        try t.expectEqualStrings("fake-unrelated", registry.find("deepseek").?.connection.api_key.?);
        try t.expectEqual(@as(usize, 2), registry.find("archive").?.models.len);
    }
    try conn.configure("fake-next");
    try t.expect(conn.current().runtime == &app.runtime and conn.current().settings_notice == null);
    try t.expectEqualStrings("Bearer fake-next", app.client.authorization);
    try expectSessionTestHistory(&session);
    try session.beginOwnerTask();
    session.finishOwnerTask();
}

test "logout unlinks just one environment key reference and supports switching providers" {
    const t = std.testing;
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    try fixture.env.put("SESSION_TEST_KEY", "fake-shared");
    var session = try fixture.open(.{});
    defer session.deinit();
    const conn = session.connection();
    try conn.logout("archive");
    try t.expectEqualStrings("fake-shared", fixture.env.get("SESSION_TEST_KEY").?);
    try t.expect(conn.current().runtime == null);
    try conn.selectModel("other/other");
    try t.expect(conn.current().runtime != null);
    try t.expectEqualStrings("Bearer fake-shared", session.app.?.client.authorization);
    var disk = try session.store.loadExisting();
    defer cfg.release(&disk);
    try t.expectEqualStrings("", disk.value.registry.?.find("archive").?.connection.api_key_env);
    try t.expectEqualStrings("SESSION_TEST_KEY", disk.value.registry.?.find("other").?.connection.api_key_env);
}

test "logout restores the image connection on sign-in with its current proxy and independent key" {
    const t = std.testing;
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    try writeSessionTestConfig(fixture.tmp.dir, proxy_helper_config);
    try fixture.env.put("PROXY_IMG_KEY", "fake-img-key");
    var session = try fixture.open(.{});
    defer session.deinit();
    const conn = session.connection();
    const app = session.app.?;
    const primary = app.client.authorization.ptr;
    try proxyToggle(&session, "img/deepseek-flash", true);
    try conn.logout("img");
    try t.expect(app.image_client == null);
    try t.expectEqualStrings("img/deepseek-flash", conn.current().image_model.?);
    try conn.configureProvider(.deepseek, "fake-img-next");
    try t.expect(app.image_client != null);
    try t.expectEqualStrings("fake-img-next", app.image_client.?.key);
    try t.expectEqualStrings("http://127.0.0.1:18080", app.image_client.?.transport.route.proxy_url.?);
    try t.expect(app.client.authorization.ptr == primary);

    try conn.logout("main");
    try conn.configure("fake-main-next");
    try t.expectEqualStrings("Bearer fake-main-next", app.client.authorization);
    try t.expectEqualStrings("fake-img-next", app.image_client.?.key);
    try t.expectEqualStrings("http://127.0.0.1:18080", app.image_client.?.transport.route.proxy_url.?);
}

test "logout separates OAuth and API credentials and resets quota only for the selected alias" {
    const t = std.testing;
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    try writeSessionTestConfig(fixture.tmp.dir, session_codex_metadata_config);
    var session = try fixture.open(.{});
    defer session.deinit();
    const conn = session.connection();
    const before = session.quota_binding;
    try conn.configureProvider(.openai, "fake-api");
    try conn.logout("openai");
    try t.expect(conn.current().runtime != null and session.app.?.client.codex_source != null);
    try t.expectEqual(before, session.quota_binding);
    try t.expectEqual(metadata.bit(.openai_codex), conn.current().configured_providers);
    try conn.logout("chatgpt");
    try t.expect(conn.current().runtime == null and session.app.?.client.codex_source == null);
    try t.expect(session.quota_binding != before and conn.current().quota.provider == null);
    try t.expectEqual(@as(u8, 0), conn.current().configured_providers);
    var disk = try session.store.loadExisting();
    defer cfg.release(&disk);
    try t.expect(disk.value.provider.codex_oauth == null);
    try t.expect(disk.value.registry.?.find("chatgpt").?.connection.codex_oauth == null);
    try t.expectEqualStrings("chatgpt/gpt-fixture", disk.value.registry.?.default);

    // Simulate the browser worker's commit with discovery kept offline.
    const Offline = struct {
        fn acquire(_: ?*anyopaque, _: std.mem.Allocator, _: []const u8, _: ?*const p.Cancellation, _: u32) !codex_auth.RequestCredential {
            return error.FixtureOffline;
        }
    };
    session.metadata_codex_source = .{ .acquire_fn = Offline.acquire };
    session.metadata_dev_fetch = MetadataFixture.dev;
    try writeSessionTestConfig(fixture.tmp.dir, session_codex_metadata_config);
    session.reloadCodexLogin();
    try t.expect(conn.current().runtime != null and session.app.?.client.codex_source != null);
    try t.expect(conn.current().settings_notice == null);
    try t.expectEqual(metadata.bit(.openai_codex), conn.current().configured_providers);
}

test "logout before model selection removes only the chosen alias" {
    const t = std.testing;
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    var session = try fixture.open(.{});
    defer session.deinit();
    const conn = session.connection();
    try conn.configureProvider(.deepseek, "fake-setup");
    try t.expect(session.app == null and conn.current().model_providers.len == 1);
    try conn.logout(conn.current().model_providers[0].name);
    try t.expect(session.app == null and conn.current().model_providers.len == 0);
    try t.expect(session.pending.?.value.registry.?.find("deepseek").?.connection.api_key == null);
    try conn.configure("fake-archive");
    try t.expectEqualStrings("archive/saved", conn.current().selection_name.?);
}

test "logout fails closed for busy owners, unknown providers and concurrent credential changes" {
    const t = std.testing;
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    var session = try fixture.open(.{});
    defer session.deinit();
    const conn = session.connection();
    try conn.configure("fake-initial");
    try t.expectError(error.UnknownProvider, conn.logout("missing"));
    try session.beginOwnerTask();
    try t.expectError(error.Busy, conn.logout("archive"));
    session.finishOwnerTask();
    var other = try fixture.open(.{});
    defer other.deinit();
    try other.connection().configure("fake-edited");
    try t.expectError(error.AuthVersionConflict, conn.logout("archive"));
    try t.expect(conn.current().runtime != null);
    try t.expectEqualStrings("Bearer fake-initial", session.app.?.client.authorization);
    var disk = try other.store.loadExisting();
    defer cfg.release(&disk);
    try t.expectEqualStrings("fake-edited", disk.value.provider.api_key.?);
}
