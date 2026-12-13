test "initial default stops after journal start and never overwrites an accepted effort or map" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const home = sandbox.path();
    var session = try Session.initWithOptions(a, io, &sandbox.env, home, .{}, .{});
    defer session.deinit();
    try session.connection().configureProvider(.opencode_go, "fake-default-journal");
    try session.connection().selectModel("opencode-go/gpt-6-luna");
    const app = session.app.?;
    try std.testing.expect(session.pending_default_origin != null);
    app.journal.started = true;
    try std.testing.expect(try session.completeInitialDefault(true));
    app.journal.started = false;
    try std.testing.expect(session.pending_default_origin == null);
    var listing = try metadata.parseListing(a, "{\"data\":[{\"id\":\"gpt-6-luna\",\"protocol\":\"responses\",\"effort\":{\"supported_levels\":[\"low\",\"high\"]}}]}", .opencode_go);
    defer listing.deinit(a);
    publicReasoningFixture(&listing, "gpt-6-luna");
    session.metadata_cache.deinit(a);
    session.metadata_cache = try metadata.commit(&session.store.root, metadata.bit(.opencode_go), listing);
    try std.testing.expect(!(try session.completeInitialDefault(true)));
    try std.testing.expect(app.config.value.model.reasoning == null);
    for ([_][]const u8{ "off", "high" }) |effort| {
        session.pending_default_origin = .automatic;
        app.config.value.model.reasoning_effort = effort;
        _ = try session.completeInitialDefault(true);
        try std.testing.expectEqualStrings(effort, app.config.value.model.reasoning_effort.?);
        try std.testing.expect(app.config.value.model.reasoning == null);
    }
    app.config.value.model.reasoning_effort = null;
    app.config.value.model.reasoning = .{ .map = .{ .low = "accepted-low" } };
    session.pending_default_origin = .automatic;
    _ = try session.completeInitialDefault(true);
    try std.testing.expectEqualStrings("accepted-low", app.config.value.model.reasoning.?.map.low.?);
    try std.testing.expect(app.config.value.model.reasoning_effort == null);
    // Stopping automatic initialization must not disable explicit cache adoption.
    app.config.value.model.reasoning = null;
    try std.testing.expectEqual(presentation.ReasoningEffort.low, try Session.cycleEffort(&session));
    try std.testing.expectEqualStrings("low", app.config.value.model.reasoning_effort.?);
}
test "effort action cannot borrow official reasoning for a proxy kind hint" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeSessionTestConfig(tmp.dir,
        \\{"llm":{"default":"proxy/deepseek-flash","providers":{"proxy":{"base_url":"https://proxy.invalid/v1","kind":"deepseek","api_key":"fake-proxy-effort","models":{"deepseek-flash":{"protocol":"chat","context_tokens":65536}}}}}}
    );
    var buffer: [4096]u8 = undefined;
    const home = buffer[0..try tmp.dir.realPath(io, &buffer)];
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    var session = try Session.initWithOptions(a, io, &env, home, .{}, .{});
    defer session.deinit();
    var listing = try metadata.parseListing(a, "{\"data\":[{\"id\":\"deepseek-flash\",\"effort\":{\"supported_levels\":[\"low\",\"high\",\"max\"]}}]}", .deepseek);
    defer listing.deinit(a);
    session.metadata_cache.deinit(a);
    session.metadata_cache = try metadata.commit(&session.store.root, metadata.bit(.deepseek), listing);
    try std.testing.expect(!(try session.completeInitialDefault(true)));
    try std.testing.expectError(error.ThinkingCapabilitiesUnknown, Session.cycleEffort(&session));
    try std.testing.expect(session.app.?.config.value.model.reasoning == null);
    try std.testing.expect(session.app.?.config.value.model.reasoning_effort == null);
    try std.testing.expectEqual(@as(u8, 0), session.connection().current().effort_levels.mask);
    try std.testing.expect(!session.app.?.journal.started);
}
test "timed automatic metadata refresh repeats while active capabilities stay frozen" {
    const Fixture = struct {
        var calls: std.atomic.Value(usize) = .init(0);
        fn fetch(a: std.mem.Allocator, _: metadata.Request, _: ProviderId, _: ?[]const u8) !metadata.Listing {
            const call = calls.fetchAdd(1, .monotonic);
            return metadata.parseListing(a, if (call == 0)
                "{\"data\":[{\"id\":\"deepseek-flash\",\"protocol\":\"chat\",\"context_window\":131072}]}"
            else
                "{\"data\":[{\"id\":\"deepseek-flash\",\"protocol\":\"chat\",\"context_window\":262144}]}", .deepseek);
        }
    };
    const a = std.testing.allocator;
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const home = sandbox.path();
    try writeOfficialMetadataTestConfig(sandbox.tmp.dir, .deepseek);
    Fixture.calls.store(0, .monotonic);
    var session = try Session.initWithOptions(a, std.testing.io, &sandbox.env, home, .{}, .{ .auto_refresh_models = true });
    defer session.deinit();
    session.metadata_fetch = Fixture.fetch;
    session.metadata_dev_fetch = MetadataFixture.dev;
    session.metadata_wall_ms = 1000000;
    session.metadata_awake_ms = 1000000;
    try session.connection().configureProvider(.deepseek, "fake-timed-refresh");
    const before = session.mutableConfig().*.model;
    const effort = session.connection().current().reasoning_effort;
    try std.testing.expect(Session.pollModels(&session, true)); // Login override.
    MetadataFixture.finish(&session);
    try std.testing.expect(Session.pollModels(&session, true));
    try std.testing.expectEqual(@as(u32, 131072), session.connection().current().models[0].context_tokens);
    session.metadata_wall_ms = 1000000 + session.refreshPolicy().ttl_ms - 1;
    session.metadata_awake_ms = 2000000;
    try std.testing.expect(!Session.pollModels(&session, true));
    try std.testing.expect(session.metadata_job == null);
    session.metadata_wall_ms = session.metadata_wall_ms.? + 1;
    // Wall TTL alone cannot bypass the monotonic owner cadence.
    try std.testing.expect(!Session.pollModels(&session, true));
    try std.testing.expect(session.metadata_job == null);
    session.metadata_awake_ms = 2060000;
    try std.testing.expect(!Session.pollModels(&session, false));
    try std.testing.expect(session.metadata_job == null);
    try std.testing.expect(!Session.pollModels(&session, true));
    try std.testing.expect(session.metadata_job != null);
    MetadataFixture.finish(&session);
    try std.testing.expect(Session.pollModels(&session, true));
    try std.testing.expectEqual(@as(usize, 2), Fixture.calls.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 262144), session.connection().current().models[0].context_tokens);
    try std.testing.expectEqual(before.context_tokens, session.mutableConfig().*.model.context_tokens);
    try std.testing.expectEqual(before.output_tokens, session.mutableConfig().*.model.output_tokens);
    try std.testing.expectEqual(effort, session.connection().current().reasoning_effort);
    try std.testing.expect(!session.app.?.journal.started);
}
test "manual metadata refresh filters obsolete credentials even with automatic refresh disabled" {
    const a = std.testing.allocator;
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const home = sandbox.path();
    try writeOfficialMetadataTestConfig(sandbox.tmp.dir, .deepseek);
    var session = try Session.initWithOptions(a, std.testing.io, &sandbox.env, home, .{}, .{ .auto_refresh_models = false });
    defer session.deinit();
    session.metadata_fetch = MetadataFixture.fetch;
    session.metadata_dev_fetch = MetadataFixture.dev;
    MetadataFixture.calls.store(0, .monotonic);
    try session.connection().configureProvider(.deepseek, "fake-stale-first-key");
    var previous: metadata.Listing = .{ .directory_mask = metadata.bit(.deepseek) };
    defer previous.deinit(a);
    const previous_row = try previous.directory.upsert(a, .deepseek, "deepseek-flash");
    previous_row.available = true;
    previous_row.protocol = .chat;
    previous_row.tokens = 65536;
    previous_row.reasoning = try @import("model_directory.zig").Profile.from(.{ .format = .deepseek, .map = .{ .off = "off", .high = "high" } });
    session.metadata_cache.deinit(a);
    session.metadata_cache = try metadata.commitAt(&session.store.root, metadata.bit(.deepseek), previous, 1000);
    session.metadata_wall_ms = 2000;
    try Session.refreshModels(&session);
    MetadataFixture.finish(&session); // Completed with the old key, not yet published.
    try session.connection().configureProvider(.deepseek, "fake-stale-new-key");
    try std.testing.expect(session.metadata_login_pending == 0); // No automatic re-query permission.
    try std.testing.expect(Session.pollModels(&session, true));
    try std.testing.expect(session.metadata_job == null);
    try std.testing.expectEqual(@as(?u32, 65536), LayeredMetadataFixture.row(&session.metadata_cache.directory, .deepseek, "deepseek-flash").tokens);
    try std.testing.expectEqualStrings("high", LayeredMetadataFixture.row(&session.metadata_cache.directory, .deepseek, "deepseek-flash").reasoning.?.declaration().map.high.?);
    var stale_disk = try metadata.load(&session.store.root);
    defer stale_disk.deinit(session.store.root.allocator);
    try std.testing.expectEqual(@as(?u32, 65536), LayeredMetadataFixture.row(&stale_disk.directory, .deepseek, "deepseek-flash").tokens);
    try std.testing.expectEqual(@as(?u64, 1000), session.metadata_cache.refresh[0].last_success_ms);
    try std.testing.expect(!session.metadata_cache.refresh[0].successful);
    try std.testing.expectEqual(@as(?u64, 2000), session.metadata_cache.refresh[ProviderId.all.len].last_success_ms);
    try std.testing.expect(session.metadata_cache.refresh[ProviderId.all.len].successful);
    try std.testing.expect(!Session.pollModels(&session, true));
    try std.testing.expectEqual(@as(usize, 1), MetadataFixture.calls.load(.monotonic));
    // A new explicit refresh uses the replacement credential and can publish.
    try Session.refreshModels(&session);
    MetadataFixture.finish(&session);
    try std.testing.expect(Session.pollModels(&session, true));
    try std.testing.expectEqual(@as(?u32, 1048576), LayeredMetadataFixture.row(&session.metadata_cache.directory, .deepseek, "deepseek-flash").tokens);
    try std.testing.expectEqual(@as(?u64, 2000), session.metadata_cache.refresh[0].last_success_ms);
    try std.testing.expect(session.metadata_cache.refresh[0].successful);
}
test "models.dev completion survives a stalled official source and owner teardown cancels both" {
    const a = std.testing.allocator;
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const home = sandbox.path();
    try writeOfficialMetadataTestConfig(sandbox.tmp.dir, .opencode_go);
    var session = try Session.initWithOptions(a, std.testing.io, &sandbox.env, home, .{}, .{});
    defer session.deinit();
    session.metadata_fetch = MetadataFixture.stall;
    session.metadata_dev_fetch = LayeredMetadataFixture.dev;
    try session.connection().configureProvider(.opencode_go, "fake-stalled-official");
    try Session.refreshModels(&session);
    const job = session.metadata_job.?;
    try MetadataFixture.waitDone(session.io, &job.dev_done);
    try std.testing.expect(job.dev_future != null); // pollModels owns the actual join.
    try std.testing.expect(Session.pollModels(&session, true));
    try std.testing.expectEqualStrings("max", LayeredMetadataFixture.row(&session.metadata_cache.directory, .opencode_go, "claude-haiku-5-5").dev_reasoning.?.declaration().map.max.?);
    try std.testing.expect(job.future != null);
    job.started_ms -= official_metadata_timeout_ms + 1;
    try std.testing.expect(Session.pollModels(&session, true));
    try std.testing.expect(session.metadata_job == null);
    session.metadata_dev_fetch = LayeredMetadataFixture.devStall;
    try Session.refreshModels(&session);
    // deinit must cancel/join both futures and wipe the official key copies.
}
test "official results publish while models.dev retains an independent longer deadline" {
    const a = std.testing.allocator;
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const home = sandbox.path();
    try writeOfficialMetadataTestConfig(sandbox.tmp.dir, .opencode_go);
    var session = try Session.initWithOptions(a, std.testing.io, &sandbox.env, home, .{}, .{});
    defer session.deinit();
    session.metadata_fetch = LayeredMetadataFixture.official;
    session.metadata_dev_fetch = LayeredMetadataFixture.devStall;
    LayeredMetadataFixture.official_effort.store(false, .release);
    try session.connection().configureProvider(.opencode_go, "fake-deadline-go");
    var previous = try metadata.parseDev(a, @embedFile("models_dev_fixture.json"));
    defer previous.deinit(a);
    session.metadata_cache.deinit(a);
    session.metadata_cache = try metadata.commit(&session.store.root, 0, previous);
    try Session.refreshModels(&session);
    const job = session.metadata_job.?;
    try MetadataFixture.waitDone(session.io, &job.done);
    try std.testing.expect(job.future != null); // pollModels owns the actual join.
    job.started_ms -= official_metadata_timeout_ms + 1;
    try std.testing.expect(Session.pollModels(&session, true));
    try std.testing.expect(session.metadata_job == job and job.dev_future != null);
    try std.testing.expectEqual(@as(?u32, 65536), LayeredMetadataFixture.row(&session.metadata_cache.directory, .opencode_go, "claude-haiku-5-5").tokens);
    for (job.keys) |key| try std.testing.expect(key == null);
    // Passing the old shared deadline does not cancel the public catalog.
    job.dev_started_ms -= official_metadata_timeout_ms + 1;
    try std.testing.expect(!Session.pollModels(&session, true));
    try std.testing.expect(job.dev_future != null);
    job.dev_started_ms -= models_dev_timeout_ms;
    try std.testing.expect(Session.pollModels(&session, true));
    try std.testing.expect(session.metadata_job == null);
    var saved = try metadata.load(&session.store.root);
    defer saved.deinit(session.store.root.allocator);
    try std.testing.expectEqual(@as(?u32, 65536), LayeredMetadataFixture.row(&saved.directory, .opencode_go, "claude-haiku-5-5").tokens);
    try std.testing.expectEqualStrings("max", LayeredMetadataFixture.row(&saved.directory, .opencode_go, "claude-haiku-5-5").dev_reasoning.?.declaration().map.max.?);
    try std.testing.expect(!Session.pollModels(&session, true)); // No tight automatic retry loop.
    // A user retry can still complete after the cancelled catalog attempt.
    session.metadata_dev_fetch = LayeredMetadataFixture.dev;
    try Session.refreshModels(&session);
    MetadataFixture.finish(&session);
    try std.testing.expect(Session.pollModels(&session, true));
    try std.testing.expectEqualStrings("max", LayeredMetadataFixture.row(&session.metadata_cache.directory, .opencode_go, "claude-haiku-5-5").dev_reasoning.?.declaration().map.max.?);
}
test "metadata refresh and login restart use the explicit proxy independently of the model allowlist" {
    const Fixture = struct {
        const proxy_url = "http://127.0.0.1:3128";
        var public_checked: std.atomic.Value(bool) = .init(false);
        var public_proxy_ok: bool = false;
        fn public(a: std.mem.Allocator, request: metadata.Request) !metadata.Listing {
            public_proxy_ok = std.mem.eql(u8, request.explicit_url orelse "", proxy_url);
            public_checked.store(true, .release);
            return LayeredMetadataFixture.devStall(a, request);
        }
        fn official(a: std.mem.Allocator, request: metadata.Request, id: ProviderId, key: ?[]const u8) !metadata.Listing {
            if (id != .opencode_go) return error.UnexpectedProvider;
            const rotated = std.mem.eql(u8, key orelse return error.MissingFixtureKey, "fake-rotated-go");
            try std.testing.expectEqualStrings(if (rotated) "http://127.0.0.1:8123" else proxy_url, request.explicit_url orelse "");
            return metadata.parseListing(a, if (rotated)
                "{\"data\":[{\"id\":\"claude-haiku-5-5\",\"context_window\":131072}]}"
            else
                "{\"data\":[{\"id\":\"claude-haiku-5-5\",\"context_window\":65536}]}", id);
        }
    };
    const a = std.testing.allocator;
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const home = sandbox.path();
    try writeSessionTestConfig(sandbox.tmp.dir,
        \\{"llm":{"default":"opencode-go/minimax-m2.7","providers":{
        \\  "opencode-go":{"base_url":"https://opencode.ai/zen/go/v1","kind":"opencode_go","chat_max_tokens":true},
        \\  "other":{"base_url":"https://other.invalid/v1","models":{"unrelated":{"protocol":"chat","context_tokens":32768}}}
        \\}},"proxy":{"address":"127.0.0.1","port":3128,"models":["other/unrelated"]}}
    );
    var session = try Session.initWithOptions(a, std.testing.io, &sandbox.env, home, .{}, .{ .auto_refresh_models = true });
    defer session.deinit();
    session.metadata_fetch = Fixture.official;
    session.metadata_dev_fetch = Fixture.public;
    Fixture.public_checked.store(false, .monotonic);
    try session.connection().configureProvider(.opencode_go, "fake-initial-go");
    try Session.refreshModels(&session);
    try MetadataFixture.waitDone(session.io, &Fixture.public_checked);
    try std.testing.expect(Fixture.public_proxy_ok);
    const job = session.metadata_job.?;
    const public_started = job.dev_started_ms;
    try MetadataFixture.waitDone(session.io, &job.done);
    try std.testing.expect(Session.pollModels(&session, true));
    try std.testing.expect(job.future == null and job.dev_future != null);
    try std.testing.expectEqual(metadata.bit(.opencode_go), job.succeeded);
    try std.testing.expectEqual(@as(?u32, 65536), LayeredMetadataFixture.row(&session.metadata_cache.directory, .opencode_go, "claude-haiku-5-5").tokens);
    // A restarted official slot must snapshot the new endpoint, not reuse the public slot's URL.
    try setProxyEndpoint(&session, "127.0.0.1:8123");
    try session.connection().configureProvider(.opencode_go, "fake-rotated-go");
    try std.testing.expect(Session.pollModels(&session, true));
    try std.testing.expect(session.metadata_job == job and job.future != null);
    try std.testing.expectEqual(public_started, job.dev_started_ms);
    try std.testing.expect(job.dev_future != null); // Existing public download not restarted.
    try MetadataFixture.waitDone(session.io, &job.done);
    try std.testing.expect(Session.pollModels(&session, true));
    try std.testing.expectEqual(@as(?u32, 131072), LayeredMetadataFixture.row(&session.metadata_cache.directory, .opencode_go, "claude-haiku-5-5").tokens);
    var rotated_disk = try metadata.load(&session.store.root);
    defer rotated_disk.deinit(session.store.root.allocator);
    try std.testing.expectEqual(@as(?u32, 131072), LayeredMetadataFixture.row(&rotated_disk.directory, .opencode_go, "claude-haiku-5-5").tokens);
    try std.testing.expect(job.dev_future != null and session.metadata_login_pending == 0);
    job.dev_started_ms -= models_dev_timeout_ms + 1;
    try std.testing.expect(Session.pollModels(&session, true));
    try std.testing.expect(session.metadata_job == null);
}
test "login refreshes only saved provider despite prior attempt and queues behind old credentials" {
    const Fixture = struct {
        var calls: std.atomic.Value(usize) = .init(0);
        fn fetch(a: std.mem.Allocator, _: metadata.Request, id: ProviderId, key: ?[]const u8) !metadata.Listing {
            _ = calls.fetchAdd(1, .monotonic);
            if (id != .opencode_go) return error.UnexpectedProvider;
            const k = key orelse return error.MissingFixtureKey;
            if (std.mem.eql(u8, k, "fake-go-fail")) return error.FixtureOffline;
            const body = if (std.mem.eql(u8, k, "fake-go-haiku-only"))
                "{\"data\":[{\"id\":\"claude-haiku-5-5\",\"context_window\":65536}]}"
            else if (std.mem.eql(u8, k, "fake-go-full"))
                "{\"data\":[{\"id\":\"minimax-m2.7\"},{\"id\":\"claude-haiku-5-5\"},{\"id\":\"kimi-k3\"}]}"
            else
                return error.UnexpectedFixtureKey;
            return metadata.parseListing(a, body, id);
        }
    };
    const a = std.testing.allocator;
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const home = sandbox.path();
    try writeOfficialMetadataTestConfig(sandbox.tmp.dir, .opencode_go);
    var session = try Session.initWithOptions(a, std.testing.io, &sandbox.env, home, .{}, .{ .auto_refresh_models = true });
    defer session.deinit();
    session.metadata_fetch = Fixture.fetch;
    session.metadata_dev_fetch = MetadataFixture.dev;
    Fixture.calls.store(0, .monotonic);
    var claim = try metadata.claim(&session.store.root, metadata.bit(.opencode_go), false);
    defer claim.cache.deinit(a);
    try session.connection().configureProvider(.opencode_go, "fake-go-full");
    const original = session.connection().current().context_limit;
    try std.testing.expect(session.metadata_job == null);
    try std.testing.expectEqual(@as(usize, 0), Fixture.calls.load(.monotonic));
    try std.testing.expect(!Session.pollModels(&session, false)); // Owner must be idle.
    try std.testing.expect(Session.pollModels(&session, true));
    try std.testing.expectEqual(metadata.bit(.opencode_go) | metadata.dev_bit, session.metadata_job.?.requested);
    MetadataFixture.finish(&session);
    try std.testing.expect(Session.pollModels(&session, true));
    try std.testing.expectEqual(@as(usize, 3), session.connection().current().models.len);
    try std.testing.expectEqual(original, session.connection().current().context_limit);
    try session.connection().configureProvider(.opencode_go, "fake-go-full");
    try std.testing.expect(Session.pollModels(&session, true));
    // A second save must not cancel/join in the key callback, or accept the old
    // worker's list as the result of this new login. Queue the newest key instead.
    try session.connection().configureProvider(.opencode_go, "fake-go-haiku-only");
    try std.testing.expectEqual(metadata.bit(.opencode_go), session.metadata_login_pending);
    MetadataFixture.finish(&session);
    try std.testing.expect(Session.pollModels(&session, true));
    try std.testing.expectEqual(@as(usize, 3), session.connection().current().models.len);
    try std.testing.expect(Session.pollModels(&session, true));
    MetadataFixture.finish(&session);
    try std.testing.expect(Session.pollModels(&session, true));
    const updated = session.connection().current();
    try std.testing.expectEqual(@as(usize, 1), updated.models.len);
    try std.testing.expectEqualStrings("opencode-go/claude-haiku-5-5", updated.models[0].name);
    try std.testing.expectEqual(@as(u32, 65536), updated.models[0].context_tokens);
    try std.testing.expect(updated.model_context_official[0]);
    try std.testing.expectEqual(original, updated.context_limit);
    try std.testing.expectEqualStrings("minimax-m2.7", updated.model); // No forced model change.
    try session.connection().configureProvider(.opencode_go, "fake-go-fail");
    try std.testing.expect(Session.pollModels(&session, true));
    MetadataFixture.finish(&session);
    try std.testing.expect(Session.pollModels(&session, true));
    try std.testing.expectEqual(@as(usize, 1), session.connection().current().models.len);
    try std.testing.expect(!Session.pollModels(&session, true));
    try std.testing.expect(session.metadata_job == null and session.metadata_login_pending == 0);
    try std.testing.expectEqual(@as(usize, 4), Fixture.calls.load(.monotonic));
    try std.testing.expectEqual(refresh_event.Origin.login, session.metadata_refresh.origin);
    try std.testing.expect(!session.metadata_refresh.result.success() and session.metadata_refresh.phase == .finished);
}
test "manual refresh asynchronously discovers new IDs and preserves public protocols through picker selection and reload" {
    const Fixture = struct {
        var requested: std.atomic.Value(u8) = .init(0);
        var public_calls: std.atomic.Value(usize) = .init(0);
        fn official(a: std.mem.Allocator, _: metadata.Request, id: ProviderId, key: ?[]const u8) !metadata.Listing {
            if (key == null or !std.mem.eql(u8, key.?, "fake-async-directory-key")) return error.InvalidFixtureKey;
            _ = requested.fetchOr(metadata.bit(id), .monotonic);
            return metadata.parseListing(a,
                \\{"data":[{"id":"future-official-id","context_window":131072},{"id":"future-unknown","context_window":65536}]}
            , id);
        }
        fn public(a: std.mem.Allocator, _: metadata.Request) !metadata.Listing {
            _ = public_calls.fetchAdd(1, .monotonic);
            return metadata.parseDev(a,
                \\{"deepseek":{"npm":"@ai-sdk/deepseek","models":{"future-official-id":{}}},"opencode-go":{"npm":"@ai-sdk/openai-compatible","models":{"future-official-id":{"provider":{"npm":"@ai-sdk/openai"}}}},"opencode":{"npm":"@ai-sdk/openai-compatible","models":{"future-official-id":{"provider":{"npm":"@ai-sdk/openai"}}}}}
            );
        }
    };
    const a = std.testing.allocator;
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const home = sandbox.path();
    try writeOfficialMetadataTestConfig(sandbox.tmp.dir, .deepseek);
    var session = try Session.initWithOptions(a, std.testing.io, &sandbox.env, home, .{}, .{});
    defer session.deinit();
    session.metadata_fetch = Fixture.official;
    session.metadata_dev_fetch = Fixture.public;
    for (legacyMetadataTestProviders) |id| try session.connection().configureProvider(id, "fake-async-directory-key");
    Fixture.requested.store(0, .monotonic);
    Fixture.public_calls.store(0, .monotonic);
    const before = session.mutableConfig().model;
    try Session.refreshModels(&session);
    const job = session.metadata_job.?;
    try std.testing.expectEqual(legacyMetadataTestMask | metadata.dev_bit, job.requested);
    try MetadataFixture.waitDone(session.io, &job.done);
    try MetadataFixture.waitDone(session.io, &job.dev_done);
    // Worker results remain private until owner join and revision filtering.
    try std.testing.expectEqual(@as(usize, 0), session.metadata_cache.directory.count);
    try std.testing.expect(Session.pollModels(&session, true));
    try std.testing.expect(session.metadata_job == null);
    try std.testing.expectEqual(legacyMetadataTestMask, Fixture.requested.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 1), Fixture.public_calls.load(.monotonic));
    const state = session.connection().current();
    try std.testing.expectEqual(before.protocol, session.mutableConfig().model.protocol);
    try std.testing.expectEqual(before.context_tokens, state.context_limit);
    try std.testing.expectEqualStrings(before.name, state.model);
    var picker = @import("../ui/model_picker.zig").Picker.init(a);
    defer picker.deinit();
    picker.allow_custom = false;
    var reloaded = try metadata.load(&session.store.root);
    defer reloaded.deinit(session.store.root.allocator);
    for (legacyMetadataTestProviders) |id| {
        const selector = try std.fmt.allocPrint(a, "{s}/future-official-id", .{id.slug()});
        defer a.free(selector);
        picker.clear();
        try std.testing.expect(try picker.insert(selector));
        const latest = session.connection().current();
        const choices = try picker.choicesWithProviders(a, latest.selection_name orelse latest.model, latest.context_limit, latest.models, latest.model_disabled, latest.model_providers);
        defer a.free(choices);
        try std.testing.expectEqual(@as(usize, 1), choices.len);
        try std.testing.expect(!choices[0].disabled);
        const entry = metadata.findEntry(&reloaded, selector).?;
        try std.testing.expectEqual(if (id == .deepseek) @import("../core/protocol.zig").Protocol.chat else .responses, entry.model.protocol);
        // The picker yields exactly the owner's dynamic qualified selector.
        try session.connection().selectModel(choices[0].name);
        try std.testing.expectEqual(entry.model.protocol, session.mutableConfig().model.protocol);
        try std.testing.expectEqual(@as(u32, 131072), session.mutableConfig().model.context_tokens);
    }
    try std.testing.expectError(error.UnknownModelProtocol, session.connection().selectModel("opencode-go/future-unknown"));
}
test "dynamic models.dev refresh reaches model picker, cached reload and selection preference without POST" {
    const a = std.testing.allocator;
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const home = sandbox.path();
    try writeOfficialMetadataTestConfig(sandbox.tmp.dir, .opencode_go);
    LayeredMetadataFixture.official_effort.store(false, .release);
    LayeredMetadataFixture.dev_calls.store(0, .monotonic);
    var session = try Session.initWithOptions(a, std.testing.io, &sandbox.env, home, .{}, .{ .auto_refresh_models = true });
    defer session.deinit();
    session.metadata_fetch = LayeredMetadataFixture.official;
    session.metadata_dev_fetch = LayeredMetadataFixture.dev;
    try session.connection().configureProvider(.opencode_go, "fake-layered-go");
    try setGlobalEffortForTest(&session, .max);
    const active_before = session.app.?.config.value.model;
    try std.testing.expect(Session.pollModels(&session, true)); // First/login-triggered refresh.
    MetadataFixture.finish(&session);
    try std.testing.expect(Session.pollModels(&session, true));
    try std.testing.expect(session.metadata_job == null);
    try std.testing.expectEqual(@as(usize, 1), LayeredMetadataFixture.dev_calls.load(.monotonic));
    try std.testing.expectEqualStrings(active_before.name, session.app.?.config.value.model.name);
    try std.testing.expectEqual(active_before.context_tokens, session.app.?.config.value.model.context_tokens);
    try std.testing.expectEqual(active_before.output_tokens, session.app.?.config.value.model.output_tokens);
    for (session.connection().current().models) |model| {
        if (std.mem.eql(u8, model.name, "opencode-go/claude-haiku-5-5")) {
            try std.testing.expectEqual(thinking.Format.anthropic, model.reasoning.?.format);
            try std.testing.expectEqualStrings("max", model.reasoning.?.map.max.?);
            try std.testing.expect(model.reasoning.?.map.medium == null);
            try std.testing.expectEqual(@as(?u32, 16384), model.output_tokens);
            try std.testing.expectEqual(cfg.ReasoningSource.metadata, model.output_source);
            break;
        }
    } else return error.MissingModelPickerRow;
    var disk = try metadata.load(&session.store.root);
    defer disk.deinit(session.store.root.allocator);
    try std.testing.expectEqualStrings("disabled", LayeredMetadataFixture.row(&disk.directory, .opencode_go, "claude-haiku-5-5").dev_reasoning.?.declaration().map.off.?);
    {
        var again = try Session.initWithOptions(a, std.testing.io, &sandbox.env, home, .{}, .{ .auto_refresh_models = true });
        defer again.deinit();
        again.metadata_fetch = MetadataFixture.fail;
        again.metadata_dev_fetch = LayeredMetadataFixture.devFail;
        try std.testing.expect(!Session.pollModels(&again, true));
        try std.testing.expect(again.metadata_job == null); // Persisted attempt suppresses a restart fetch.
        again.preferred_effort = .max;
        // Check cached application without rewriting the shared config behind the
        // still-live first Session (whose auth-store digest protects such writes).
        var candidate_arena = std.heap.ArenaAllocator.init(a);
        defer candidate_arena.deinit();
        var candidate = again.global_config.?.value;
        model_resolver.apply(&candidate, try model_resolver.resolve(candidate_arena.allocator(), candidate, &again.metadata_cache, "opencode-go", "claude-haiku-5-5", false));
        try std.testing.expect(again.applyPreference(&candidate, again.preferred_effort, true) == null);
        try std.testing.expectEqualStrings("max", candidate.model.reasoning_effort.?);
        try std.testing.expectEqualStrings("disabled", candidate.model.reasoning.?.map.off.?);
    }
    try session.connection().selectModel("opencode-go/claude-haiku-5-5");
    try std.testing.expectEqualStrings("max", session.app.?.config.value.model.reasoning_effort.?);
    try std.testing.expect(session.app.?.runtime.messages().len == 0);
    try std.testing.expectEqual(@as(?u32, 16384), session.app.?.config.value.model.output_tokens);
    // Manual refresh retries both sources; Go remains public-authoritative,
    // and refresh alone leaves active options frozen.
    LayeredMetadataFixture.official_effort.store(true, .release);
    try session.connection().refresh_models_fn.?(session.connection().context);
    MetadataFixture.finish(&session);
    try std.testing.expect(Session.pollModels(&session, true));
    try std.testing.expectEqual(@as(usize, 2), LayeredMetadataFixture.dev_calls.load(.monotonic));
    try std.testing.expectEqualStrings("max", session.app.?.config.value.model.reasoning_effort.?);
    try std.testing.expect(LayeredMetadataFixture.row(&session.metadata_cache.directory, .opencode_go, "claude-haiku-5-5").reasoning.?.declaration().map.max == null);
    // Credential activation keeps actual options, including output capability.
    // A subsequent deliberate catalog confirmation may use the fresh metadata.
    const output_row = session.metadata_cache.directory.find(.opencode_go, "claude-haiku-5-5").?;
    session.metadata_cache.directory.rows[output_row].dev_output_tokens = 32768;
    const frozen_capacity = session.app.?.config.value.model.context_tokens;
    try session.connection().configureProvider(.opencode_go, "fake-layered-rotated-go");
    try session.connection().selectModel("opencode-go/claude-haiku-5-5");
    try std.testing.expectEqualStrings("max", session.app.?.config.value.model.reasoning_effort.?);
    try std.testing.expectEqual(frozen_capacity, session.app.?.config.value.model.context_tokens);
    try std.testing.expectEqual(@as(?u32, 16384), session.app.?.config.value.model.output_tokens);
    try session.connection().selectModel("opencode-go/claude-haiku-5-5");
    try std.testing.expectEqualStrings("max", session.app.?.config.value.model.reasoning_effort.?);
    try std.testing.expectEqual(@as(?u32, 32768), session.app.?.config.value.model.output_tokens);
    // Same protocol/map/capacity is not a no-op if a fresh output limit changed.
    session.metadata_cache.directory.rows[output_row].dev_output_tokens = 65536;
    try session.connection().selectModel("opencode-go/claude-haiku-5-5");
    try std.testing.expectEqual(@as(?u32, 65536), session.app.?.config.value.model.output_tokens);
    var persisted_defaults = try session.store.loadExisting();
    defer cfg.release(&persisted_defaults);
    try std.testing.expect(persisted_defaults.value.model.output_tokens == null);
    try std.testing.expectEqual(presentation.ReasoningEffort.max, session.preferred_effort.?);
    session.metadata_dev_fetch = LayeredMetadataFixture.devFail;
    try Session.refreshModels(&session);
    MetadataFixture.finish(&session);
    try std.testing.expect(Session.pollModels(&session, true));
    var failed_refresh_disk = try metadata.load(&session.store.root);
    defer failed_refresh_disk.deinit(session.store.root.allocator);
    try std.testing.expectEqualStrings("max", LayeredMetadataFixture.row(&failed_refresh_disk.directory, .opencode_go, "claude-haiku-5-5").dev_reasoning.?.declaration().map.max.?);
    try std.testing.expectEqual(refresh_event.Origin.manual, session.metadata_refresh.origin);
    try std.testing.expectEqual(refresh_event.Result.official_only, session.metadata_refresh.result);
}
