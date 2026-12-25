test "metadata owner idle rejects malformed wait and pending terminal" {
    const a = std.testing.allocator;
    var fixture_host: TestHost = .{};
    const host = try fixture_host.open(.foreground);
    defer fixture_host.deinit();
    const attached = try dispatchJson(host, a, "{\"v\":21,\"id\":1,\"op\":\"attach\",\"write\":true}", 7);
    defer a.free(attached);
    try std.testing.expect(std.mem.indexOf(u8, attached, "\"epoch\":1") != null);

    var spy = MetadataOwnerIdleSpy{};
    const old_context = host.connection.context;
    const old_poll = host.connection.poll_models_fn;
    defer {
        host.connection.context = old_context;
        host.connection.poll_models_fn = old_poll;
    }
    host.connection.context = &spy;
    host.connection.poll_models_fn = MetadataOwnerIdleSpy.poll;
    const before = host.watchStamp();
    const malformed = try dispatchJson(host, a, "{\"v\":21,\"id\":2,\"op\":\"poll_metadata\",\"wait\":\"true\"}", 7);
    defer a.free(malformed);
    try std.testing.expect(std.mem.indexOf(u8, malformed, "\"ok\":false") != null);
    const stale = try dispatchJson(host, a, "{\"v\":21,\"id\":3,\"op\":\"poll_metadata\",\"wait\":true}", 8);
    defer a.free(stale);
    try std.testing.expect(std.mem.indexOf(u8, stale, "\"ok\":false") != null);
    host.pending_terminal = .{ .status = .success };
    defer host.pending_terminal = null;
    const busy = try dispatchJson(host, a, "{\"v\":21,\"id\":4,\"op\":\"poll_metadata\",\"wait\":true}", 7);
    defer a.free(busy);
    try std.testing.expect(std.mem.indexOf(u8, busy, "\"ok\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, busy, "busy") != null);
    try std.testing.expectEqual(@as(usize, 0), spy.count);
    try std.testing.expect(before.eql(host.watchStamp()));
    // Host damage still invalidates the wire projection without relying on a
    // rejected metadata poll as a heartbeat.
    host.reset_failed = error.Busy;
    try std.testing.expect(!before.eql(host.watchStamp()));
    host.reset_failed = null;
}
test "metadata owner idle publishes real session capabilities on nonblocking polls" {
    const Fixture = struct {
        var official_calls: std.atomic.Value(usize) = .init(0);
        var dev_calls: std.atomic.Value(usize) = .init(0);
        const metadata = @import("model_metadata.zig");
        fn official(a: std.mem.Allocator, _: metadata.Request, id: providers.Id, key: ?[]const u8) !metadata.Listing {
            _ = official_calls.fetchAdd(1, .monotonic);
            if (id != .deepseek or key == null or !std.mem.eql(u8, key.?, "fake-metadata-key")) return error.InvalidFixture;
            return metadata.parseListing(a, "{\"data\":[{\"id\":\"deepseek-flash\",\"effort\":{\"supported_levels\":[\"low\",\"high\",\"max\"]}}]}", id);
        }
        fn dev(_: std.mem.Allocator, _: metadata.Request) !metadata.Listing {
            _ = dev_calls.fetchAdd(1, .monotonic);
            return .{ .dev_done = true };
        }
    };
    const a = std.testing.allocator;
    const io = std.testing.io;
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const home = sandbox.path();
    {
        var store = try @import("auth_store.zig").Store.open(a, io, home);
        defer store.deinit();
        var initial = try store.loadOrInitialize();
        defer cfg.release(&initial);
        var config = try cfg.parse(a, "{\"llm\":{\"default\":\"deepseek/deepseek-flash\",\"reasoning_effort\":\"medium\",\"providers\":{\"deepseek\":{\"base_url\":\"https://api.deepseek.com\",\"kind\":\"deepseek\",\"chat_max_tokens\":true}}}}");
        defer cfg.release(&config);
        try store.save(config.value);
    }
    Fixture.official_calls.store(0, .monotonic);
    Fixture.dev_calls.store(0, .monotonic);
    const host = try SessionHost.init(a, io, &sandbox.env, .{ .project = home, .id = try ids.generate(io), .owner = .foreground, .auto_refresh_models = true });
    defer host.deinit();
    host.session.metadata_fetch = Fixture.official;
    host.session.metadata_dev_fetch = Fixture.dev;
    const attached = try dispatchJson(host, a, "{\"v\":21,\"id\":1,\"op\":\"attach\",\"write\":true}", 7);
    defer a.free(attached);
    try std.testing.expect(std.mem.indexOf(u8, attached, "\"epoch\":1") != null);
    try host.connection.configureProvider(.deepseek, "fake-metadata-key");
    host.refreshConnection();
    try std.testing.expect(host.session.pending_default_origin != null);
    const poll = "{\"v\":21,\"id\":2,\"op\":\"poll_metadata\",\"wait\":false}";
    const before_login = host.watchStamp();
    const first = try dispatchJson(host, a, poll, 7);
    defer a.free(first);
    try std.testing.expect(std.mem.indexOf(u8, first, "\"ok\":true") != null);
    try std.testing.expect(host.session.metadata_job != null);
    try std.testing.expect(host.watchStamp().revision != before_login.revision);
    const started = host.watchStamp().metadata_refresh;
    try std.testing.expect(started.valid() and started.origin == .login and started.phase == .started);
    const deadline = Io.Clock.awake.now(io).toMilliseconds() + 5000;
    while (host.session.metadata_job != null or host.session.pending_default_origin != null) {
        if (Io.Clock.awake.now(io).toMilliseconds() >= deadline) return error.FixtureCompletionTimeout;
        try Io.sleep(io, .fromMilliseconds(1), .awake);
        const before = host.watchStamp();
        const frame = try dispatchJson(host, a, poll, 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"ok\":true") != null);
        const changed = std.mem.indexOf(u8, frame, "\"changed\":true") != null;
        try std.testing.expectEqual(changed, host.watchStamp().revision != before.revision);
    }
    const state = host.connection.current();
    try std.testing.expect(state.metadata_refresh.phase == .finished and state.metadata_refresh.newer(started));
    try std.testing.expectEqual(started.generation, state.metadata_refresh.generation);
    try std.testing.expectEqualDeep(state.metadata_refresh, host.watchStamp().metadata_refresh);
    try std.testing.expectEqual(@as(usize, 1), Fixture.official_calls.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 1), Fixture.dev_calls.load(.monotonic));
    try std.testing.expectEqual(@as(u8, 0x55), state.effort_levels.mask);
    try std.testing.expectEqual(activity.ReasoningEffort.high, state.reasoning_effort);
    try std.testing.expectEqualStrings("high", host.session.app.?.config.value.model.reasoning_effort.?);
    try std.testing.expect(host.session.app.?.config.value.model.reasoning != null);
    try std.testing.expect(host.task == null);
    try std.testing.expectEqual(@as(usize, 0), host.history.items.items.len);
    try std.testing.expect(!host.session.app.?.journal.started);
    const cycle = try dispatchJson(host, a, "{\"v\":21,\"id\":3,\"op\":\"cycle_effort\",\"epoch\":1}", 7);
    defer a.free(cycle);
    try std.testing.expect(std.mem.indexOf(u8, cycle, "\"ok\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, cycle, "\"value\":\"max\"") != null);
    try std.testing.expectEqual(activity.ReasoningEffort.max, host.connection.current().reasoning_effort);
    try std.testing.expect(host.task == null);
    try std.testing.expect(!host.session.app.?.journal.started);
}
test "setup quota reads a cold shared account once and publishes only changes without metadata" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const Fake = struct {
        var calls: std.atomic.Value(usize) = .init(0);
        var release: std.atomic.Value(bool) = .init(false);
        fn fetch(job: *@import("quota_refresh.zig").Job, credential: @import("provider_quota.zig").Credential) !@import("../core/quota.zig").View {
            _ = calls.fetchAdd(1, .monotonic);
            if (!std.mem.eql(u8, credential.api_key, "fixture-setup-quota")) return error.WrongKey;
            while (!release.load(.acquire)) {
                if (job.cancel.isRequested()) return error.Canceled;
                try std.Io.sleep(job.root.io, .fromMilliseconds(1), .awake);
            }
            return .{ .provider = .deepseek, .status = .ready, .usd = try @import("../core/quota.zig").Amount.parse("0.00") };
        }
        fn request(host: *SessionHost, op: []const u8) !std.json.Parsed(std.json.Value) {
            var buf: [128]u8 = undefined;
            const frame = try dispatchJson(host, std.testing.allocator, try std.fmt.bufPrint(&buf, "{{\"v\":21,\"id\":1,\"op\":\"{s}\"}}", .{op}), 7);
            defer std.testing.allocator.free(frame);
            try std.testing.expect(std.mem.find(u8, frame, "fixture-setup-quota") == null);
            const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, frame, .{});
            errdefer parsed.deinit();
            try std.testing.expect(parsed.value.object.get("ok").?.bool);
            return parsed;
        }
    };
    Fake.calls.store(0, .monotonic);
    Fake.release.store(false, .release);
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const home = sandbox.path();
    try sandbox.tmp.dir.createDir(io, ".thin", .fromMode(0o700));
    try sandbox.tmp.dir.writeFile(io, .{ .sub_path = ".thin/config.json", .data =
        \\{"llm":{"default":"one/m","providers":{"one":{"base_url":"https://api.deepseek.com","api_key":"fixture-setup-quota","models":{"m":{"protocol":"chat","context_tokens":8192}}}}}}
    });
    var hosts: [2]*SessionHost = undefined;
    var n: usize = 0;
    defer for (hosts[0..n]) |host| host.deinit();
    for (&hosts) |*entry| {
        const host = try SessionHost.init(a, io, &sandbox.env, .{ .project = home, .id = try ids.generate(io), .setup_only = true, .auto_refresh_models = true, .quota_fetch = Fake.fetch });
        entry.* = host;
        n += 1;
        (try Fake.request(host, "attach")).deinit();
        const loading = try Fake.request(host, "settings");
        defer loading.deinit();
        try std.testing.expectEqualStrings("loading", loading.value.object.get("quota").?.object.get("status").?.string);
        try std.testing.expect(!host.session.metadata_auto and host.session.metadata_login_mask == @import("model_metadata.zig").bit(.openrouter));
    }
    Fake.release.store(true, .release);
    for (hosts) |host| {
        const start = Io.Clock.awake.now(io);
        while (!host.session.quota_job.?.done.load(.acquire)) {
            if (start.untilNow(io, .awake).toMilliseconds() > 3000) return error.QuotaTestTimeout;
            try Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        const poll = try Fake.request(host, "poll_metadata");
        defer poll.deinit();
        try std.testing.expect(poll.value.object.get("changed").?.bool);
        const ready = try Fake.request(host, "settings");
        defer ready.deinit();
        try std.testing.expectEqualStrings("0.00", ready.value.object.get("quota").?.object.get("usd").?.string);
        try std.testing.expectEqual(@as(i64, @intCast(host.session.quota_binding)), ready.value.object.get("quota_binding").?.integer);
        const quiet = try Fake.request(host, "poll_metadata");
        defer quiet.deinit();
        try std.testing.expect(!quiet.value.object.get("changed").?.bool and quiet.value.object.get("quota") == null);
        try std.testing.expect(host.session.metadata_job == null and host.task == null);
    }
    try std.testing.expectEqual(@as(usize, 1), Fake.calls.load(.monotonic));
}

test "settings and watch publish the same worker-local quota binding without an event" {
    const a = std.testing.allocator;
    var fixture_host: TestHost = .{};
    const host = try fixture_host.open(.foreground);
    defer fixture_host.deinit();
    const attach = try dispatchJson(host, a, "{\"v\":21,\"id\":1,\"op\":\"attach\"}", 7);
    defer a.free(attach);
    const before = host.watchStamp();
    host.session.quota_binding = 123;
    var after = host.watchStamp();
    try std.testing.expect(!before.eql(after));
    try std.testing.expectEqual(before.sequence, after.sequence);
    const settings = try dispatchJson(host, a, "{\"v\":21,\"id\":2,\"op\":\"settings\",\"epoch\":1}", 7);
    defer a.free(settings);
    const snapshot = try host.watchSnapshot(a, 3, 1, &after);
    defer a.free(snapshot);
    const cfg_doc = try std.json.parseFromSlice(std.json.Value, a, settings, .{});
    defer cfg_doc.deinit();
    const snap_doc = try std.json.parseFromSlice(std.json.Value, a, snapshot, .{});
    defer snap_doc.deinit();
    try std.testing.expect(cfg_doc.value.object.get("quota") == null); // Worker quota remains watch-owned.
    try std.testing.expectEqual(@as(i64, 123), cfg_doc.value.object.get("quota_binding").?.integer);
    try std.testing.expectEqual(@as(i64, 123), snap_doc.value.object.get("snapshot").?.object.get("quota_binding").?.integer);
}

test "suggestion model save reaches only its owner callback at the current epoch" {
    const a = std.testing.allocator;
    var fixture_host: TestHost = .{};
    const host = try fixture_host.open(.foreground);
    defer fixture_host.deinit();
    const attached = try dispatchJson(host, a, "{\"v\":21,\"id\":1,\"op\":\"attach\"}", 7);
    defer a.free(attached);
    const Spy = struct {
        const helper = @as([64]u8, @splat('p')) ++ "/" ++ @as([1024]u8, @splat('m'));
        calls: usize = 0,
        fn save(raw: *anyopaque, choice: tui.Connection.ModelChoice) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            if (choice == .model and !std.mem.eql(u8, choice.model, helper)) return error.UnknownSuggestionModel;
        }
    };
    var spy: Spy = .{};
    const original = host.connection;
    defer host.connection = original;
    for ([_]struct { epoch: u8 = 1, fields: []const u8, err: ?[]const u8 = null, calls: usize }{
        .{ .epoch = 2, .fields = "\"off\":true", .err = "StaleControl", .calls = 0 },
        .{ .fields = "\"off\":false", .err = "BadRequest", .calls = 0 },
        .{ .fields = "\"name\":\"missing\"", .err = "UnknownSuggestionModel", .calls = 1 },
        .{ .fields = "\"name\":\"" ++ Spy.helper ++ "\"", .calls = 2 },
        .{ .fields = "\"off\":true", .calls = 3 },
    }) |case| {
        host.connection.context = &spy;
        host.connection.suggestion_model_fn = Spy.save;
        host.connection.image_fn = null;
        const json = try std.fmt.allocPrint(a, "{{\"v\":{d},\"id\":2,\"op\":\"suggestion_model\",\"epoch\":{d},{s}}}", .{ protocol.version, case.epoch, case.fields });
        defer a.free(json);
        const frame = try dispatchJson(host, a, json, 7);
        defer a.free(frame);
        const doc = try parseWholeReply(a, frame);
        defer doc.deinit();
        try std.testing.expectEqual(case.err == null, doc.value.object.get("ok").?.bool);
        if (case.err) |name| try std.testing.expectEqualStrings(name, doc.value.object.get("name").?.string);
        try std.testing.expectEqual(case.calls, spy.calls);
    }
}

test "idle suggestion watch changes without a task or event and encodes the sampled stamp" {
    const a = std.testing.allocator;
    var fixture_host: TestHost = .{};
    const host = try fixture_host.open(.foreground);
    defer fixture_host.deinit();
    const attach = try dispatchJson(host, a, "{\"v\":21,\"id\":1,\"op\":\"attach\"}", 7);
    defer a.free(attach);
    var probe = WatchStateProbe{ .connection = host.connection };
    host.connection.context = &probe;
    host.connection.current_fn = WatchStateProbe.current;
    defer host.connection = probe.connection;
    const idle = host.watchStamp();
    host.session.suggestion_view = .{ .generation = 1, .status = .generating };
    const pending = host.watchStamp();
    host.session.suggestion_view = .{ .generation = 1, .status = .ready, .text = .from("下一步呢？") };
    const ready = host.watchStamp();
    try std.testing.expect(!idle.eql(pending) and !pending.eql(ready));
    try std.testing.expectEqual(idle.sequence, ready.sequence);
    try std.testing.expectEqual(idle.revision, ready.revision);
    try std.testing.expectEqual(@as(u64, 0), ready.task);
    try std.testing.expect((try host.watchEvents(a, 1, 1, idle.sequence)) == null);
    host.session.suggestion_view = .{ .generation = 2, .status = .channel_unavailable };
    const channel = host.watchStamp();
    host.session.suggestion_view = .{ .generation = 3, .status = .model_unavailable };
    const model = host.watchStamp();
    try std.testing.expect(!ready.eql(channel) and !channel.eql(model) and model.eql(host.watchStamp()));
    // A queue-only change invalidates the stamp too, without publishing an event
    // or constructing a full connection state. Snapshots still project previews.
    _ = try host.inbox.enqueue(a, .follow_up, "queued");
    const queued = host.watchStamp();
    try std.testing.expect(!model.eql(queued));
    try std.testing.expectEqual(ready.queue_revision + 1, queued.queue_revision);
    try std.testing.expectEqual(ready.sequence, queued.sequence);
    try std.testing.expectEqual(ready.revision, queued.revision);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    for ([_]SessionHost.WatchStamp{ pending, ready, channel, model }) |stamp| {
        var offered = stamp;
        const wire = try host.watchSnapshot(a, 1, 1, &offered);
        defer a.free(wire);
        var doc = try std.json.parseFromSlice(std.json.Value, a, wire, .{});
        defer doc.deinit();
        const snapshot = doc.value.object.get("snapshot").?.object;
        try std.testing.expect(!snapshot.get("busy").?.bool);
        try std.testing.expectEqual(@as(i64, @intCast(queued.queue_revision)), snapshot.get("queue_revision").?.integer);
        try std.testing.expectEqualStrings("queued", snapshot.get("previews").?.array.items[0].object.get("text").?.string);
        const hint = snapshot.get("suggestion").?.object;
        try std.testing.expectEqual(@as(i64, @intCast(stamp.suggestion.generation)), hint.get("generation").?.integer);
        try std.testing.expectEqualStrings(@tagName(stamp.suggestion.status), hint.get("status").?.string);
        try std.testing.expectEqualStrings(stamp.suggestion.text.slice(), hint.get("text").?.string);
    }
    try std.testing.expectEqual(@as(usize, 4), probe.calls);
}
test "codex control rejects invalid and stale actions without starting login" {
    const a = std.testing.allocator;
    var fixture_host: TestHost = .{};
    const host = try fixture_host.open(.foreground);
    defer fixture_host.deinit();
    const attach = try dispatchJson(host, a, "{\"v\":21,\"id\":1,\"op\":\"attach\"}", 7);
    defer a.free(attach);
    const before = host.watchStamp();
    const invalid = try dispatchJson(host, a, "{\"v\":21,\"id\":2,\"op\":\"codex_login\",\"epoch\":1,\"action\":\"bogus\",\"generation\":0}", 7);
    defer a.free(invalid);
    try std.testing.expect(std.mem.indexOf(u8, invalid, "\"ok\":false") != null);
    const stale = try dispatchJson(host, a, "{\"v\":21,\"id\":3,\"op\":\"codex_login\",\"epoch\":1,\"action\":\"cancel\",\"generation\":99}", 7);
    defer a.free(stale);
    try std.testing.expect(std.mem.indexOf(u8, stale, "\"ok\":false") != null);
    const after = host.watchStamp();
    // The generic view revision advances even for rejected mutations, not just login changes.
    try std.testing.expectEqual(before.revision + 2, after.revision);
    try std.testing.expect(std.meta.eql(before.codex, after.codex));
    try std.testing.expectEqual(before.queue_revision, after.queue_revision);
    try std.testing.expectEqual(before.task, after.task);
    try std.testing.expectEqual(@as(u64, 0), after.codex.generation);
    try std.testing.expectEqual(@as(u64, 0), after.task);
    var offered = host.watchStamp();
    const frame = try host.watchSnapshot(a, 4, 1, &offered);
    defer a.free(frame);
    try std.testing.expect(std.mem.indexOf(u8, frame, "\"codex_login\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "access_token") == null);
}
test "codex browser IPC isolates callbacks across control epochs and login generations" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const home = sandbox.path();
    try sandbox.tmp.dir.createDir(io, ".thin", .default_dir);
    try sandbox.tmp.dir.writeFile(io, .{ .sub_path = ".thin/config.json", .data =
        \\{"llm":{"default":"fixture/local","providers":{"fixture":{"base_url":"https://fixture.invalid/v1","api_key_env":"FAKE_KEY","models":{"local":{"protocol":"chat","context_tokens":131072}}}}}}
    });
    const host = try SessionHost.init(a, io, &sandbox.env, .{ .project = home, .id = try ids.generate(io), .owner = .foreground });
    defer host.deinit();
    try expectBrowserReply(host, 7, "{\"v\":21,\"id\":1,\"op\":\"attach\"}", true);
    try expectBrowserReply(host, 7, "{\"v\":21,\"id\":2,\"op\":\"codex_login\",\"epoch\":1,\"action\":\"start\",\"generation\":0}", true);
    const first = try waitBrowserView(host, .pending);
    try std.testing.expectEqual(@as(u64, 1), first.generation);
    try std.testing.expect(codex_login.validAuthorizationUrl(first.authorizationUrl()));
    var pending_stamp = host.watchStamp();
    const pending = try host.watchSnapshot(a, 3, 1, &pending_stamp);
    defer a.free(pending);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, pending, .{});
    defer parsed.deinit();
    const login = parsed.value.object.get("snapshot").?.object.get("codex_login").?.object;
    try std.testing.expectEqualStrings(first.authorizationUrl(), login.get("url").?.string);
    try std.testing.expectEqual(@as(usize, 4), login.count()); // generation, status, url, failure

    const old_submit = "{\"v\":21,\"id\":4,\"op\":\"codex_login\",\"epoch\":1,\"action\":\"submit\",\"generation\":1,\"callback\":\"PRIVATE-CALLBACK\"}";
    try expectBrowserReply(host, 8, old_submit, false);
    try expectBrowserReply(host, 8, "{\"v\":21,\"id\":5,\"op\":\"attach\",\"takeover\":true}", true);
    _ = try waitBrowserView(host, .canceled);
    try expectBrowserReply(host, 7, old_submit, false);
    try expectBrowserReply(host, 8, "{\"v\":21,\"id\":6,\"op\":\"codex_login\",\"epoch\":2,\"action\":\"start\",\"generation\":0}", true);
    const second = try waitBrowserView(host, .pending);
    try std.testing.expectEqual(@as(u64, 2), second.generation);
    try std.testing.expect(!std.mem.eql(u8, first.authorizationUrl(), second.authorizationUrl()));
    try expectBrowserReply(host, 8, "{\"v\":21,\"id\":7,\"op\":\"codex_login\",\"epoch\":2,\"action\":\"submit\",\"generation\":1,\"callback\":\"PRIVATE-CALLBACK\"}", false);
    // Malformed callback: real worker consumes it once, but cannot reach exchange.
    const submit = "{\"v\":21,\"id\":8,\"op\":\"codex_login\",\"epoch\":2,\"action\":\"submit\",\"generation\":2,\"callback\":\"PRIVATE-CALLBACK\"}";
    try expectBrowserReply(host, 8, submit, true);
    try expectBrowserReply(host, 8, submit, false);
    const failed = try waitBrowserView(host, .failed);
    try std.testing.expectEqual(codex_login.Failure.invalid_response, failed.failure.?);
    var terminal_stamp = host.watchStamp();
    const terminal = try host.watchSnapshot(a, 9, 2, &terminal_stamp);
    defer a.free(terminal);
    try std.testing.expect(std.mem.indexOf(u8, terminal, "PRIVATE-CALLBACK") == null);
    try std.testing.expectEqualStrings("", failed.authorizationUrl());

    try expectBrowserReply(host, 8, "{\"v\":21,\"id\":10,\"op\":\"codex_login\",\"epoch\":2,\"action\":\"start\",\"generation\":0}", true);
    _ = try waitBrowserView(host, .pending);
    try expectBrowserReply(host, 8, "{\"v\":21,\"id\":11,\"op\":\"close\",\"epoch\":2}", true);
    try std.testing.expect(host.session.codex_job == null);
    try std.testing.expectEqual(codex_login.Status.canceled, host.session.codexLoginView().status);
}

test "controller handoff retires selection feedback but keeps pending capabilities and real warnings" {
    const a = std.testing.allocator;
    var fixture: TestHost = .{};
    const host = try fixture.open(.foreground);
    defer fixture.deinit();
    const attach =
        \\{"v":21,"id":1,"op":"attach","write":true,"takeover":true}
    ;
    const first = try dispatchJson(host, a, attach, 7);
    defer a.free(first);
    host.session.settings_notice = @import("reasoning_defaults.zig").selectionNotice(.medium, "high");
    host.disconnected(8);
    try std.testing.expect(host.session.settings_notice != null);
    const next = try dispatchJson(host, a, attach, 8);
    defer a.free(next);
    try std.testing.expect(std.mem.indexOf(u8, next, "\"epoch\":2") != null);
    try std.testing.expect(host.connection.current().settings_notice == null);
    host.session.settings_notice = .init(.capability_pending, "Loading capabilities");
    host.session.pending_default_origin = .selection;
    host.disconnected(8);
    try std.testing.expect(host.session.pending_default_origin == .automatic);
    try std.testing.expect(host.connection.current().settings_notice.?.kind == .capability_pending);
    const last = try dispatchJson(host, a, attach, 9);
    defer a.free(last);
    host.session.settings_notice = .init(.warning, "Read-only history");
    host.disconnected(9);
    try std.testing.expectEqualStrings("Read-only history", host.connection.current().settings_notice.?.text);
}

test "Bailian scoped login cannot silently fall back to public on an older worker" {
    const t = std.testing;
    var fixture: TestHost = .{};
    const host = try fixture.open(.daemon);
    defer fixture.deinit();
    try expectBrowserReply(host, 7,
        \\{"v":21,"id":1,"op":"attach","write":true}
    , true);
    // A worker that only knows ordinary provider slugs must reject this login.
    try t.expect(providerFromSlug(protocol.bailian_workspace_login) == null);
    const prefix =
        \\{"v":21,"id":2,"op":"login","epoch":1,"key":"PRIVATE-CALLBACK","provider":
    ;
    const scoped = prefix ++ "\"" ++ protocol.bailian_workspace_login ++ "\"";
    try expectBrowserReply(host, 7, scoped ++ "}", false);
    try expectBrowserReply(host, 7, scoped ++ ",\"workspace\":\"\"}", false);
    try expectBrowserReply(host, 7, scoped ++ ",\"workspace\":\"not.a.label\"}", false);
    try expectBrowserReply(host, 7, prefix ++ "null}", false);
    try expectBrowserReply(host, 7, prefix ++ "\"deepseek\",\"workspace\":\"llm-b\"}", false);
    try expectBrowserReply(host, 7, scoped ++ ",\"workspace\":\"llm-b\"}", true);
    var disk = try host.session.store.loadExisting();
    defer cfg.release(&disk);
    const provider = disk.value.registry.?.find("bailian").?.connection;
    try t.expectEqualStrings("https://llm-b.cn-beijing.maas.aliyuncs.com/compatible-mode/v1", provider.base_url);
    try t.expectEqualStrings("PRIVATE-CALLBACK", provider.api_key.?);
}

test "logout RPC requires the current controller and an explicit alias" {
    var fixture: TestHost = .{};
    const host = try fixture.open(.daemon);
    defer fixture.deinit();
    try expectBrowserReply(host, 7,
        \\{"v":21,"id":1,"op":"attach","write":true}
    , true);
    try expectBrowserReply(host, 7,
        \\{"v":21,"id":2,"op":"login","epoch":1,"key":"PRIVATE-CALLBACK","provider":"deepseek"}
    , true);
    try expectBrowserReply(host, 7,
        \\{"v":21,"id":3,"op":"logout","epoch":2,"provider":"deepseek"}
    , false);
    try expectBrowserReply(host, 7,
        \\{"v":21,"id":4,"op":"logout","epoch":1}
    , false);
    try std.testing.expect(host.connection.current().runtime != null);
    try expectBrowserReply(host, 7,
        \\{"v":21,"id":5,"op":"logout","epoch":1,"provider":"deepseek"}
    , true);
    try std.testing.expect(host.connection.current().runtime == null);
    try std.testing.expectError(error.Unavailable, host.startTask(.prompt, "blocked"));
    try std.testing.expectEqual(@as(usize, 0), host.connection.current().model_providers.len);
}
