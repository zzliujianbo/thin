test "explicit raw and qualified profiles override dynamic rows including explicit auto" {
    const a = std.testing.allocator;
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const home = sandbox.path();
    try writeSessionTestConfig(sandbox.tmp.dir,
        \\{"llm":{"default":"opencode-go/minimax-m2.7","providers":{"opencode-go":{"base_url":"https://opencode.ai/zen/go/v1","kind":"opencode_go","models":{"raw-override":{"context_tokens":32768,"protocol":"auto"},"qualified-override":{"context_tokens":32768,"protocol":"chat"}}}}}}
    );
    var session = try Session.initWithOptions(a, std.testing.io, &sandbox.env, home, .{}, .{});
    defer session.deinit();
    try session.connection().configureProvider(.opencode_go, "fake-explicit-key");
    session.metadata_cache.directory_mask = metadata.bit(.opencode_go);
    for ([_][]const u8{ "raw-override", "qualified-override", "visible-unknown" }) |name| {
        const row = try session.metadata_cache.directory.upsert(a, .opencode_go, name);
        row.available = true;
    }
    const choices = try session.buildModels(session.global_config.?.value);
    defer session.freeDisplayCatalog(choices);
    const models = choices.items(.model);
    try std.testing.expectEqual(@as(usize, 3), models.len);
    try std.testing.expectEqualStrings("opencode-go/raw-override", models[0].name);
    try std.testing.expectEqualStrings("opencode-go/qualified-override", models[1].name);
    try std.testing.expectEqualStrings("opencode-go/visible-unknown", models[2].name);
    // Explicit auto is enabled by its own patch; the discovered unknown row is disabled.
    const old_models = session.display_models;
    session.display_models = choices;
    const state = session.connection().current();
    const flags_match = std.mem.eql(bool, &.{ false, false, true }, state.model_disabled);
    session.display_models = old_models;
    try std.testing.expect(flags_match);
    try session.connection().selectModel("opencode-go/qualified-override");
    try std.testing.expectEqual(@import("../core/protocol.zig").Protocol.chat, session.mutableConfig().model.protocol);
}
test "new raw custom model never inherits the previous model output capability" {
    const a = std.testing.allocator;
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const home = sandbox.path();
    try writeSessionTestConfig(sandbox.tmp.dir,
        \\{"llm":{"default":"custom/previous","providers":{"custom":{"base_url":"https://custom.invalid/v1","models":{"previous":{"protocol":"chat","context_tokens":131072,"output_tokens":65536},"custom-next":{"protocol":"chat","context_tokens":131072},"custom-declared":{"protocol":"chat","context_tokens":131072,"output_tokens":4096}}}}}}
    );
    var session = try Session.initWithOptions(a, std.testing.io, &sandbox.env, home, .{}, .{});
    defer session.deinit();
    try std.testing.expectEqual(@as(?u32, 65536), session.mutableConfig().model.output_tokens);
    try session.connection().selectModel("custom-next");
    try std.testing.expect(session.mutableConfig().model.output_tokens == null);
    try session.connection().selectModel("custom-declared");
    try std.testing.expectEqual(@as(?u32, 4096), session.mutableConfig().model.output_tokens);
    try std.testing.expectEqual(.explicit, session.mutableConfig().model.output_source);
}
test "pending auth retains trusted derived map while saving only cache backed defaults" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(std.testing.io, &path)];
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    try writeOfficialMetadataTestConfig(tmp.dir, .deepseek);
    var source = try Session.initWithOptions(a, std.testing.io, &env, home, .{}, .{});
    defer source.deinit();
    var listing: metadata.Listing = .{};
    defer listing.deinit(a);
    listing.directory_mask = metadata.bit(.deepseek);
    const row = try listing.directory.upsert(a, .deepseek, "deepseek-flash");
    row.available = true;
    row.protocol = .chat;
    row.reasoning = try @import("model_directory.zig").Profile.from(.{ .format = .deepseek, .map = .{ .off = "off", .low = "low", .high = "high", .max = "max" } });
    source.metadata_cache.deinit(a);
    source.metadata_cache = try metadata.commit(&source.store.root, metadata.bit(.deepseek), listing);
    // Cache publication alone does not rewrite the pending resolved snapshot;
    // confirm the qualified candidate through the real new-selection path.
    try source.connection().selectModel("deepseek/deepseek-flash");
    try source.connection().setEffort(.max);
    try source.connection().configure("fake-derived-pending-auth");
    try std.testing.expectEqualStrings("max", source.app.?.config.value.model.reasoning_effort.?);
    try std.testing.expectEqual(cfg.ReasoningSource.metadata, source.app.?.config.value.model.reasoning_source);
    const request = @import("../core/runtime.zig").withReasoning(source.app.?.config.value, @import("../tests/adapter_test_support.zig").request(.chat));
    try std.testing.expectEqualStrings("max", request.reasoning_effort.?);
    try std.testing.expect(request.thinking.?);
    var disk = try source.store.loadExisting();
    defer cfg.release(&disk);
    try std.testing.expect(disk.value.model.reasoning == null and disk.value.model.reasoning_effort == null);
    var again = try Session.initWithOptions(a, std.testing.io, &env, home, .{}, .{});
    defer again.deinit();
    try std.testing.expectEqualStrings("max", again.mutableConfig().model.reasoning_effort.?);
    try std.testing.expect(again.capabilitiesFor(again.mutableConfig().*).known);
}
test "derived metadata protocol or format mismatch clears stale mapping and effort" {
    const a = std.testing.allocator;
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const home = sandbox.path();
    try writeOfficialMetadataTestConfig(sandbox.tmp.dir, .opencode_go);
    var source = try Session.initWithOptions(a, std.testing.io, &sandbox.env, home, .{}, .{});
    defer source.deinit();
    const entry = catalog.find("opencode-go/gpt-6-luna").?;
    const row = try source.metadata_cache.directory.upsert(a, .opencode_go, "gpt-6-luna");
    row.dev_present = true;
    row.dev_protocol = .responses;
    row.dev_reasoning = try @import("model_directory.zig").Profile.from(.{ .map = .{ .high = "high" } });
    var config: cfg.Config = .{ .provider = catalog.connection(entry.provider), .model = entry.model };
    config.model.reasoning = .{ .map = .{ .max = "max" } };
    config.model.reasoning_effort = "max";
    config.model.reasoning_source = .metadata;
    config.model.protocol = .chat;
    source.applyReasoningMetadata(&config);
    try std.testing.expect(config.model.reasoning == null and config.model.reasoning_effort == null);
    try std.testing.expect(!source.capabilitiesFor(config).known);
    config.model.protocol = .responses;
    row.dev_reasoning = try @import("model_directory.zig").Profile.from(.{ .format = .anthropic, .map = .{ .high = "high" } });
    source.applyReasoningMetadata(&config);
    try std.testing.expect(!source.capabilitiesFor(config).known);
}
test "outdated cache recovers through automatic or explicit refresh only" {
    // A recognized older document is dropped only at claim time; the startup
    // cadence or an explicit refresh rebuilds the current format. Fake seams are
    // installed before any poll and the literal credential keeps construction
    // offline, so no real metadata endpoint is reachable.
    const legacy_cache =
        \\{"version":12,"attempted":3,"records":[{"selector":"deepseek/deepseek-flash","context_window":65536,"available":true}],"directory_mask":1,"models":[{"provider":"deepseek","id":"deepseek-flash","context_window":32768,"protocol":"chat","available":true}],"refresh":[{"generation":2,"last_attempt_ms":900,"last_success_ms":950,"successful":true},{},{},{}]}
    ;
    const config =
        \\{"llm":{"default":"deepseek/deepseek-flash","providers":{"deepseek":{"base_url":"https://api.deepseek.com","kind":"deepseek","api_key":"fake-outdated-cache","models":{"deepseek-flash":{"protocol":"chat","context_tokens":32768}}}}}}
    ;
    const a = std.testing.allocator;
    const io = std.testing.io;
    for ([_]bool{ true, false }) |automatic| {
        var sandbox = try TempHome.init();
        defer sandbox.deinit();
        const home = sandbox.path();
        try writeSessionTestConfig(sandbox.tmp.dir, config);
        try sandbox.tmp.dir.writeFile(io, .{ .sub_path = ".thin/model-metadata.json", .data = legacy_cache });
        MetadataFixture.calls.store(0, .monotonic);
        var session = try Session.initWithOptions(a, io, &sandbox.env, home, .{}, .{ .auto_refresh_models = automatic });
        defer session.deinit();
        session.metadata_fetch = MetadataFixture.fetch;
        session.metadata_dev_fetch = MetadataFixture.dev;
        session.metadata_wall_ms = 1000000;
        session.metadata_awake_ms = 1000000;
        // Unreadable in memory, but not a poison state: cadence and manual
        // refresh both stay eligible.
        try std.testing.expect(!session.metadata_blocked);
        try std.testing.expectEqual(@as(usize, 0), session.metadata_cache.directory.count);
        if (automatic) {
            // Cadence success is reported by the launched job, not by this
            // return value: the branch may start refresh and still return false.
            _ = Session.pollModels(&session, true);
        } else {
            // Opting out of automatic refresh must leave the old bytes alone
            // and issue no request until the user asks for one.
            try std.testing.expect(!Session.pollModels(&session, true));
            try std.testing.expect(session.metadata_job == null);
            try std.testing.expectEqual(@as(usize, 0), MetadataFixture.calls.load(.monotonic));
            const untouched = try sandbox.tmp.dir.readFileAlloc(io, ".thin/model-metadata.json", a, .limited(1 << 16));
            defer a.free(untouched);
            try std.testing.expectEqualStrings(legacy_cache, untouched);
            try Session.refreshModels(&session);
        }
        try std.testing.expect(session.metadata_job != null);
        MetadataFixture.finish(&session);
        try std.testing.expect(Session.pollModels(&session, true));
        try std.testing.expect(session.metadata_job == null);
        try std.testing.expectEqual(@as(usize, 1), MetadataFixture.calls.load(.monotonic));
        var disk = try metadata.load(&session.store.root);
        defer disk.deinit(session.store.root.allocator);
        const row = disk.directory.rows[disk.directory.find(.deepseek, "deepseek-flash").?];
        try std.testing.expectEqual(@as(?u32, 1048576), row.tokens);
        try std.testing.expectEqual(@as(?bool, true), row.available);
        const body = try sandbox.tmp.dir.readFileAlloc(io, ".thin/model-metadata.json", a, .limited(1 << 16));
        defer a.free(body);
        const current_version = try std.fmt.allocPrint(a, "\"version\":{d}", .{metadata.cache_version});
        defer a.free(current_version);
        try std.testing.expect(std.mem.find(u8, body, current_version) != null);
        try std.testing.expect(std.mem.find(u8, body, "\"version\":12") == null);
    }
}
test "future or damaged cache blocks cadence until the file is moved away" {
    const config =
        \\{"llm":{"default":"deepseek/deepseek-flash","providers":{"deepseek":{"base_url":"https://api.deepseek.com","kind":"deepseek","api_key":"fake-poisoned-cache","models":{"deepseek-flash":{"protocol":"chat","context_tokens":32768}}}}}}
    ;
    const a = std.testing.allocator;
    const io = std.testing.io;
    const future = try std.fmt.allocPrint(a, "{{\"version\":{d},\"directory_mask\":1,\"models\":[]}}", .{metadata.cache_version + 1});
    defer a.free(future);
    const damaged = try std.fmt.allocPrint(a, "{{\"version\":{d},\"models\":\"damaged\"}}", .{metadata.cache_version});
    defer a.free(damaged);
    for ([_][]const u8{ future, damaged }) |poisoned| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path: [4096]u8 = undefined;
        const home = path[0..try tmp.dir.realPath(io, &path)];
        var env = std.process.Environ.Map.init(a);
        defer env.deinit();
        try env.put("HOME", home);
        try writeSessionTestConfig(tmp.dir, config);
        try tmp.dir.writeFile(io, .{ .sub_path = ".thin/model-metadata.json", .data = poisoned });
        MetadataFixture.calls.store(0, .monotonic);
        var session = try Session.initWithOptions(a, io, &env, home, .{}, .{ .auto_refresh_models = true });
        defer session.deinit();
        session.metadata_fetch = MetadataFixture.fetch;
        session.metadata_dev_fetch = MetadataFixture.dev;
        session.metadata_wall_ms = 1000000;
        session.metadata_awake_ms = 1000000;
        // Permissions follow the same path as any other load failure, so this
        // stays a strict refusal and never becomes an implicit rebuild.
        try std.testing.expect(session.metadata_blocked);
        try std.testing.expectEqual(@as(usize, 0), session.metadata_cache.directory.count);
        try std.testing.expect(!Session.pollModels(&session, true));
        try std.testing.expect(session.metadata_job == null);
        try std.testing.expectEqual(@as(usize, 0), MetadataFixture.calls.load(.monotonic));
        const untouched = try tmp.dir.readFileAlloc(io, ".thin/model-metadata.json", a, .limited(1 << 16));
        defer a.free(untouched);
        try std.testing.expectEqualStrings(poisoned, untouched);
        // Only removing the refused document lets an explicit claim succeed,
        // and that success clears the cadence block for this session.
        try tmp.dir.deleteFile(io, ".thin/model-metadata.json");
        try Session.refreshModels(&session);
        try std.testing.expect(!session.metadata_blocked);
        MetadataFixture.finish(&session);
        try std.testing.expect(Session.pollModels(&session, true));
        try std.testing.expect(session.metadata_job == null);
        try std.testing.expectEqual(@as(usize, 1), MetadataFixture.calls.load(.monotonic));
        var disk = try metadata.load(&session.store.root);
        defer disk.deinit(session.store.root.allocator);
        try std.testing.expect(disk.directory.find(.deepseek, "deepseek-flash") != null);
    }
}
test "proxy allowlist revalidates exact rows credentials and preserves unrelated settings" {
    const a = std.testing.allocator;
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    try writeSessionTestConfig(fixture.tmp.dir, proxy_session_config);
    try fixture.env.put("PROXY_AUX_KEY", "fake-aux-key");
    var session = try fixture.open(.{});
    defer session.deinit();
    const app = session.app.?;
    const auth = app.client.authorization.ptr;
    const initial = session.connection().current();
    try std.testing.expect(initial.proxy_configured);
    try std.testing.expectEqual(@as(usize, 1), initial.proxy_models.len);
    try std.testing.expectEqualStrings("aux/review/raw/id", initial.proxy_models[0]);

    const saved = try readSessionConfigBytes(fixture.tmp.dir);
    defer a.free(saved);
    // Duplicate add and absent delete are no-write no-ops.
    try proxyToggle(&session, "aux/review/raw/id", true);
    try proxyToggle(&session, "aux/absent", false);
    const after_noop = try readSessionConfigBytes(fixture.tmp.dir);
    defer a.free(after_noop);
    try std.testing.expectEqualStrings(saved, after_noop);
    try std.testing.expectEqual(@as(usize, 1), session.connection().current().proxy_models.len);

    // Strict alias/raw-ID identity: exact alias, case-sensitive raw ID, full raw.
    try std.testing.expectError(error.UnknownProvider, proxyToggle(&session, "Main/chat", true));
    try std.testing.expectError(error.UnknownProxyModel, proxyToggle(&session, "main/CHAT", true));
    try std.testing.expectError(error.UnknownProxyModel, proxyToggle(&session, "aux/review/raw/id/extra", true));
    try std.testing.expectError(error.UnknownProxyModel, proxyToggle(&session, "aux/absent", true));
    try std.testing.expectError(error.InvalidDefault, proxyToggle(&session, "no-slash", true));

    // Declared unknown-window rows are real declarations, not
    // generic auxiliary candidates; logged-in literal keys are accepted.
    try proxyToggle(&session, "aux/native/raw", true);
    try proxyToggle(&session, "aux/unknown/raw", true);
    try proxyToggle(&session, "main/chat", true);
    try std.testing.expectError(error.ApiKeyNotFound, proxyToggle(&session, "unlogged/m", true));

    try proxyToggle(&session, "aux/native/raw", false);
    try fixture.env.put("PROXY_AUX_KEY", "");
    try std.testing.expectError(error.ApiKeyNotFound, proxyToggle(&session, "aux/native/raw", true));
    // An already selected duplicate remains a no-write no-op even after its
    // credential disappears; only a real insertion revalidates the key.
    try proxyToggle(&session, "aux/review/raw/id", true);
    try fixture.env.put("PROXY_AUX_KEY", "fake-aux-key");

    const state = session.connection().current();
    try std.testing.expectEqual(@as(usize, 3), state.proxy_models.len);
    try std.testing.expectEqualStrings("aux/review/raw/id", state.proxy_models[0]);
    try std.testing.expectEqualStrings("aux/unknown/raw", state.proxy_models[1]);
    try std.testing.expectEqualStrings("main/chat", state.proxy_models[2]);
    // The frozen primary route keeps its original allowlist for this session.
    try std.testing.expectEqual(@as(usize, 1), app.config.value.proxy.?.models.len);
    try std.testing.expectEqualStrings("aux/review/raw/id", app.config.value.proxy.?.models[0]);
    try std.testing.expect(app.client.authorization.ptr == auth);
    try std.testing.expect(app.client.config == &app.config.value);
    try std.testing.expectEqualStrings("chat", app.config.value.model.name);

    const persisted = try readSessionConfigBytes(fixture.tmp.dir);
    defer a.free(persisted);
    var parsed = try cfg.parse(a, persisted);
    defer cfg.release(&parsed);
    try std.testing.expectEqualStrings("10.0.0.9", parsed.value.proxy.?.address);
    try std.testing.expectEqual(@as(u16, 3128), parsed.value.proxy.?.port);
    try std.testing.expectEqual(@as(usize, 3), parsed.value.proxy.?.models.len);
    try std.testing.expectEqualStrings("aux/review/raw/id", parsed.value.proxy.?.models[0]);
    try std.testing.expectEqualStrings("aux/unknown/raw", parsed.value.proxy.?.models[1]);
    try std.testing.expectEqualStrings("main/chat", parsed.value.proxy.?.models[2]);
    try std.testing.expectEqualStrings("fake-main-key", parsed.value.registry.?.find("main").?.connection.api_key.?);
}
