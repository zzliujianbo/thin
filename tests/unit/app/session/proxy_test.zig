test "proxy refresh switches helper routes while primary client and history stay frozen" {
    const a = std.testing.allocator;
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    try writeSessionTestConfig(fixture.tmp.dir, proxy_helper_config);
    try fixture.env.put("PROXY_AUX_KEY", "fake-aux-key");
    try fixture.env.put("PROXY_IMG_KEY", "fake-img-key");
    var session = try fixture.open(.{});
    defer session.deinit();
    const app = session.app.?;
    const auth = app.client.authorization.ptr;
    const session_id = app.client.session_id;
    const messages = app.runtime.messages().len;
    const image_before = app.image_client.?;
    try std.testing.expect(image_before.transport.route.proxy_url == null);

    try proxyToggle(&session, "aux/native/raw", true);
    // The auxiliary owner is replaced, even when its own route did not change.
    try std.testing.expect(app.image_client.? != image_before);
    try std.testing.expect(app.image_client.?.transport.route.proxy_url == null);
    try std.testing.expectEqual(@as(usize, 2), session.global_config.?.value.proxy.?.models.len);
    // The primary transport, auth, model, session and history never move.
    try std.testing.expect(app.client.authorization.ptr == auth);
    try std.testing.expectEqual(session_id, app.client.session_id);
    try std.testing.expect(app.client.config == &app.config.value);
    try std.testing.expectEqualStrings("chat", app.config.value.model.name);
    try std.testing.expectEqualStrings("main", app.config.value.selected_provider.?);
    try std.testing.expectEqual(@as(usize, 1), app.config.value.proxy.?.models.len);
    try std.testing.expectEqual(messages, app.runtime.messages().len);
    var helper_route = false;
    for (session.global_config.?.value.proxy.?.models) |name| {
        if (std.mem.eql(u8, name, "aux/native/raw")) helper_route = true;
    }
    try std.testing.expect(helper_route);

    // Removing the membership leaves the image route direct.
    try proxyToggle(&session, "aux/native/raw", false);
    try std.testing.expect(app.image_client.?.transport.route.proxy_url == null);
    try std.testing.expectEqual(@as(usize, 1), session.global_config.?.value.proxy.?.models.len);
    // A membership for an unrelated model still does not route image calls.
    try proxyToggle(&session, "aux/native/raw", true);
    try std.testing.expect(app.image_client.?.transport.route.proxy_url == null);

    try proxyToggle(&session, "img/deepseek-flash", true);
    try std.testing.expectEqualStrings("http://127.0.0.1:18080", app.image_client.?.transport.route.proxy_url.?);
    const current = session.connection().current();
    try std.testing.expectEqual(@as(usize, 3), current.proxy_models.len);

    try proxyToggle(&session, "main/chat", true);
    try std.testing.expectEqualStrings("http://127.0.0.1:18080", app.image_client.?.transport.route.proxy_url.?);
    try std.testing.expectEqual(@as(usize, 4), session.connection().current().proxy_models.len);
    try std.testing.expect(app.client.route.proxy_url == null);

    // An ordinary preference save must not revoke the already installed helper
    // routes or republish a primary client. The rebuilt memory coordinator must
    // keep the latest list rather than reverting to the frozen proxy config.
    const image_now = app.image_client.?;
    const connection = session.connection();
    try connection.preference_fn.?(connection.context, .compaction_enabled, 0);
    try std.testing.expect(app.image_client.? == image_now);
    try std.testing.expectEqualStrings("http://127.0.0.1:18080", app.image_client.?.transport.route.proxy_url.?);
    try std.testing.expectEqual(@as(usize, 4), session.global_config.?.value.proxy.?.models.len);
    try std.testing.expect(app.client.authorization.ptr == auth);
    try std.testing.expect(app.client.config == &app.config.value);
    try std.testing.expect(app.client.route.proxy_url == null);
    try std.testing.expectEqual(@as(usize, 1), app.config.value.proxy.?.models.len);
    try std.testing.expectEqualStrings("chat", app.config.value.model.name);
    try std.testing.expect(!app.config.value.limits.compaction_enabled);
    try connection.preference_fn.?(connection.context, .show_reported_usage, 0);
    try std.testing.expect(!app.config.value.limits.show_reported_usage);
    try std.testing.expect(app.image_client.? == image_now);
    try std.testing.expectEqual(@as(usize, 4), session.global_config.?.value.proxy.?.models.len);

    const persisted = try readSessionConfigBytes(fixture.tmp.dir);
    defer a.free(persisted);
    var parsed = try cfg.parse(a, persisted);
    defer cfg.release(&parsed);
    try std.testing.expectEqual(@as(usize, 4), parsed.value.proxy.?.models.len);
    try std.testing.expectEqualStrings("img/deepseek-flash", parsed.value.proxy.?.models[2]);
    try std.testing.expectEqualStrings("main/chat", parsed.value.proxy.?.models[3]);
    try std.testing.expect(!parsed.value.limits.show_reported_usage);
}
test "suggestion Settings publish only logged text routes and save independently of primary" {
    const t = std.testing;
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    try writeSessionTestConfig(fixture.tmp.dir, proxy_session_config);
    try fixture.env.put("PROXY_AUX_KEY", "synthetic-aux");
    var session = try fixture.open(.{});
    defer session.deinit();
    const app = session.app.?;
    const primary = app.client.authorization.ptr;
    const conn = session.connection();
    const set = conn.suggestion_model_fn.?;
    const state = conn.current();
    try t.expect(state.suggestion_model == null);
    try t.expectEqual(@as(usize, 3), state.suggestion_models.len);
    try t.expectEqualStrings("main/chat", state.suggestion_models[0].name);
    try t.expectEqualStrings("aux/review/raw/id", state.suggestion_models[1].name);
    try t.expectEqualStrings("aux/native/raw", state.suggestion_models[2].name);
    try t.expectError(error.UnknownSuggestionModel, set(conn.context, .{ .model = "unlogged/m" }));
    try t.expectError(error.UnknownSuggestionModel, set(conn.context, .{ .model = "aux/unknown/raw" }));
    try set(conn.context, .{ .model = "aux/review/raw/id" });
    try conn.preference_fn.?(conn.context, .show_reported_usage, 0);
    try t.expectEqualStrings("aux/review/raw/id", conn.current().suggestion_model.?);
    try t.expectEqualStrings("aux/review/raw/id", app.config.value.suggestion.model.?);
    try t.expectEqualStrings("main/chat", session.global_config.?.value.registry.?.default);
    const saved = try readSessionConfigBytes(fixture.tmp.dir);
    defer t.allocator.free(saved);
    var parsed = try cfg.parse(t.allocator, saved);
    defer cfg.release(&parsed);
    try t.expectEqualStrings("aux/review/raw/id", parsed.value.suggestion.model.?);
    session.suggestion_view = (suggestion.Result{ .ready = .from("previous offer") }).view(11);
    try writeSessionTestConfig(fixture.tmp.dir, proxy_session_config);
    try t.expectError(error.AuthVersionConflict, set(conn.context, .off));
    try t.expectEqualStrings("previous offer", session.suggestionView().text.slice());
    try t.expectEqual(@as(u64, 11), session.suggestion_view.generation);
    try t.expectEqualStrings("aux/review/raw/id", conn.current().suggestion_model.?);
    try t.expectEqualStrings("aux/review/raw/id", app.config.value.suggestion.model.?);
    try t.expect(app.client.authorization.ptr == primary);
    try t.expectEqualStrings("chat", app.runtime.config.model.name);
    try writeSessionTestConfig(fixture.tmp.dir, saved);
    try set(conn.context, .off);
    try t.expect(conn.current().suggestion_model == null and app.config.value.suggestion.model == null);
    try t.expectEqual(.idle, session.suggestionView().status);
    try t.expectEqual(@as(u64, 12), session.suggestion_view.generation);
    var cleared = try session.store.loadExisting();
    defer cfg.release(&cleared);
    try t.expect(cleared.value.suggestion.model == null);
    try t.expectEqualStrings("main/chat", cleared.value.registry.?.default);
}

test "stale suggestion credential keeps selection while the primary turn still runs" {
    const t = std.testing;
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    try writeSessionTestConfig(fixture.tmp.dir, proxy_session_config);
    try fixture.env.put("PROXY_AUX_KEY", "synthetic-aux");
    {
        var session = try fixture.open(.{});
        defer session.deinit();
        const conn = session.connection();
        try conn.suggestion_model_fn.?(conn.context, .{ .model = "aux/native/raw" });
    }
    try fixture.env.put("PROXY_AUX_KEY", "");
    var session = try fixture.open(.{});
    defer session.deinit();
    const conn = session.connection();
    const state = conn.current();
    try t.expectEqualStrings("aux/native/raw", state.suggestion_model.?);
    try t.expectEqual(@as(usize, 1), state.suggestion_models.len);
    try t.expectEqualStrings("main/chat", state.suggestion_models[0].name);
    try t.expectError(error.UnknownSuggestionModel, conn.suggestion_model_fn.?(conn.context, .{ .model = "aux/native/raw" }));
    const Primary = struct {
        calls: usize = 0,
        fn call(raw: *anyopaque, _: std.mem.Allocator, request: p.Request, _: p.ModelSink) !p.Outcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try t.expectEqualStrings("chat", request.scope.model);
            self.calls += 1;
            return .{ .success = .{ .message = .{ .role = .assistant, .blocks = &.{.{ .text = "primary answer" }} }, .finish = .stop } };
        }
    };
    var primary = Primary{};
    const app = session.app.?;
    app.runtime.model = .{ .context = &primary, .call_fn = Primary.call };
    var cancel: p.Cancellation = .{};
    try t.expectEqual(r.Status.success, (try app.runtime.run("owned primary turn", &cancel)).status);
    try t.expectEqual(@as(usize, 1), primary.calls);
}

test "proxy membership CAS conflict rolls back declaration and helper ownership" {
    const a = std.testing.allocator;
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    try writeSessionTestConfig(fixture.tmp.dir, proxy_helper_config);
    try fixture.env.put("PROXY_AUX_KEY", "fake-aux-key");
    try fixture.env.put("PROXY_IMG_KEY", "fake-img-key");
    var session = try fixture.open(.{});
    defer session.deinit();
    const app = session.app.?;
    try proxyToggle(&session, "img/deepseek-flash", true);
    const saved = try readSessionConfigBytes(fixture.tmp.dir);
    defer a.free(saved);
    const helper = app.image_client.?;
    try std.testing.expectEqualStrings("http://127.0.0.1:18080", helper.transport.route.proxy_url.?);
    const auth = app.client.authorization.ptr;
    try fixture.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".thin/config.json", .data = "{}" });
    try std.testing.expectError(error.AuthVersionConflict, proxyToggle(&session, "main/chat", true));
    try std.testing.expectEqual(@as(usize, 2), session.global_config.?.value.proxy.?.models.len);
    try std.testing.expect(app.image_client.? == helper);
    try std.testing.expectEqualStrings("http://127.0.0.1:18080", helper.transport.route.proxy_url.?);
    try std.testing.expect(app.client.authorization.ptr == auth);
    try std.testing.expect(app.client.config == &app.config.value);
    try std.testing.expectEqual(@as(usize, 1), app.config.value.proxy.?.models.len);
    const failed = try readSessionConfigBytes(fixture.tmp.dir);
    defer a.free(failed);
    try std.testing.expectEqualStrings("{}", failed);
    try fixture.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".thin/config.json", .data = saved });
    try proxyToggle(&session, "main/chat", true);
    try std.testing.expectEqualStrings("http://127.0.0.1:18080", app.image_client.?.transport.route.proxy_url.?);
    try std.testing.expectEqual(@as(usize, 3), session.global_config.?.value.proxy.?.models.len);
}
test "pending snapshot adopts an explicit proxy save without activating a route" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    try writeSessionTestConfig(fixture.tmp.dir, proxy_pending_config);
    try fixture.env.put("PROXY_AUX_KEY", "fake-aux-key");
    var session = try fixture.open(.{});
    defer session.deinit();
    try std.testing.expect(session.app == null);
    try proxyToggle(&session, "aux/other/raw", false);
    try std.testing.expect(session.app == null);
    try std.testing.expectEqual(@as(usize, 1), session.pending.?.value.proxy.?.models.len);
    try proxyToggle(&session, "aux/other/raw", true);
    try std.testing.expect(session.app == null);
    try std.testing.expectEqual(@as(usize, 2), session.pending.?.value.proxy.?.models.len);
    try std.testing.expectEqualStrings("aux/native/raw", session.pending.?.value.proxy.?.models[0]);
    try std.testing.expectEqualStrings("aux/other/raw", session.pending.?.value.proxy.?.models[1]);
    // Validation still rejects an undeclared raw ID before any write.
    try std.testing.expectError(error.UnknownProxyModel, proxyToggle(&session, "aux/undecided", true));
    try std.testing.expectEqual(@as(usize, 2), session.pending.?.value.proxy.?.models.len);
}
test "proxy endpoint save keeps members and moves only independent helpers" {
    const a = std.testing.allocator;
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    try writeSessionTestConfig(fixture.tmp.dir, proxy_helper_config);
    try fixture.env.put("PROXY_AUX_KEY", "fake-aux-key");
    try fixture.env.put("PROXY_IMG_KEY", "fake-img-key");
    var session = try fixture.open(.{});
    defer session.deinit();
    const app = session.app.?;
    const auth = app.client.authorization.ptr;
    const session_id = app.client.session_id;
    const messages = app.runtime.messages().len;
    const image_before = app.image_client.?;
    try std.testing.expect(image_before.transport.route.proxy_url == null);

    // Install exact memberships so every independent helper uses the route.
    try proxyToggle(&session, "aux/native/raw", true);
    try std.testing.expect(app.image_client.?.transport.route.proxy_url == null);
    try proxyToggle(&session, "img/deepseek-flash", true);
    try std.testing.expectEqualStrings("http://127.0.0.1:18080", app.image_client.?.transport.route.proxy_url.?);
    try proxyToggle(&session, "main/chat", true);
    try std.testing.expectEqualStrings("http://127.0.0.1:18080", app.image_client.?.transport.route.proxy_url.?);

    const saved = try readSessionConfigBytes(fixture.tmp.dir);
    defer a.free(saved);
    // Surrounding whitespace and an identical host/port are no-write no-ops.
    const before_noop = app.image_client.?;
    try setProxyEndpoint(&session, "  127.0.0.1:18080\n");
    try std.testing.expect(app.image_client.? == before_noop);
    try std.testing.expectEqualStrings("http://127.0.0.1:18080", before_noop.transport.route.proxy_url.?);
    const after_noop = try readSessionConfigBytes(fixture.tmp.dir);
    defer a.free(after_noop);
    try std.testing.expectEqualStrings(saved, after_noop);
    var parsed_before = try cfg.parse(a, after_noop);
    defer cfg.release(&parsed_before);

    try setProxyEndpoint(&session, "[2001:db8::5]:8443");
    var state = session.connection().current();
    try std.testing.expect(state.proxy_configured);
    try std.testing.expectEqualStrings("2001:db8::5", state.proxy_address.?);
    try std.testing.expectEqual(@as(u16, 8443), state.proxy_port);
    try std.testing.expectEqual(@as(usize, 4), state.proxy_models.len);
    // Auxiliary owners follow the new endpoint with the same exact members.
    try std.testing.expectEqualStrings("http://[2001:db8::5]:8443", app.image_client.?.transport.route.proxy_url.?);
    try std.testing.expectEqual(@as(usize, 4), session.global_config.?.value.proxy.?.models.len);

    // The primary client, auth, identity and history never move; its frozen
    // declaration keeps the original endpoint and allowlist.
    try std.testing.expect(app.client.authorization.ptr == auth);
    try std.testing.expectEqual(session_id, app.client.session_id);
    try std.testing.expect(app.client.config == &app.config.value);
    try std.testing.expectEqualStrings("chat", app.config.value.model.name);
    try std.testing.expectEqual(messages, app.runtime.messages().len);
    try std.testing.expect(app.client.route.proxy_url == null);
    try std.testing.expectEqualStrings("127.0.0.1", app.config.value.proxy.?.address);
    try std.testing.expectEqual(@as(usize, 1), app.config.value.proxy.?.models.len);

    // An ordinary preference save must not revert helper routes to the frozen
    // primary endpoint, and must keep unrelated settings intact.
    const image_now = app.image_client.?;
    const connection = session.connection();
    try connection.preference_fn.?(connection.context, .compaction_enabled, 0);
    try std.testing.expect(app.image_client.? == image_now);
    try std.testing.expectEqualStrings("http://[2001:db8::5]:8443", app.image_client.?.transport.route.proxy_url.?);
    try std.testing.expect(!app.config.value.limits.compaction_enabled);
    try std.testing.expect(app.client.authorization.ptr == auth);

    // CAS conflict rolls the declaration, disk and helper ownership back.
    const persisted = try readSessionConfigBytes(fixture.tmp.dir);
    defer a.free(persisted);
    const image_before_conflict = app.image_client.?;
    try fixture.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".thin/config.json", .data = "{}" });
    try std.testing.expectError(error.AuthVersionConflict, setProxyEndpoint(&session, "192.0.2.5:8888"));
    try std.testing.expectEqualStrings("2001:db8::5", session.global_config.?.value.proxy.?.address);
    try std.testing.expect(app.image_client.? == image_before_conflict);
    try std.testing.expectEqualStrings("http://[2001:db8::5]:8443", image_before_conflict.transport.route.proxy_url.?);
    try std.testing.expect(app.client.authorization.ptr == auth);
    const failed = try readSessionConfigBytes(fixture.tmp.dir);
    defer a.free(failed);
    try std.testing.expectEqualStrings("{}", failed);
    try fixture.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".thin/config.json", .data = persisted });

    // Clearing disables the proxy everywhere and removes it from disk state.
    try setProxyEndpoint(&session, " \t ");
    state = session.connection().current();
    try std.testing.expect(!state.proxy_configured);
    try std.testing.expect(state.proxy_address == null);
    try std.testing.expectEqual(@as(u16, 0), state.proxy_port);
    try std.testing.expectEqual(@as(usize, 0), state.proxy_models.len);
    try std.testing.expect(app.image_client.?.transport.route.proxy_url == null);
    try std.testing.expect(app.client.authorization.ptr == auth);
    try std.testing.expect(app.client.config == &app.config.value);
    try std.testing.expectEqual(messages, app.runtime.messages().len);
    const cleared = try readSessionConfigBytes(fixture.tmp.dir);
    defer a.free(cleared);
    try std.testing.expect(std.mem.find(u8, cleared, "\"proxy\"") == null);
    var parsed_cleared = try cfg.parse(a, cleared);
    defer cfg.release(&parsed_cleared);
    try std.testing.expect(parsed_cleared.value.proxy == null);
    try std.testing.expectEqualStrings("img/deepseek-flash", parsed_cleared.value.image.model.?);
}
test "pending proxy endpoint save updates the pending snapshot only" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    try writeSessionTestConfig(fixture.tmp.dir, proxy_pending_config);
    try fixture.env.put("PROXY_AUX_KEY", "fake-aux-key");
    var session = try fixture.open(.{});
    defer session.deinit();
    try std.testing.expect(session.app == null);
    try setProxyEndpoint(&session, "192.0.2.7:1080");
    try std.testing.expectEqualStrings("192.0.2.7", session.pending.?.value.proxy.?.address);
    try std.testing.expectEqual(@as(u16, 1080), session.pending.?.value.proxy.?.port);
    try std.testing.expectEqual(@as(usize, 1), session.pending.?.value.proxy.?.models.len);
    try std.testing.expectEqualStrings("aux/native/raw", session.pending.?.value.proxy.?.models[0]);
    try setProxyEndpoint(&session, "");
    try std.testing.expect(session.pending.?.value.proxy == null);
    try std.testing.expect(session.app == null);
}

test "OpenRouter login on daemon setup refreshes only its public directory once without activating or switching models" {
    const t = std.testing;
    const Fixture = struct {
        fn fetch(a: std.mem.Allocator, _: metadata.Request, id: ProviderId, key: ?[]const u8) !metadata.Listing {
            if (id != .openrouter or key != null) return error.UnexpectedRequest;
            return metadata.parseListing(a,
                \\{"data":[{"id":"vendor/new-model","context_length":65536,"architecture":{"input_modalities":["text"],"output_modalities":["text"]},"supported_parameters":["tools"]}]}
            , id);
        }
    };
    for ([_]bool{ false, true }) |enabled| {
        var fixture = try SessionTestFixture.init();
        defer fixture.deinit();
        var session = try fixture.open(.{ .setup_only = true, .auto_refresh_models = enabled });
        defer session.deinit();
        session.metadata_fetch = Fixture.fetch;
        session.metadata_dev_fetch = MetadataFixture.dev;
        const connection = session.connection();
        try t.expect(!Session.pollModels(&session, true));
        try connection.configureProvider(.openrouter, "fixture-router");
        try t.expect(!Session.pollModels(&session, false));
        try t.expectEqual(enabled, Session.pollModels(&session, true));
        if (!enabled) {
            try t.expect(session.metadata_job == null and session.metadata_login_pending == 0);
            continue;
        }
        try t.expectEqual(metadata.bit(.openrouter), session.metadata_job.?.requested);
        MetadataFixture.finish(&session);
        try t.expect(Session.pollModels(&session, true));
        try t.expect(session.metadata_refresh.origin == .login and session.metadata_refresh.result == .official_updated);
        try t.expect(!Session.pollModels(&session, true));
        try t.expect(session.metadata_job == null and session.app == null);
        for (connection.current().models) |model| {
            if (std.mem.eql(u8, model.name, "openrouter/vendor/new-model")) break;
        } else return error.MissingOpenRouterCandidate;

        try Session.refreshModels(&session);
        try t.expectEqual(metadata.bit(.openrouter), session.metadata_job.?.requested);
        MetadataFixture.finish(&session);
        try t.expect(Session.pollModels(&session, true));
        try t.expect(session.metadata_refresh.origin == .manual and session.metadata_refresh.result == .official_updated);
    }
}
