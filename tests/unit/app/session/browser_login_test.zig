test "saved login distinguishes applying settings from reading their file" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    var session = try fixture.open(.{});
    defer session.deinit();
    const allocator = session.allocator;
    var fault = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    {
        session.allocator = fault.allocator();
        defer session.allocator = allocator;
        session.reloadCodexLogin();
    }
    try std.testing.expect(fault.has_induced_failure);
    try std.testing.expectEqualStrings("Login saved; could not apply updated settings: OutOfMemory", session.settings_notice.?.text);
    try fixture.tmp.dir.deleteFile(std.testing.io, ".thin/config.json");
    session.reloadCodexLogin();
    try std.testing.expectEqualStrings("Login saved; could not load ~/.thin/config.json: ConfigNotFound", session.settings_notice.?.text);
}

test "codex browser rendezvous isolates private submit, rejects replay and wakes on cancel" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    var session = try fixture.open(.{});
    defer session.deinit();
    const io = std.testing.io;
    const url = "https://auth.openai.com/oauth/authorize?state=public-state";
    const secret = "http://localhost:1455/auth/callback?code=private-test-code&state=public-state";
    for ([_]bool{ false, true }, 7..) |cancel, generation| {
        var job: CodexLoginJob = .{ .io = io, .manager = undefined, .alias = undefined, .view = .{ .generation = generation, .status = .pending } };
        session.codex_job = &job;
        defer session.codex_job = null;
        try std.testing.expectError(error.InvalidSequence, session.submitCodexLogin(generation, secret));
        var out: [codex_login.max_callback_bytes]u8 = @splat(0);
        defer std.crypto.secureZero(u8, &out);
        var waiter = try std.Io.concurrent(io, CodexLoginJob.browserCallback, .{ &job, url, &out, &job.cancel, @as(u32, 5000) });
        defer {
            session.cancelCodexLogin(generation) catch {};
            _ = waiter.await(io) catch {};
        }
        const start = std.Io.Clock.awake.now(io);
        while (session.codexLoginView().url_len == 0) {
            if (start.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds() >= 3000) return error.TestTimeout;
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        const view = session.codexLoginView();
        try std.testing.expectEqualStrings(url, view.authorizationUrl());
        try std.testing.expect(try session.pollCodexLogin());
        try std.testing.expect(!try session.pollCodexLogin());
        try std.testing.expectError(error.InvalidSequence, session.cancelCodexLogin(generation - 1));
        try std.testing.expectError(error.InvalidSequence, session.submitCodexLogin(generation - 1, secret));
        const oversized: [codex_login.max_callback_bytes + 1]u8 = @splat('x');
        try std.testing.expectError(error.InputTooLarge, session.submitCodexLogin(generation, &oversized));
        try std.testing.expectError(error.InvalidInput, session.submitCodexLogin(generation, ""));
        if (cancel) {
            try session.cancelCodexLogin(generation);
            try std.testing.expectError(error.Cancelled, waiter.await(io));
            try std.testing.expectEqual(@as(u8, 0), out[0]);
        } else {
            try session.connection().codexLogin(.{ .submit = secret }, generation);
            const n = try waiter.await(io);
            try std.testing.expectEqualStrings(secret, out[0..n]);
        }
        try std.testing.expectError(error.InvalidSequence, session.submitCodexLogin(generation, secret));
        try std.testing.expectEqualStrings("", session.codexLoginView().authorizationUrl());
        try std.testing.expectEqualStrings(url, view.authorizationUrl());
        try std.testing.expect(std.mem.indexOf(u8, &session.codexLoginView().url, "private-test-code") == null);
    }
}

test "codex browser prompt rejects private URL and clears rendezvous on timeout" {
    var job: CodexLoginJob = .{ .io = std.testing.io, .manager = undefined, .alias = undefined, .view = .{ .generation = 1, .status = .pending } };
    var out: [32]u8 = undefined;
    try std.testing.expectError(error.InvalidAuthorizationUrl, CodexLoginJob.browserCallback(&job, "https://auth.openai.com/oauth/authorize?code_verifier=private", &out, &job.cancel, 0));
    try std.testing.expectError(error.OAuthTimeout, CodexLoginJob.browserCallback(&job, "https://auth.openai.com/oauth/authorize?state=s", &out, &job.cancel, 0));
    try std.testing.expectError(error.InvalidSequence, job.submit(1, "late"));
    try std.testing.expectEqualStrings("", job.snapshot().authorizationUrl());
}
test "codex login selects exact official alias without requiring credentials" {
    const official = cfg.Provider{ .base_url = ProviderId.openai_codex.baseUrl(), .kind = .openai_codex };
    const providers = [_]cfg.NamedProvider{
        .{ .name = "lookalike", .connection = .{ .base_url = "https://chatgpt.com/backend-api/codex/evil", .kind = .openai_codex } },
        .{ .name = "wrong-kind", .connection = .{ .base_url = ProviderId.openai_codex.baseUrl() } },
        .{ .name = "chatgpt", .connection = official },
        .{ .name = "codex", .connection = official },
    };
    const registry = cfg.Registry{ .default = "", .providers = &providers };
    try std.testing.expectEqualStrings("codex", codexLoginAlias(registry, "codex"));
    try std.testing.expectEqualStrings("chatgpt", codexLoginAlias(registry, "lookalike"));
    try std.testing.expectEqualStrings("chatgpt", codexLoginAlias(registry, "wrong-kind"));
    try std.testing.expectEqualStrings(ProviderId.openai_codex.slug(), codexLoginAlias(null, null));
    const invalid = cfg.Registry{ .default = "", .providers = providers[0..2] };
    try std.testing.expectEqualStrings(ProviderId.openai_codex.slug(), codexLoginAlias(invalid, "lookalike"));
}
test "codex credential presence requires exact official identity" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    var session = try fixture.open(.{});
    defer session.deinit();
    var provider: cfg.Provider = .{ .base_url = ProviderId.openai_codex.baseUrl(), .kind = .openai_codex, .codex_oauth = .{ .access_token = "fixture", .refresh_token = "fixture", .expires_at_ms = 1 } };
    try std.testing.expect(session.hasLocalCredential(provider));
    provider.base_url = "https://example.invalid";
    try std.testing.expect(!session.hasLocalCredential(provider));
}
test "codex metadata shares the original official deadline" {
    const Fixture = struct {
        var acquires: usize = 0;
        var fetches: usize = 0;
        var acquire_ms: u32 = 0;
        var fetch_ms: u32 = 0;
        var advance_ms: i64 = 0;
        var cancel_after = false;
        fn source(ctx: ?*anyopaque, a: std.mem.Allocator, _: []const u8, _: ?*const p.Cancellation, timeout_ms: u32) !codex_auth.RequestCredential {
            const job: *MetadataJob = @ptrCast(@alignCast(ctx.?));
            acquires += 1;
            acquire_ms = timeout_ms;
            job.started_ms -= advance_ms;
            if (cancel_after) job.codex_cancel.cancel();
            const token = try a.dupe(u8, "token");
            errdefer a.free(token);
            return .{ .access_token = token, .account_id = try a.dupe(u8, "account") };
        }
        fn fetch(_: std.mem.Allocator, request: metadata.Request, _: *const codex_auth.RequestCredential) !metadata.Listing {
            fetches += 1;
            fetch_ms = request.timeout_ms;
            return .{};
        }
    };
    const now: i64 = @intCast(std.Io.Clock.awake.now(std.testing.io).toMilliseconds());
    try std.testing.expectEqual(@as(?u32, official_metadata_timeout_ms), MetadataJob.remainingCodexMs(now, now - 1));
    try std.testing.expectEqual(@as(?u32, 1), MetadataJob.remainingCodexMs(now, now + official_metadata_timeout_ms - 1));
    try std.testing.expectEqual(@as(?u32, null), MetadataJob.remainingCodexMs(now, now + official_metadata_timeout_ms));
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var job: MetadataJob = .{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .env = &env,
        .fetch = metadata.fetch,
        .dev_fetch = metadata.fetchDev,
        .started_ms = now - official_metadata_timeout_ms,
        .requested = metadata.bit(.openai_codex),
        .codex_fetch = Fixture.fetch,
    };
    job.codex_alias = @constCast("fixture");
    job.codex_source = .{ .context = &job, .acquire_fn = Fixture.source };
    Fixture.acquires = 0;
    Fixture.fetches = 0;
    Fixture.advance_ms = 0;
    Fixture.cancel_after = false;
    job.run();
    try std.testing.expectEqual(@as(usize, 0), Fixture.acquires);
    try std.testing.expectEqual(@as(usize, 0), Fixture.fetches);

    job.started_ms = @intCast(std.Io.Clock.awake.now(job.io).toMilliseconds());
    Fixture.advance_ms = 1000;
    job.run();
    try std.testing.expectEqual(@as(usize, 1), Fixture.acquires);
    try std.testing.expectEqual(@as(usize, 1), Fixture.fetches);
    try std.testing.expect(Fixture.fetch_ms > 0 and Fixture.fetch_ms < Fixture.acquire_ms);

    job.started_ms = @intCast(std.Io.Clock.awake.now(job.io).toMilliseconds());
    Fixture.advance_ms = official_metadata_timeout_ms;
    job.run();
    try std.testing.expectEqual(@as(usize, 2), Fixture.acquires);
    try std.testing.expectEqual(@as(usize, 1), Fixture.fetches);

    job.started_ms = @intCast(std.Io.Clock.awake.now(job.io).toMilliseconds());
    Fixture.advance_ms = 0;
    Fixture.cancel_after = true;
    job.run();
    try std.testing.expectEqual(@as(usize, 3), Fixture.acquires);
    try std.testing.expectEqual(@as(usize, 1), Fixture.fetches);
}
test "codex metadata refresh borrows the exact configured alias and skips sends before reauth" {
    const Fixture = struct {
        var acquires: std.atomic.Value(usize) = .init(0);
        var reauth: std.atomic.Value(bool) = .init(false);
        fn source(_: ?*anyopaque, a: std.mem.Allocator, alias: []const u8, _: ?*const p.Cancellation, _: u32) !codex_auth.RequestCredential {
            _ = acquires.fetchAdd(1, .monotonic);
            // Only the exact configured alias may be acquired.
            if (!std.mem.eql(u8, alias, "chatgpt")) return error.UnexpectedAlias;
            // refresh_pending means reauthentication is required: never send.
            if (reauth.load(.monotonic)) return error.OAuthReauthenticationRequired;
            return .{ .access_token = try a.dupe(u8, "fake-codex-access"), .account_id = try a.dupe(u8, "fake-codex-account") };
        }
        fn fetch(a: std.mem.Allocator, _: metadata.Request, credential: *const codex_auth.RequestCredential) !metadata.Listing {
            if (!std.mem.eql(u8, credential.access_token, "fake-codex-access")) return error.UnexpectedCredential;
            return metadata.parseListing(a, "{\"models\":[{\"slug\":\"gpt-fixture\",\"visibility\":\"list\",\"context_window\":65536}]}", .openai_codex);
        }
    };
    const a = std.testing.allocator;
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const home = sandbox.path();
    try writeSessionTestConfig(sandbox.tmp.dir, session_codex_metadata_config);
    var session = try Session.initWithOptions(a, std.testing.io, &sandbox.env, home, .{}, .{});
    defer session.deinit();
    session.pending_default_origin = null;
    session.metadata_wall_ms = 1000;
    session.metadata_dev_fetch = MetadataFixture.dev;
    session.metadata_codex_source = .{ .acquire_fn = Fixture.source };
    session.metadata_codex_fetch = Fixture.fetch;
    Fixture.acquires.store(0, .monotonic);
    try Session.refreshModels(&session);
    const job = session.metadata_job.?;
    try std.testing.expectEqual(metadata.bit(.openai_codex) | metadata.dev_bit, job.requested);
    // Only the exact alias is copied; Codex never consults an API key.
    try std.testing.expectEqualStrings("chatgpt", job.codex_alias.?);
    try std.testing.expect(job.keys[@intCast(@backingInt(ProviderId.openai_codex))] == null);
    MetadataFixture.finish(&session);
    try std.testing.expect(Session.pollModels(&session, true));
    try std.testing.expectEqual(@as(usize, 1), Fixture.acquires.load(.monotonic));
    const listed = LayeredMetadataFixture.row(&session.metadata_cache.directory, .openai_codex, "gpt-fixture");
    try std.testing.expectEqual(@as(?u32, 65536), listed.tokens);
    try std.testing.expectEqual(p.Protocol.responses, listed.protocol);
    var saved = try metadata.load(&session.store.root);
    defer saved.deinit(session.store.root.allocator);
    try std.testing.expect(saved.refresh[@intCast(@backingInt(ProviderId.openai_codex))].successful);
    try std.testing.expectEqual(metadata.codexSource("chatgpt", "fake-codex-access"), saved.codex_source.?);
    try std.testing.expect(session.metadata_job == null);
    // A pending reauthentication keeps the last good list and issues no send.
    Fixture.reauth.store(true, .monotonic);
    session.metadata_wall_ms = 9999;
    try Session.refreshModels(&session);
    MetadataFixture.finish(&session);
    try std.testing.expect(Session.pollModels(&session, true));
    try std.testing.expectEqual(@as(usize, 2), Fixture.acquires.load(.monotonic));
    try std.testing.expectEqual(@as(?u32, 65536), LayeredMetadataFixture.row(&session.metadata_cache.directory, .openai_codex, "gpt-fixture").tokens);
    var failed = try metadata.load(&session.store.root);
    defer failed.deinit(session.store.root.allocator);
    try std.testing.expect(!failed.refresh[@intCast(@backingInt(ProviderId.openai_codex))].successful);
}
test "Codex suggestion directory isolates listed and declared models across two logins" {
    const t = std.testing;
    const login_a = "fixture.eyJodHRwczovL2FwaS5vcGVuYWkuY29tL2F1dGgiOnsiY2hhdGdwdF9hY2NvdW50X2lkIjoiZml4dHVyZS1hY2NvdW50In19.sig";
    const login_b = "fixture.eyJodHRwczovL2FwaS5vcGVuYWkuY29tL2F1dGgiOnsiY2hhdGdwdF9hY2NvdW50X2lkIjoiZml4dHVyZS1hY2NvdW50LWIifX0.sig";
    const codex = "\"base_url\":\"https://chatgpt.com/backend-api/codex\",\"kind\":\"openai_codex\",\"codex_oauth\":{\"expires_at_ms\":4102444800000,\"refresh_token\":\"refresh-canary\",\"access_token\":\"";
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    try writeSessionTestConfig(fixture.tmp.dir, "{\"llm\":{\"default\":\"p/main\",\"providers\":{\"p\":{\"base_url\":\"https://primary.invalid\",\"api_key\":\"fixture-primary\",\"models\":{\"main\":{\"protocol\":\"responses\",\"context_tokens\":8192}}}," ++
        "\"a\":{" ++ codex ++ login_a ++ "\"},\"models\":{\"gone\":{\"context_tokens\":8192}}}," ++
        "\"b\":{" ++ codex ++ login_b ++ "\"},\"models\":{\"mine\":{\"context_tokens\":32768},\"partial\":{\"protocol\":\"responses\"}}}}}}");
    const mask = metadata.bit(.openai_codex);
    var list = try metadata.parseListing(t.allocator, "{\"models\":[{\"slug\":\"only-a\",\"visibility\":\"list\",\"context_window\":65536},{\"slug\":\"partial\",\"visibility\":\"list\",\"context_window\":65536}]}", .openai_codex);
    defer list.deinit(t.allocator);
    list.codex_source = metadata.codexSource("a", login_a);
    {
        var seed = try fixture.open(.{});
        defer seed.deinit();
        var cache = try metadata.commitAt(&seed.store.root, mask, list, 1);
        cache.deinit(t.allocator);
    }
    var session = try fixture.open(.{});
    defer session.deinit();
    const app = session.app.?;
    for ([_][]const u8{ "a/gone", "b/only-a", "b/partial" }) |name| {
        try t.expectError(error.UnknownSuggestionModel, Session.setSuggestionModel(&session, .{ .model = name }));
    }
    for ([_][]const u8{ "a/only-a", "b/mine" }, [_]u32{ 65536, 32768 }) |name, capacity| {
        try Session.setSuggestionModel(&session, .{ .model = name });
        const work = try app.prepareSelectedSuggestion(t.allocator, &session.store, &fixture.env, "question", "answer");
        defer work.destroy();
        try t.expectEqual(capacity, work.config.model.context_tokens);
        try t.expectEqualStrings(name[0..1], work.config.selected_provider.?);
    }
    try Session.setSuggestionModel(&session, .{ .model = "a/only-a" });
    // Re-read disk at preparation, even if the open picker still has A's list.
    // No token may authorize a different alias, nor an alias a different token.
    for ([_]?@TypeOf(list.codex_source.?){ metadata.codexSource("b", login_a), metadata.codexSource("a", login_b), null }) |other| {
        list.codex_source = other;
        var next = try metadata.commitAt(&session.store.root, mask, list, 2);
        next.deinit(t.allocator);
        try t.expectError(error.SuggestionModelUnavailable, app.prepareSelectedSuggestion(t.allocator, &session.store, &fixture.env, "question", "answer"));
    }
}

test "new llm pending startup and custom login activate without inference" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    var session = try fixture.open(.{});
    defer session.deinit();
    try std.testing.expect(session.app == null);
    try std.testing.expectEqualStrings("", session.connection().current().model);
    try std.testing.expect(session.connection().current().selection_name == null);
    try std.testing.expectEqual(@as(usize, 0), session.connection().current().model_providers.len);
    try std.testing.expectEqual(@as(usize, 0), Session.initialHistory(&session).len);
    try std.testing.expect(session.settings_notice != null);
    try session.connection().configure("fake-custom-key");
    try std.testing.expectEqualStrings("Bearer fake-custom-key", session.app.?.client.authorization);
    const logged_in = session.connection().current();
    try std.testing.expectEqual(@as(usize, 1), logged_in.model_providers.len);
    try std.testing.expectEqualStrings("archive", logged_in.model_providers[0].name);
    try std.testing.expect(logged_in.model_providers[0].allow_custom);
    try std.testing.expectEqualStrings("archive/saved", logged_in.selection_name.?);
    try std.testing.expectEqualStrings("archive/saved", session.global_config.?.value.registry.?.default);
    // The display starts at zero even though the request budget includes tools.
    const fresh = logged_in.initial_context.?;
    try std.testing.expectEqual(@as(u64, 0), fresh.tokens);
    try std.testing.expectEqual(@as(u64, 65536), fresh.limit);
    try std.testing.expect(fresh.known and fresh.estimated == 0);
    try std.testing.expect(session.app.?.runtime.estimatedTokens() > 0);
    // The no-checkpoint fallback itself also remains fresh known zero.
    session.initial_context = null;
    const fallback = session.connection().current().initial_context.?;
    try std.testing.expectEqual(@as(u64, 0), fallback.tokens);
    try std.testing.expectEqual(@as(u64, 65536), fallback.limit);
    // Without a live runtime there is no next-request estimate to report.
    try std.testing.expect(fallback.known and fallback.estimated == 0);
    try std.testing.expect(!session.app.?.journal.started);
    try std.testing.expect(!try session.saveOnExit());
}
test "checkpoint usage is display only without key and in read only viewers" {
    const Counter = struct {
        events: usize = 0,
        authorizations: usize = 0,
        fn emit(raw: ?*anyopaque, _: r.Event, _: *const p.Cancellation) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.events += 1;
        }
        fn authorize(raw: ?*anyopaque, _: r.Permission, _: *const p.Cancellation) !r.Decision {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.authorizations += 1;
            return .allow_once;
        }
    };
    for ([_]?u64{ 77, 0, null }) |reported| {
        var fixture = try SessionTestFixture.init();
        defer fixture.deinit();
        const id = blk: {
            var source = try fixture.open(.{});
            defer source.deinit();
            try source.connection().configure("fake-archive-original");
            try seedSessionTestHistory(&source);
            source.app.?.runtime.last_context_tokens = reported;
            try std.testing.expect(try source.saveOnExit());
            break :blk source.session_id;
        };
        // The live model's resolved limit, not the old checkpoint's 65536.
        try writeSessionTestConfig(fixture.tmp.dir,
            \\{"llm":{"default":"archive/saved","providers":{"archive":{"base_url":"https://archive.invalid/v1","models":{"saved":{"protocol":"chat","context_tokens":131072}}}}}}
        );
        var counter: Counter = .{};
        const host = r.Host{ .context = &counter, .emit_fn = Counter.emit, .authorize_fn = Counter.authorize };
        var no_key = try Session.initWithOptions(std.testing.allocator, std.testing.io, &fixture.env, fixture.home, host, .{ .resume_session = id });
        defer no_key.deinit();
        try std.testing.expect(!no_key.read_only and no_key.app == null);
        try std.testing.expect(no_key.loaded_checkpoint != null and no_key.initial_context == null);
        const expected = r.ContextSnapshot{ .tokens = reported orelse 0, .limit = 131072, .known = reported != null };
        const pending = no_key.connection().current();
        try std.testing.expect(pending.runtime == null);
        try std.testing.expectEqualDeep(expected, pending.initial_context.?);
        try expectSessionTestHistory(&no_key);

        // Even with a usable key, a second reader must not acquire send rights.
        try writeSessionTestConfig(fixture.tmp.dir,
            \\{"llm":{"default":"archive/saved","providers":{"archive":{"base_url":"https://archive.invalid/v1","api_key":"fake-reader-key","models":{"saved":{"protocol":"chat","context_tokens":131072}}}}}}
        );
        var reader = try Session.initWithOptions(std.testing.allocator, std.testing.io, &fixture.env, fixture.home, host, .{ .resume_session = id });
        defer reader.deinit();
        try std.testing.expect(reader.read_only and reader.app == null);
        try std.testing.expect(reader.loaded_checkpoint != null and reader.initial_context == null);
        const viewed = reader.connection().current();
        try std.testing.expect(viewed.runtime == null);
        try std.testing.expectEqualDeep(expected, viewed.initial_context.?);
        try expectSessionTestHistory(&reader);
        try std.testing.expectError(error.ResumeReadOnly, reader.connection().configure("fake-not-published"));
        try std.testing.expectEqual(@as(usize, 0), counter.events);
        try std.testing.expectEqual(@as(usize, 0), counter.authorizations);
    }
}
test "resume without key displays and saves history then custom login imports it exactly once" {
    const Counter = struct {
        started: usize = 0,
        fn emit(raw: ?*anyopaque, event: r.Event, _: *const @import("../core/protocol.zig").Cancellation) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (event == .tool_started) self.started += 1;
        }
        fn authorize(_: ?*anyopaque, _: r.Permission, _: *const @import("../core/protocol.zig").Cancellation) !r.Decision {
            return .allow_once;
        }
    };
    var counter: Counter = .{};
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    const id = try fixture.saveHistory();
    // Actual new-format fixture removes the saved inline key.
    try writeSessionTestConfig(fixture.tmp.dir, session_test_config);
    var resumed = try Session.initWithOptions(std.testing.allocator, std.testing.io, &fixture.env, fixture.home, .{ .context = &counter, .emit_fn = Counter.emit, .authorize_fn = Counter.authorize }, .{ .resume_session = id });
    defer resumed.deinit();
    try std.testing.expect(resumed.app == null);
    try std.testing.expect(resumed.loaded_checkpoint != null);
    try expectSessionTestHistory(&resumed);
    try std.testing.expect(try resumed.saveOnExit());
    try resumed.connection().configure("fake-custom-login");
    try std.testing.expect(resumed.loaded_checkpoint == null);
    try std.testing.expect(resumed.loaded_selection == null);
    try expectSessionTestHistory(&resumed);
    try std.testing.expectEqual(@as(u64, 13), resumed.app.?.journal.seq);
    try std.testing.expectEqual(@as(u64, 2), resumed.app.?.journal.turn);
    try std.testing.expectEqual(@as(u64, 77), resumed.initial_context.?.tokens);
    try std.testing.expect(resumed.app.?.journal.resumed);
    try resumed.connection().selectModel("archive/saved");
    try expectSessionTestHistory(&resumed);
    try std.testing.expectEqual(@as(usize, 0), counter.started);
    try std.testing.expectEqual(@as(u64, 0), resumed.app.?.runtime.permission_id);
}
