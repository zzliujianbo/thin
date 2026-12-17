test "browser login client IPC publishes the URL and submits the callback only to its worker" {
    var pair = try pairOf(testing.allocator);
    defer pair.deinit();
    const client = pair.client;
    var peer = try std.Io.concurrent(testing.io, serveBrowserLogin, .{&pair});
    var joined = false;
    defer if (!joined) {
        peer.cancel(testing.io) catch {};
    };
    _ = try client.perform(5, .{ .codex_login = .{ .action = .start, .generation = 0 } });
    try testing.expectEqualStrings(browser_test_url, client.state.codex_login.authorizationUrl());
    try testing.expectEqual(codex_login.Status.pending, client.state.codex_login.status);
    _ = try client.perform(5, .{ .codex_login = .{ .action = .{ .submit = browser_test_callback }, .generation = client.state.codex_login.generation } });
    joined = true;
    try peer.await(testing.io);
    try testing.expectEqual(codex_login.Status.succeeded, client.state.codex_login.status);
    try testing.expectEqualStrings("", client.state.codex_login.authorizationUrl());
    try expectNoFrame(&pair);
}

test "browser callback admission rejects invalid or detached input without IPC" {
    var pair = try connectClientWithControl(testing.allocator);
    defer pair.deinit();
    const oversized: [codex_login.max_callback_bytes + 1]u8 = @splat('x');
    for ([_][]const u8{ "", &oversized, "x\x00y", "\xff" }) |bytes| {
        try testing.expectError(error.InvalidInput, Client.codexLoginFn(pair.client, .{ .submit = bytes }, 1));
    }
    try testing.expectError(error.InvalidSequence, Client.codexLoginFn(pair.client, .start, 1));
    try testing.expect(pair.client.conn == null);
    try testing.expectError(error.StaleControl, Client.codexLoginFn(pair.client, .{ .submit = browser_test_callback }, 1));
    try expectNoFrame(&pair);
}

test "refresh snapshot validates typed fields and keeps a later result over delayed watch" {
    const Fixture = struct {
        fn deliver(c: *Client, event: refresh_event.Event, ordered: bool) !void {
            var out = protocol.Out.init(testing.allocator);
            defer out.deinit();
            try out.ok(1);
            try protocol.encodeSnapshot(&out, .{ .session = c.session.?, .project = "/test", .owner = .foreground, .epoch = c.epoch, .metadata_refresh = event });
            const bytes = try out.finish();
            defer testing.allocator.free(bytes);
            var response = try parseObject(testing.allocator, bytes);
            defer response.deinit();
            try c.adoptSnapshotMode(&response, ordered);
        }
    };
    var pair = try pairOf(testing.allocator);
    defer pair.deinit();
    const c = pair.client;
    c.session = "0123456789abcdef0123456789abcdef".*;
    var done = (refresh_event.Event{}).begin(.manual);
    const started = done;
    done.publish(.finished, .official_failed);
    try Fixture.deliver(c, done, false);
    try Fixture.deliver(c, started, true);
    try Fixture.deliver(c, done, true);
    try testing.expectEqualDeep(done, c.cache.metadata_refresh);
    const next = done.begin(.automatic);
    try Fixture.deliver(c, next, true);
    try Fixture.deliver(c, done, false);
    c.rebuild();
    try testing.expectEqualDeep(next, c.state.metadata_refresh);
    for ([_][]const u8{
        "{}",
        "{\"metadata_refresh\":{}}",
        "{\"metadata_refresh\":{\"generation\":0,\"revision\":1,\"phase\":\"started\",\"result\":\"pending\",\"origin\":\"login\"}}",
        "{\"metadata_refresh\":{\"generation\":8,\"revision\":2,\"phase\":\"finished\",\"result\":\"pending\",\"origin\":\"manual\"}}",
        "{\"metadata_refresh\":{\"generation\":8,\"revision\":2,\"phase\":\"waiting_public\",\"result\":\"public_updated\",\"origin\":\"automatic\"}}",
    }) |json| {
        var invalid = try parseObject(testing.allocator, json);
        defer invalid.deinit();
        try testing.expectError(error.ProtocolError, decodeRefresh(invalid.object));
    }
}

test "suggestion snapshot rejects malformed and stale views before cache publication" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const c = pair.client;
    c.session = "0123456789abcdef0123456789abcdef".*;
    const prefix = "{\"snapshot\":{\"metadata_refresh\":null,\"session\":\"0123456789abcdef0123456789abcdef\",\"tasks\":{\"revision\":0,\"rows\":[]},\"background\":{\"active_count\":0,\"latest\":null,\"rows\":[]}";
    const field = ",\"suggestion\":";
    const ready = prefix ++ field ++ "{\"generation\":18446744073709551615,\"status\":\"ready\",\"text\":\"Next?\"}}}";
    const diagnostic = prefix ++ ",\"suggestion_diagnostic\":\"timeout\"" ++ field;
    var skipped = try parseObject(a, diagnostic ++ "{\"generation\":3,\"status\":\"idle\",\"text\":\"\"}}}");
    defer skipped.deinit();
    try c.adoptSnapshotMode(&skipped, true);
    try testing.expectEqual(suggestion.Diagnostic.timeout, c.cache.suggestion.diagnostic.?);
    var valid = try parseObject(a, ready);
    defer valid.deinit();
    try c.adoptSnapshot(&valid); // Read-only control RPC must not jump the display queue.
    try testing.expectEqual(.idle, c.cache.suggestion.status);
    try c.adoptSnapshotMode(&valid, true);
    try testing.expectEqual(std.math.maxInt(u64), c.cache.suggestion.generation);
    for ([_][]const u8{
        prefix ++ "}}",
        prefix ++ field ++ "null}}",
        diagnostic ++ "{\"generation\":3,\"status\":\"ready\",\"text\":\"Adopt me\"}}}",
        diagnostic ++ "{\"generation\":0,\"status\":\"idle\",\"text\":\"\"}}}",
        prefix ++ ",\"suggestion_diagnostic\":\"foreign text\"" ++ field ++ "{\"generation\":3,\"status\":\"idle\",\"text\":\"\"}}}",
        prefix ++ field ++ "{\"generation\":1,\"status\":\"ready\"}}}",
        prefix ++ field ++ "{\"generation\":0,\"status\":\"generating\",\"text\":\"\"}}}",
        prefix ++ field ++ "{\"generation\":4,\"status\":\"unknown\",\"text\":\"\"}}}",
        prefix ++ field ++ "{\"generation\":0,\"status\":\"model_unavailable\",\"text\":\"\"}}}",
        prefix ++ field ++ "{\"generation\":4,\"status\":\"channel_unavailable\",\"text\":\"Not adoptable\"}}}",
        prefix ++ field ++ "{\"generation\":\"4\",\"status\":\"idle\",\"text\":\"\"}}}",
        prefix ++ field ++ "{\"generation\":4,\"status\":\"generating\",\"text\":\"old\"}}}",
        prefix ++ field ++ "{\"generation\":4,\"status\":\"idle\",\"text\":\"\",\"extra\":false}}}",
        prefix ++ field ++ "{\"generation\":4,\"status\":\"ready\",\"text\":\"\"}}}",
        prefix ++ field ++ "{\"generation\":4,\"status\":\"ready\",\"text\":\"!command\\nsecond line\"}}}",
    }) |json| {
        var invalid = try parseObject(a, json);
        defer invalid.deinit();
        try testing.expectError(error.ProtocolError, c.adoptSnapshot(&invalid));
        try testing.expectEqualStrings("Next?", c.cache.suggestion.text.slice());
    }
    var command = try parseObject(a, prefix ++ field ++ "{\"generation\":18446744073709551615,\"status\":\"ready\",\"text\":\"!command\"}}}");
    defer command.deinit();
    try c.adoptSnapshotMode(&command, true);
    try testing.expectEqualStrings("!command", c.cache.suggestion.text.slice());
    var old = try parseObject(a, prefix ++ field ++ "{\"generation\":2,\"status\":\"ready\",\"text\":\"Old\"}}}");
    defer old.deinit();
    try testing.expectError(error.ProtocolError, c.adoptSnapshotMode(&old, true));
    c.session = "fedcba9876543210fedcba9876543210".*;
    try testing.expectError(error.ProtocolError, c.adoptSnapshotMode(&valid, true));
    c.loseView();
    try testing.expectEqual(.idle, c.state.suggestion.status);
    try testing.expectEqual(.idle, c.snap.suggestion.status);
}
test "client rejects private or misplaced fields in a browser login snapshot" {
    var pair = try pairOf(testing.allocator);
    defer pair.deinit();
    const prefix = "{\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":0,\"status\":\"idle\",\"text\":\"\"},\"tasks\":{\"revision\":0,\"rows\":[]},\"background\":{\"active_count\":0,\"latest\":null,\"rows\":[]},\"codex_login\":{\"generation\":1,\"failure\":null,";
    const suffix = "}}}";
    for ([_][]const u8{
        prefix ++ "\"status\":\"pending\",\"code\":\"old-device-code\"" ++ suffix,
        prefix ++ "\"status\":\"pending\",\"url\":\"\",\"callback\":\"private\"" ++ suffix,
        prefix ++ "\"status\":\"pending\",\"url\":\"" ++ browser_test_callback ++ "\"" ++ suffix,
        prefix ++ "\"status\":\"canceled\",\"url\":\"" ++ browser_test_url ++ "\"" ++ suffix,
    }) |json| {
        var response = try parseObject(testing.allocator, json);
        defer response.deinit();
        try testing.expectError(error.ProtocolError, pair.client.adoptSnapshot(&response));
        try testing.expect(!pair.client.cache.valid);
    }
}

test "worker settings callbacks carry the control epoch" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;

    // model_select, then the settings refresh and the snapshot refresh.
    try pair.reply(1, "\"selected\":true");
    try pair.reply(2, "\"available\":true,\"model\":\"m3\"");
    try pair.reply(3, "\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":0,\"status\":\"idle\",\"text\":\"\"},\"tasks\":{\"revision\":0,\"rows\":[]},\"background\":{\"active_count\":0,\"latest\":null,\"rows\":[]}}");
    try Client.selectModelFn(@ptrCast(client), "m3");

    const select = try readFrameJson(&pair, a);
    defer select.deinit();
    try std.testing.expectEqualStrings("model_select", select.value.object.get("op").?.string);
    try std.testing.expectEqualStrings("m3", select.value.object.get("name").?.string);
    try std.testing.expectEqual(@as(i64, 5), select.value.object.get("epoch").?.integer);

    const settings = try readFrameJson(&pair, a);
    defer settings.deinit();
    try std.testing.expectEqualStrings("settings", settings.value.object.get("op").?.string);
    try std.testing.expectEqual(@as(i64, 5), settings.value.object.get("epoch").?.integer);
    try std.testing.expect(settings.value.object.get("project") == null);
    try std.testing.expect(client.state.available);
}
test "initial settings keep baseline readiness gated until the reply returns" {
    var pair = try pairOf(testing.allocator);
    defer pair.deinit();
    const client = pair.client;
    client.need_history = true;
    client.initial_settings_loading = true;
    // A progress callback has now consumed the baseline, but the settings
    // reply which owns the control socket is still outstanding.
    client.need_history = false;
    client.rebuild();
    try testing.expect(!client.snap.available);
    client.initial_settings_loading = false;
    client.rebuild();
    try testing.expect(client.snap.available);
}
test "settings advisory keeps producer kind and id and rejects text-only replacements" {
    var pair = try pairOf(testing.allocator);
    defer pair.deinit();
    const client = pair.client;
    try adoptTestSettings(client, "{\"settings_notice\":{\"id\":8,\"kind\":\"warning\",\"text\":\"Ready\"}}");
    for ([_][]const u8{
        "{\"settings_notice\":\"Ready\"}",
        "{\"settings_notice\":{\"id\":9,\"text\":\"Ready\"}}",
        "{\"settings_notice\":{\"id\":0,\"kind\":\"plain\",\"text\":\"Ready\"}}",
    }) |invalid| try testing.expectError(error.ProtocolError, adoptTestSettings(client, invalid));
    try testing.expectEqual(@as(u64, 8), client.pubcfg.notice.?.event.id);
    try testing.expect(client.pubcfg.notice.?.kind == .warning);
    try adoptTestSettings(client, "{\"settings_notice\":{\"id\":9,\"kind\":\"plain\",\"text\":\"Ready\"}}");
    try testing.expectEqual(@as(u64, 9), client.pubcfg.notice.?.event.id);
    try testing.expect(client.pubcfg.notice.?.kind == .plain);
    try testing.expectEqualStrings("Ready", client.pubcfg.notice.?.text);
}

test "settings configuration revision ignores only root envelope and context" {
    var pair = try pairOf(testing.allocator);
    defer pair.deinit();
    const client = pair.client;
    try adoptTestSettings(client, "{\"id\":1,\"model\":\"m1\",\"effort\":\"high\",\"context\":{\"tokens\":1,\"known\":true,\"limit\":10},\"models\":[{\"name\":\"m1\",\"protocol\":\"chat\",\"context_tokens\":32768}]}");
    try testing.expectEqual(@as(u64, 1), client.configuration_revision);
    try testing.expectEqual(@as(usize, 1), client.pubcfg.models.len);
    try testing.expectEqualStrings("m1", client.pubcfg.models[0].name);
    try adoptTestSettings(client, "{\"models\":[{\"context_tokens\":32768,\"protocol\":\"chat\",\"name\":\"m1\"}],\"context\":{\"limit\":10,\"known\":true,\"tokens\":1},\"effort\":\"high\",\"model\":\"m1\",\"id\":2}");
    try testing.expectEqual(@as(u64, 1), client.configuration_revision);
    try adoptTestSettings(client, "{\"id\":3,\"model\":\"m1\",\"effort\":\"high\",\"context\":{\"tokens\":5,\"known\":false,\"limit\":20},\"models\":[{\"name\":\"m1\",\"protocol\":\"chat\",\"context_tokens\":32768}]}");
    try testing.expectEqual(@as(u64, 1), client.configuration_revision);
    const context = client.pubcfg.doc.?.value.object.get("context").?.object;
    try testing.expectEqual(@as(i64, 5), context.get("tokens").?.integer);
    try testing.expect(!context.get("known").?.bool);
    try testing.expectEqual(@as(i64, 20), context.get("limit").?.integer);
    client.rebuild();

    const changes = [_][]const u8{
        "{\"model\":\"m2\",\"effort\":\"high\",\"models\":[{\"name\":\"m1\",\"protocol\":\"chat\",\"context_tokens\":32768}]}",
        "{\"model\":\"m2\",\"effort\":\"low\",\"models\":[{\"name\":\"m1\",\"protocol\":\"chat\",\"context_tokens\":32768}]}",
        "{\"model\":\"m2\",\"effort\":\"low\",\"settings_notice\":{\"id\":1,\"kind\":\"warning\",\"text\":\"a\"},\"models\":[{\"name\":\"m1\",\"protocol\":\"chat\",\"context_tokens\":32768}]}",
        "{\"model\":\"m2\",\"effort\":\"low\",\"settings_notice\":{\"id\":1,\"kind\":\"warning\",\"text\":\"a\"},\"limits\":{\"command_timeout_ms\":42},\"models\":[{\"name\":\"m1\",\"protocol\":\"chat\",\"context_tokens\":32768}]}",
        "{\"model\":\"m2\",\"effort\":\"low\",\"settings_notice\":{\"id\":1,\"kind\":\"warning\",\"text\":\"a\"},\"limits\":{\"command_timeout_ms\":42},\"models\":[{\"name\":\"m3\",\"protocol\":\"chat\",\"context_tokens\":32768}]}",
    };
    for (changes, 0..) |json, i| {
        try adoptTestSettings(client, json);
        try testing.expectEqual(@as(u64, @intCast(i + 2)), client.configuration_revision);
        try adoptTestSettings(client, json);
        try testing.expectEqual(@as(u64, @intCast(i + 2)), client.configuration_revision);
        if (i == 3) try testing.expectEqual(@as(u32, 42), client.pubcfg.limits.command_timeout_ms);
    }
    try testing.expectEqual(@as(usize, 1), client.pubcfg.models.len);
    try testing.expectEqualStrings("m3", client.pubcfg.models[0].name);
}
test "only a configured empty launcher can show zero without a session snapshot" {
    var setup = try connectClientWithControl(testing.allocator);
    defer setup.deinit();
    const client = setup.client;
    const unconfigured = try client.exportProjection();
    defer unconfigured.deinit();
    try testing.expect(unconfigured.state.initial_context == null);

    var reply = try parseObject(testing.allocator, "{\"available\":true,\"model\":\"fixture\",\"context_limit\":65536}");
    defer reply.deinit();
    try client.adoptSettings(reply.object, .control);
    const fresh = try client.exportProjection();
    defer fresh.deinit();
    try testing.expectEqual(@as(?r.ContextSnapshot, .{ .tokens = 0, .limit = 65536 }), fresh.state.initial_context);

    client.session = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".*;
    const reconnecting = try client.exportProjection();
    defer reconnecting.deinit();
    try testing.expect(reconnecting.state.initial_context == null);
}
test "public settings equality respects nested fields arrays and depth bound" {
    const cases = [_][2][]const u8{
        .{ "{\"x\":{\"id\":1}}", "{\"x\":{\"id\":2}}" },
        .{ "{\"x\":{\"context\":1}}", "{\"x\":{\"context\":2}}" },
        .{ "{\"x\":[1,2]}", "{\"x\":[2,1]}" },
        .{ "{\"x\":1}", "{\"x\":1.0}" },
        .{ "{\"initial_context\":1}", "{\"initial_context\":2}" },
    };
    for (cases) |case| {
        var a = try std.json.parseFromSlice(std.json.Value, testing.allocator, case[0], .{});
        defer a.deinit();
        var b = try std.json.parseFromSlice(std.json.Value, testing.allocator, case[1], .{});
        defer b.deinit();
        try testing.expect(!publicSettingsEqual(a.value, b.value, 0));
    }
    var nested: [131]u8 = undefined;
    @memset(nested[0..65], '[');
    nested[65] = '0';
    @memset(nested[66..], ']');
    var deep = try std.json.parseFromSlice(std.json.Value, testing.allocator, &nested, .{});
    defer deep.deinit();
    try testing.expect(!publicSettingsEqual(deep.value, deep.value, 0));
}
test "snapshot and settings project into the UI state without pointers" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;

    try pair.reply(1, "\"available\":true,\"model\":\"m1\",\"provider\":\"deepseek\",\"effort\":\"high\",\"configured\":1,\"providers\":[{\"name\":\"deepseek\"}]");
    var settings = try client.readResponse(1, quick_timeout_ms);
    try client.adoptSettings(settings.object, .worker);
    settings.deinit();
    try std.testing.expectEqualStrings("m1", client.pubcfg.model);
    try std.testing.expectEqual(shared.ReasoningEffort.high, client.pubcfg.effort);
    try std.testing.expectEqual(@as(usize, 1), client.pubcfg.providers.len);
    try std.testing.expectEqual(@as(u8, 1), client.pubcfg.configured);

    try pair.reply(2, "\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":0,\"status\":\"idle\",\"text\":\"\"},\"tasks\":{\"revision\":0,\"rows\":[]},\"background\":{\"active_count\":0,\"latest\":null,\"rows\":[]},\"session\":\"0123456789abcdef0123456789abcdef\",\"project\":\"/p\",\"owner\":\"foreground\",\"busy\":true,\"phase\":\"calling_model\",\"task\":4,\"task_kind\":\"prompt\",\"epoch\":5,\"attached\":true,\"queue_revision\":9,\"steering\":1,\"follow_up\":0,\"previews\":[{\"id\":5,\"kind\":\"steering\",\"text\":\"next\"}],\"ctx\":{\"tokens\":10,\"limit\":100,\"known\":true},\"memory\":{\"enabled\":false,\"revision\":0,\"active\":null,\"queued_count\":0,\"last_terminal\":null}}");
    var snapshot = try client.readResponse(2, quick_timeout_ms);
    try client.adoptSnapshot(&snapshot);
    snapshot.deinit();
    client.rebuild();

    const published = Client.snapshotFn(@ptrCast(client));
    try std.testing.expect(published.available);
    try std.testing.expect(published.busy);
    try std.testing.expect(published.attached);
    try std.testing.expectEqual(@as(u64, 5), published.control_epoch);
    try std.testing.expectEqual(@as(u64, 9), published.queue_revision);
    try std.testing.expectEqual(@as(usize, 1), published.previews.len);
    try std.testing.expectEqualStrings("next", published.previews[0].text);

    const projection = try client.exportProjection();
    defer projection.deinit();
    const state = projection.state;
    try std.testing.expect(state.available);
    try std.testing.expect(state.runtime == null);
    try std.testing.expectEqual(@as(?r.ContextSnapshot, .{ .tokens = 10, .limit = 100, .known = true }), state.initial_context);
    try std.testing.expectEqualStrings("m1", state.model);
    try std.testing.expectEqual(@as(u8, 1), state.configured_providers);
    // The projection copies: mutating the wire bytes later cannot reach the UI.
    try std.testing.expect(state.models.len == 0);
}
test "snapshot attachment and owner queues do not replace display items" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;

    try client.pushEvent(.{ .string = "{\"t\":\"text\",\"epoch\":5,\"v\":\"queued display\"}" });
    try pair.reply(1, "\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":0,\"status\":\"idle\",\"text\":\"\"},\"tasks\":{\"revision\":0,\"rows\":[]},\"background\":{\"active_count\":0,\"latest\":null,\"rows\":[]},\"epoch\":5,\"attached\":false,\"pending\":99,\"queue_revision\":9,\"steering\":2,\"follow_up\":1,\"newest_id\":17,\"newest_bytes\":24,\"previews\":[{\"id\":17,\"kind\":\"steering\",\"text\":\"next\"},{\"id\":18,\"kind\":\"follow_up\",\"text\":\"later\"}],\"memory\":{\"enabled\":false,\"revision\":0,\"active\":null,\"queued_count\":0,\"last_terminal\":null}}");
    {
        var response = try client.readResponse(1, quick_timeout_ms);
        defer response.deinit();
        try client.adoptSnapshot(&response);
    }
    client.rebuild();
    const first = Client.snapshotFn(@ptrCast(client));
    // The wire attachment flag cannot override the live connection and epoch.
    try testing.expect(first.attached);
    try testing.expectEqual(@as(u64, 5), first.control_epoch);
    try testing.expectEqual(@as(u64, 9), first.queue_revision);
    try testing.expectEqual(@as(usize, 2), first.steering);
    try testing.expectEqual(@as(usize, 1), first.follow_up);
    try testing.expectEqual(@as(?u64, 17), first.newest_id);
    try testing.expectEqual(@as(usize, 24), first.newest_bytes);
    try testing.expectEqual(@as(usize, 2), first.previews.len);
    try testing.expectEqual(@as(u64, 17), first.previews[0].id);
    try testing.expectEqual(session_client.QueueKind.steering, first.previews[0].kind);
    try testing.expectEqualStrings("next", first.previews[0].text);
    try testing.expectEqual(@as(u64, 18), first.previews[1].id);
    try testing.expectEqual(session_client.QueueKind.follow_up, first.previews[1].kind);
    try testing.expectEqualStrings("later", first.previews[1].text);
    try testing.expectEqual(@as(usize, 1), client.pending.items.len);
    try testing.expect(Client.bufferedFn(@ptrCast(client)));

    // The pending permission on the wire is not the owned display queue.
    try pair.reply(2, "\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":0,\"status\":\"idle\",\"text\":\"\"},\"tasks\":{\"revision\":0,\"rows\":[]},\"background\":{\"active_count\":0,\"latest\":null,\"rows\":[]},\"epoch\":5,\"attached\":true,\"pending\":null,\"queue_revision\":10,\"steering\":0,\"follow_up\":1,\"previews\":[{\"id\":18,\"kind\":\"follow_up\",\"text\":\"later\"}],\"memory\":{\"enabled\":false,\"revision\":0,\"active\":null,\"queued_count\":0,\"last_terminal\":null}}");
    {
        var response = try client.readResponse(2, quick_timeout_ms);
        defer response.deinit();
        try client.adoptSnapshot(&response);
    }
    client.rebuild();
    const second = Client.snapshotFn(@ptrCast(client));
    try testing.expect(second.attached);
    try testing.expectEqual(@as(u64, 10), second.queue_revision);
    try testing.expectEqual(@as(usize, 0), second.steering);
    try testing.expectEqual(@as(usize, 1), second.follow_up);
    try testing.expectEqual(@as(usize, 1), second.previews.len);
    try testing.expectEqual(@as(u64, 18), second.previews[0].id);
    try testing.expectEqual(session_client.QueueKind.follow_up, second.previews[0].kind);
    try testing.expectEqualStrings("later", second.previews[0].text);
    try testing.expectEqual(@as(usize, 1), client.pending.items.len);
    var item = (try Client.pollFn(@ptrCast(client), a)) orelse return error.TestUnexpectedResult;
    defer item.deinit();
    try testing.expectEqual(@as(usize, 0), client.pending.items.len);
    try testing.expectEqual(@as(u64, 5), item.epoch);
    try testing.expectEqualStrings("queued display", item.event.text);

    client.epoch = 0;
    client.rebuild();
    try testing.expect(!Client.snapshotFn(@ptrCast(client)).attached);
    client.epoch = 5;
    client.rebuild();
    try testing.expect(Client.snapshotFn(@ptrCast(client)).attached);
    client.loseView();
    client.epoch = 5;
    client.rebuild();
    try testing.expect(!Client.snapshotFn(@ptrCast(client)).attached);
    try testing.expectEqualStrings("queued display", item.event.text);
}
test "batch progress outlives its watch page and loses authority on takeover" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    const wire = "{\"t\":\"batch_progress\",\"epoch\":5,\"id\":3,\"index\":2,\"total\":3,\"command\":\"job three\",\"phase\":\"timed_out\",\"started_ms\":3,\"duration_ms\":13,\"exit_code\":null,\"signal\":15}";
    {
        var doc = try std.json.parseFromSlice(std.json.Value, a, wire, .{ .allocate = .alloc_always });
        defer doc.deinit();
        try client.pushEvent(doc.value);
        @memset(@constCast(doc.value.object.get("command").?.string), 'x');
    }
    var item = (try Client.pollFn(@ptrCast(client), a)).?;
    defer item.deinit();
    try testing.expectEqualStrings("job three", item.event.batch_progress.command);
    try testing.expectEqual(@as(?u64, null), item.tool_ordinal);
    client.epoch = 6;
    try testing.expectError(error.StaleControl, client.pushEvent(.{ .string = wire }));
}

test "memory snapshot refuses malformed recall fields and supports older servers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const missing = try std.json.parseFromSliceLeaky(std.json.Value, a, "{}", .{});
    try testing.expectEqual(@as(u64, 0), (try snapshot_codec.decodeRecall(missing.object)).generation);
    for ([_][]const u8{ "../hidden", "a b c d e f g", "UPPER", "bad\\nname", "ok" }, 0..) |topics, i| {
        const raw = try std.fmt.allocPrint(a,
            \\{{"memory_recall":{{"generation":1,"tokens":{d},"elapsed_ms":0,"unavailable":false,"topics":"{s}"}}}}
        , .{ @as(usize, if (i == 4) 2001 else 100), topics });
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
        try testing.expectError(error.ProtocolError, snapshot_codec.decodeRecall(parsed.object));
    }
}
