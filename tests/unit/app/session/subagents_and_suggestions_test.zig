test "subagent child selection uses exact current alias key proxy directory and authorized effort" {
    const t = std.testing;
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    try writeSessionTestConfig(fixture.tmp.dir,
        \\{"llm":{"default":"p/root","providers":{"p":{"base_url":"https://parent.invalid/v1","api_key":"synthetic-parent","models":{"root":{"protocol":"chat","context_tokens":32768,"reasoning":{"map":{"off":"none","high":"parent-high"}}}}},"other":{"base_url":"https://api.deepseek.com","api_key":"synthetic-old"},"nokey":{"base_url":"https://other.invalid/v1","api_key_env":"MISSING","models":{"root":{"protocol":"chat","context_tokens":8192}}}}}}
    );
    var session = try fixture.open(.{});
    defer session.deinit();
    const app = session.app.?;
    // A credential save updates the declaration, not the parent's frozen config.
    try session.configureRegistryAlias("other", "synthetic-current");
    const record = try session.metadata_cache.directory.upsert(t.allocator, .deepseek, "vendor/raw");
    record.available = true;
    record.tokens = 49152;
    record.protocol = .chat;
    record.reasoning = try @import("model_directory.zig").Profile.from(.{ .format = .deepseek, .map = .{ .off = "off", .high = "high" } });
    session.metadata_cache.directory_mask |= metadata.bit(.deepseek);
    // Model a global proxy edit that leaves primary transport frozen.
    session.global_config.?.value.proxy = .{ .address = "127.0.0.1", .port = 8181, .models = &.{"other/vendor/raw"} };
    try session.beginOwnerTask();
    defer session.finishOwnerTask();
    const factory = app.subagent.deps.client_factory.?;
    const token: p.Cancellation = .{};
    var child = try cfg.clone(t.allocator, app.runtime.effectiveConfig());
    defer cfg.release(&child);
    var client = try factory.prepare_fn(factory.context, t.allocator, &child, "other/vendor/raw", "high", &token);
    defer client.deinit();
    try t.expectEqualStrings("Bearer synthetic-current", client.authorization);
    try t.expectEqualStrings("other", child.value.selected_provider.?);
    try t.expectEqualStrings("vendor/raw", child.value.model.name);
    try t.expectEqual(@as(u32, 49152), child.value.model.context_tokens);
    try t.expectEqualStrings("high", child.value.model.reasoning_effort.?);
    try t.expectEqualStrings("high", child.value.model.reasoning.?.map.high.?);
    try t.expectEqualStrings("http://127.0.0.1:8181", client.route.proxy_url.?);
    try t.expect(app.client.route.proxy_url == null);
    try t.expectEqualStrings("Bearer synthetic-parent", app.client.authorization);
    try t.expectEqualStrings("p", app.config.value.selected_provider.?);
    try t.expectEqualStrings("off", app.config.value.model.reasoning_effort.?);
    var inherited = try cfg.clone(t.allocator, app.runtime.effectiveConfig());
    defer cfg.release(&inherited);
    var tuned = try factory.prepare_fn(factory.context, t.allocator, &inherited, null, "high", &token);
    defer tuned.deinit();
    try t.expectEqualStrings("Bearer synthetic-parent", tuned.authorization);
    try t.expect(tuned.authorization.ptr != app.client.authorization.ptr and tuned.route.proxy_url == null);
    try t.expectEqualStrings("high", inherited.value.model.reasoning_effort.?);
    try t.expectError(error.DefaultModelUnavailable, factory.prepare_fn(factory.context, t.allocator, &inherited, "other/missing", null, &token));
    try t.expectError(error.DefaultProviderUnavailable, factory.prepare_fn(factory.context, t.allocator, &inherited, "missing/root", null, &token));
    try t.expectError(error.ApiKeyNotFound, factory.prepare_fn(factory.context, t.allocator, &inherited, "nokey/root", null, &token));
    const svc = app.executor.subagent.?;
    svc.beginTask(&token);
    defer svc.endTask(&token) catch unreachable;
    try t.expectError(error.UnsupportedReasoningEffort, svc.run(t.allocator, .{ .task = "fixture", .model = "other/vendor/raw", .effort = "low" }, &token));
    try t.expectError(error.UnsupportedReasoningEffort, svc.run(t.allocator, .{ .task = "fixture", .effort = "low" }, &token));
    var canceled: p.Cancellation = .{};
    canceled.cancel();
    try t.expectError(error.Canceled, factory.prepare_fn(factory.context, t.allocator, &inherited, "other/vendor/raw", null, &canceled));
}

test "subagent repeated connection views list a real inherited child without consuming its report" {
    const Fake = struct {
        fn make(raw: *anyopaque, _: std.mem.Allocator, config: *const cfg.Config) !p.Model {
            try std.testing.expectEqualStrings("root", config.model.name);
            try std.testing.expectEqualStrings("p", config.selected_provider.?);
            try std.testing.expectEqualStrings("high", config.model.reasoning_effort.?);
            return .{ .context = raw, .call_fn = call };
        }
        fn call(_: *anyopaque, _: std.mem.Allocator, req: p.Request, _: p.ModelSink) !p.Outcome {
            try std.testing.expectEqualStrings("mapped-high", req.reasoning_effort.?);
            for (req.tools) |tool| {
                for ([_][]const u8{ "subagent", "memory", "background", "message_parent" }) |denied|
                    try std.testing.expect(!std.mem.eql(u8, denied, tool.name));
            }
            return .{ .success = .{ .message = .{ .role = .assistant, .blocks = &.{.{ .text = "fixture report" }} }, .finish = .stop } };
        }
    };
    const t = std.testing;
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    try writeSessionTestConfig(fixture.tmp.dir,
        \\{"llm":{"default":"p/root","providers":{"p":{"base_url":"https://unused.invalid/v1","api_key":"synthetic-parent","models":{"root":{"protocol":"chat","context_tokens":32768,"reasoning":{"map":{"off":"none","high":"mapped-high"}}}}}}}}
    );
    var session = try fixture.open(.{});
    defer session.deinit();
    const app = session.app.?;
    const before = session.connection();
    try session.beginOwnerTask();
    defer session.finishOwnerTask();
    // Busy effort changes live on ThinkingControl, not the App declaration.
    try before.set_effort_fn.?(before.context, .high);
    try t.expectEqualStrings("off", app.config.value.model.reasoning_effort.?);
    app.subagent.deps.model_factory = .{ .context = app, .make_fn = Fake.make };
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var token: p.Cancellation = .{};
    const svc = app.executor.subagent.?;
    svc.beginTask(&token);
    defer svc.endTask(&token) catch unreachable;
    const started = try svc.run(arena.allocator(), .{ .task = "fixture child", .name = "one" }, &token);
    try t.expect(!started.is_error);
    for ([_]tui.Connection{ before, session.connection() }) |view| {
        const rows = view.current().tasks.rows;
        try t.expectEqual(@as(usize, 1), rows.len);
        try t.expectEqualStrings("one", rows[0].name.slice());
        try t.expectEqual(@as(u64, 1), view.current().tasks.rows[0].id);
    }
    const result = try svc.get(arena.allocator(), .{ .id = "1" }, &token);
    try t.expect(!result.is_error and std.mem.indexOf(u8, result.text, "fixture report") != null);
    try t.expectEqual(@as(usize, 1), session.tasksView().rows.len);
    svc.acknowledge(result.collection_id.?);
    try t.expectEqual(@as(usize, 0), session.tasksView().rows.len);
}

test "subagent cold resume does not replay an archived start receipt or fabricate its result" {
    const t = std.testing;
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    const id = blk: {
        var source = try fixture.open(.{});
        defer source.deinit();
        try source.connection().configure("fake-archive-key");
        const rt = &source.app.?.runtime;
        const a = rt.arena.allocator();
        try rt.history.append(a, .{ .role = .user, .blocks = &.{.{ .text = "delegate once" }} });
        try rt.history.append(a, .{ .role = .assistant, .blocks = &.{.{ .tool_call = .{ .id = "launch-once", .name = "subagent", .arguments = "{\"task\":\"archive fixture\"}" } }} });
        try rt.history.append(a, .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "launch-once", .text = "{\"id\":\"7\",\"status\":\"running\"}" } }} });
        try t.expect(try source.saveOnExit());
        break :blk source.session_id;
    };
    var cold = try fixture.open(.{ .resume_session = id });
    defer cold.deinit();
    const view = cold.connection();
    const history = Session.initialHistory(&cold);
    try t.expectEqualStrings("launch-once", history[history.len - 1].blocks[0].tool_result.call_id);
    try t.expectEqual(@as(usize, 0), view.current().tasks.rows.len);
    const token: p.Cancellation = .{};
    try t.expectError(error.UnknownSubagentId, cold.app.?.executor.subagent.?.status(t.allocator, .{ .id = "7", .wait = false }, &token));
    try t.expect(!cold.owner_task_active);
}

test "next suggestion cold restore excludes retired credentials and ambiguous v2 commands but keeps new conversation and steering" {
    const t = std.testing;
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    const retired = "retired-fixture-value";
    try writeSessionTestConfig(fixture.tmp.dir, "{\"suggestion\":{\"model\":\"aux/native/raw\"}," ++ proxy_session_config[1..]);
    try fixture.env.put("PROXY_AUX_KEY", retired);
    const saved = blk: {
        var old = try fixture.open(.{});
        defer old.deinit();
        try t.expect(old.app.?.journal.containsSecret(retired));
        var state = try old.app.?.runtime.checkpoint();
        state.messages = &.{
            .{ .role = .user, .blocks = &.{.{ .text = retired }} },
            .{ .role = .assistant, .blocks = &.{.{ .reasoning = "old thinking" }} },
            .{ .role = .user, .blocks = &.{.{ .text = "!echo archived-local" }} },
            .{ .role = .assistant, .origin = .local_command, .blocks = &.{ .{ .text = p.local_command_note }, .{ .tool_call = .{ .id = "old-call", .name = "bash", .arguments = "{}" } } } },
            .{ .role = .tool, .origin = .local_command, .blocks = &.{.{ .tool_result = .{ .call_id = "old-call", .text = "old result" } }} },
        };
        break :blk try checkpoint.encode(t.allocator, state);
    };
    defer t.allocator.free(saved);
    try fixture.env.put("PROXY_AUX_KEY", "replacement-fixture");
    for ([_]bool{ false, true }) |v2| {
        var cold = try fixture.open(.{});
        defer cold.deinit();
        const app = cold.app.?;
        try t.expect(!app.journal.containsSecret(retired));
        var tree = try std.json.parseFromSlice(std.json.Value, t.allocator, saved, .{});
        defer tree.deinit();
        if (v2) {
            tree.value.object.getPtr("version").?.* = .{ .integer = 2 };
            for (tree.value.object.get("messages").?.array.items) |*m| try t.expect(m.object.orderedRemove("origin"));
        }
        const bytes = try std.json.Stringify.valueAlloc(t.allocator, tree.value, .{});
        defer t.allocator.free(bytes);
        const decoded = try checkpoint.decode(t.allocator, bytes);
        defer decoded.deinit();
        const rt = &app.runtime;
        try rt.restoreCheckpoint(decoded.value);
        try t.expectEqual(if (v2) p.Message.Origin.ordinary else .local_command, rt.messages()[3].origin);
        try t.expectEqual(rt.messages().len, rt.suggestion_history_start);
        // Removing a reasoning-only row remaps the boundary, not the first live question.
        rt.applySelection(.{ .selector = rt.selector, .discard_replay = true, .invalidate_context = true });
        try t.expectEqual(@as(usize, 4), rt.suggestion_history_start);
        const alloc = rt.arena.allocator();
        try rt.history.append(alloc, try p.textMessage(alloc, .user, "new live goal"));
        rt.protected_index = rt.messages().len;
        const question = "fresh-wire-question";
        const answer = "fresh-wire-answer";
        try rt.history.append(alloc, try p.textMessage(alloc, .user, question));
        try rt.history.append(alloc, try p.textMessage(alloc, .user, "new steering"));
        try rt.history.append(alloc, try p.textMessage(alloc, .assistant, answer));
        const work = try app.prepareSelectedSuggestion(t.allocator, &cold.store, &fixture.env, question, answer);
        defer work.destroy();
        try t.expectEqualStrings("aux", work.config.selected_provider.?);
        for ([_][]const u8{ "archived-local", retired }) |hidden| try t.expect(std.mem.find(u8, work.wire, hidden) == null);
        for ([_][]const u8{ "new live goal", "new steering", question, answer }) |visible| try t.expectEqual(@as(usize, 1), std.mem.count(u8, work.wire, visible));
    }
}

test "next suggestion explicit route uses latest exact account directory and proxy without changing primary" {
    const t = std.testing;
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    const reference = "aux/vendor/raw";
    const base = "{\"suggestion\":{\"model\":\"" ++ reference ++ "\"},\"llm\":{\"default\":\"p/main\",\"providers\":{\"p\":{\"base_url\":\"https://primary.invalid\",\"api_key\":\"primary-fixture\",\"models\":{\"main\":{\"protocol\":\"responses\",\"context_tokens\":32768}}}";
    const with_aux = base ++ ",\"aux\":{\"base_url\":\"https://api.deepseek.com\",\"api_key_env\":\"HELPER_KEY\"}}},\"proxy\":{\"address\":\"127.0.0.1\",\"port\":8181,\"models\":[\"" ++ reference ++ "\"]}}";
    try fixture.env.put("HELPER_KEY", "old-helper-credential");
    try writeSessionTestConfig(fixture.tmp.dir, with_aux);
    var session = try fixture.open(.{});
    defer session.deinit();
    const app = session.app.?;
    const mask = metadata.bit(.deepseek);
    var listing: metadata.Listing = .{ .directory_mask = mask };
    defer listing.deinit(t.allocator);
    const row = try listing.directory.upsert(t.allocator, .deepseek, "vendor/raw");
    row.available = true;
    row.tokens = 49152;
    row.protocol = .chat;
    var published = try metadata.commitAt(&session.store.root, mask, listing, 100);
    published.deinit(t.allocator);
    try fixture.env.put("HELPER_KEY", "rotated-helper-credential");
    const version = session.store.expected_version;
    const before = app.runtime.messages().len;
    for ([_][]const u8{ "primary-fixture", "old-helper-credential", "rotated-helper-credential", "Authorization: Basic fixture" }) |secret|
        try t.expectError(error.SensitiveSuggestionInput, app.prepareSelectedSuggestion(t.allocator, &session.store, &fixture.env, "question", secret));
    {
        const work = try app.prepareSelectedSuggestion(t.allocator, &session.store, &fixture.env, "question", "answer");
        defer work.destroy();
        try t.expectEqualStrings("Bearer rotated-helper-credential", work.client.authorization);
        try t.expectEqualStrings("aux", work.config.selected_provider.?);
        try t.expectEqualStrings("vendor/raw", work.config.model.name);
        try t.expectEqualStrings("https://api.deepseek.com", work.config.provider.base_url);
        try t.expectEqual(p.WireCodec.chat, work.codec);
        try t.expectEqual(@as(u32, 49152), work.config.model.context_tokens);
        try t.expectEqualStrings("http://127.0.0.1:8181", work.client.route.proxy_url.?);
        try t.expect(work.client.retry_delays_ms.len == 1 and app.client.route.proxy_url == null);
        var cancel: p.Cancellation = .{};
        cancel.cancel();
        try t.expect(work.run(&cancel) == .idle);
    }
    try t.expectEqual(version, session.store.expected_version);
    try t.expectEqualStrings("Bearer primary-fixture", app.client.authorization);
    try t.expectEqualStrings("main", app.config.value.model.name);
    try t.expectEqual(before, app.runtime.messages().len);

    // No inference needed: delisting in another worker's publication, then
    // logout and removal in another process, invalidate this still-open view.
    var delisted = try metadata.commitAt(&session.store.root, mask, .{ .directory_mask = mask }, 101);
    delisted.deinit(t.allocator);
    const logged_out = base ++ ",\"aux\":{\"base_url\":\"https://api.deepseek.com\"}}}}";
    const removed = base ++ "}}}";
    const Case = struct { config: []const u8, status: suggestion.Status };
    for ([_]Case{ .{ .config = with_aux, .status = .model_unavailable }, .{ .config = logged_out, .status = .channel_unavailable }, .{ .config = removed, .status = .channel_unavailable } }) |case| {
        try writeSessionTestConfig(fixture.tmp.dir, case.config);
        try session.beginOwnerTask();
        try app.runtime.history.append(app.runtime.arena.allocator(), .{ .role = .assistant, .blocks = &.{.{ .text = "answer" }} });
        const gen = session.suggestion_view.generation;
        const count = app.runtime.messages().len;
        session.promptSucceeded("question");
        const view = session.suggestionView();
        try t.expectEqual(gen, view.generation);
        try t.expectEqual(case.status, view.status);
        try t.expectEqual(@as(usize, 0), view.text.len);
        try t.expect(session.suggestion_jobs == null and !session.owner_task_active and !app.runtime.poisoned);
        try t.expectEqual(count, app.runtime.messages().len);
    }
}

test "suggestion authorization follows latest committed setting and binds same alias to actual primary" {
    const t = std.testing;
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    try fixture.env.put("PROXY_AUX_KEY", "aux-fixture");
    try fixture.env.put("PROXY_MISSING_KEY", "third-fixture");
    try writeSessionTestConfig(fixture.tmp.dir, proxy_session_config);
    var editor = try fixture.open(.{});
    defer editor.deinit();
    const conn = editor.connection();
    const set = conn.suggestion_model_fn.?;
    try set(conn.context, .{ .model = "aux/native/raw" });
    var session = try fixture.open(.{});
    defer session.deinit();
    const app = session.app.?;
    app.runtime.selector.selected = .chat; // Protocol selected by the completed primary round.
    const version = session.store.expected_version;
    for ([_]struct { choice: tui.Connection.ModelChoice, alias: []const u8, key: []const u8 }{
        .{ .choice = .off, .alias = "main", .key = "Bearer fake-main-key" },
        .{ .choice = .{ .model = "unlogged/m" }, .alias = "unlogged", .key = "Bearer third-fixture" },
        .{ .choice = .{ .model = "main/chat" }, .alias = "main", .key = "Bearer fake-main-key" },
    }) |case| {
        try set(conn.context, case.choice);
        const work = try app.prepareSelectedSuggestion(t.allocator, &session.store, &fixture.env, "ordinary question", "ordinary answer");
        defer work.destroy();
        try t.expectEqual(case.choice != .off, work.explicit);
        try t.expectEqualStrings(case.alias, work.config.selected_provider.?);
        try t.expectEqualStrings(case.key, work.client.authorization);
        try t.expectEqual(version, session.store.expected_version);
    }
    const saved = try readSessionConfigBytes(fixture.tmp.dir);
    defer t.allocator.free(saved);
    for ([_]struct { from: []const u8, to: []const u8 }{
        .{ .from = "fake-main-key", .to = "other-account" },
        .{ .from = "main.invalid", .to = "changed.invalid" },
    }) |change| {
        const changed = try std.mem.replaceOwned(u8, t.allocator, saved, change.from, change.to);
        defer t.allocator.free(changed);
        try writeSessionTestConfig(fixture.tmp.dir, changed);
        try session.beginOwnerTask();
        try app.runtime.history.append(app.runtime.arena.allocator(), .{ .role = .assistant, .blocks = &.{.{ .text = "ordinary answer" }} });
        session.promptSucceeded("ordinary question");
        try t.expectEqual(.channel_unavailable, session.suggestionView().status);
        try t.expect(session.suggestion_jobs == null);
        try t.expectEqualStrings("Bearer fake-main-key", app.client.authorization);
    }
}

test "suggestion blank inactive environment cannot poison primary redaction or helper routing" {
    const t = std.testing;
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    try fixture.env.put("PROXY_AUX_KEY", "valid-helper");
    const selected = "{\"suggestion\":{\"model\":\"aux/native/raw\"}," ++ proxy_session_config[1..];
    try writeSessionTestConfig(fixture.tmp.dir, selected);
    for ([_]?[]const u8{ null, "", " ", "\t", "bad\nvalue" }) |invalid| {
        if (invalid) |value| try fixture.env.put("PROXY_MISSING_KEY", value);
        var session = try fixture.open(.{});
        defer session.deinit();
        const app = session.app.?;
        try t.expect(!app.journal.containsSecret("ordinary text with spaces"));
        for (session.connection().current().suggestion_models) |row| try t.expect(!std.mem.eql(u8, row.name, "unlogged/m"));
        const work = try app.prepareSelectedSuggestion(t.allocator, &session.store, &fixture.env, "ordinary question", "ordinary answer");
        defer work.destroy();
        try t.expectEqualStrings("Bearer valid-helper", work.client.authorization);
        try writeSessionTestConfig(fixture.tmp.dir, "{\"suggestion\":{\"model\":\"unlogged/m\"}," ++ proxy_session_config[1..]);
        try t.expectError(error.SuggestionChannelUnavailable, app.prepareSelectedSuggestion(t.allocator, &session.store, &fixture.env, "ordinary question", "ordinary answer"));
        try writeSessionTestConfig(fixture.tmp.dir, selected);
    }
}

test "suggestion lifecycle only consumes a new joined prompt without queued work" {
    const a = std.testing.allocator;
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    var session = try fixture.open(.{});
    defer session.deinit();
    try session.connection().configure("fixture-only");
    try seedSessionTestHistory(&session);
    var scratch: std.Io.Writer.Allocating = .init(a);
    defer scratch.deinit();
    try std.testing.expect(session.joinedAnswer(&scratch) == null); // restored history is not a task
    const app = session.app.?;
    var box: r.Inbox = .{};
    defer box.deinit();
    app.runtime.inbox = &box;
    defer app.runtime.inbox = null;
    try session.beginOwnerTask();
    _ = try box.enqueue(a, .follow_up, "next question");
    try std.testing.expect(session.joinedAnswer(&scratch) == null);
    const lease = box.claimNext().?;
    var entry = box.commit(lease).?;
    defer entry.deinit();
    try session.beginOwnerTask();
    try app.runtime.history.append(app.runtime.arena.allocator(), .{ .role = .assistant, .blocks = &.{ .{ .reasoning = "not visible" }, .{ .text = "new " }, .{ .text = "answer" } } });
    try std.testing.expectEqualStrings("new answer", session.joinedAnswer(&scratch).?);
    try std.testing.expect(session.joinedAnswer(&scratch) == null); // repeated finalization
    try session.beginOwnerTask();
    session.finishOwnerTask(); // canceled/failed/command/compact/abandoned: no proposal
    try std.testing.expect(session.joinedAnswer(&scratch) == null);
    try std.testing.expectEqual(.idle, session.suggestionView().status);
}

test "suggestion lifecycle new submit rejects late results and exit interrupts and joins work" {
    const Gate = struct {
        entered: std.atomic.Value(bool) = .init(false),
        release: std.atomic.Value(bool) = .init(false),
        destroyed: std.atomic.Value(bool) = .init(false),
        result: suggestion.Result,

        pub fn run(self: *@This(), _: *const p.Cancellation) suggestion.Result {
            self.entered.store(true, .release);
            // Simulate a transport delivering valid bytes after logical cancel.
            // The wait itself is cancellable and bounded even on test failure.
            const began = std.Io.Clock.awake.now(std.testing.io);
            while (!self.release.load(.acquire)) {
                if (began.untilNow(std.testing.io, .awake).toMilliseconds() >= 3000) return .idle;
                std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch return .idle;
            }
            return self.result;
        }
        pub fn destroy(self: *@This()) void {
            self.destroyed.store(true, .release);
        }
        fn wait(flag: *std.atomic.Value(bool)) !void {
            const began = std.Io.Clock.awake.now(std.testing.io);
            while (!flag.load(.acquire)) {
                if (began.untilNow(std.testing.io, .awake).toMilliseconds() >= 2000) return error.SuggestionTestTimeout;
                try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
            }
        }
    };
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    var older = Gate{ .result = .{ .ready = suggestion.Text.from("stale") } };
    var fresh = Gate{ .result = .{ .ready = suggestion.Text.from("fresh") } };
    var stale_warning = Gate{ .result = .channel_unavailable };
    var warning = Gate{ .result = .model_unavailable };
    var closing = Gate{ .result = .{ .ready = suggestion.Text.from("never publish") } };
    var session = try fixture.open(.{});
    defer session.deinit();
    try session.connection().configure("fixture-only");
    try seedSessionTestHistory(&session);
    try session.beginOwnerTask();
    session.finishOwnerTask();
    session.launchSuggestion(try session.allocator.create(SuggestionJob), &older);
    try Gate.wait(&older.entered);
    try std.testing.expectEqual(.generating, session.suggestionView().status);
    try session.beginOwnerTask(); // old gate remains held; no join and no Busy
    try std.testing.expect(session.suggestion_jobs.?.cancel.isRequested());
    try std.testing.expect(!older.destroyed.load(.acquire));
    try std.testing.expectEqual(.idle, session.suggestionView().status);
    session.finishOwnerTask();
    fresh.release.store(true, .release);
    session.launchSuggestion(try session.allocator.create(SuggestionJob), &fresh);
    try Gate.wait(&session.suggestion_jobs.?.done);
    try std.testing.expectEqualStrings("fresh", session.suggestionView().text.slice());
    older.release.store(true, .release);
    try Gate.wait(&session.suggestion_jobs.?.done);
    try std.testing.expectEqualStrings("fresh", session.suggestionView().text.slice());
    try std.testing.expect(session.suggestion_jobs == null);
    // Neither fake worker reports usage. Publication itself must save the
    // winning draft, even before shutdown or another ordinary checkpoint.
    {
        const bytes = try session.resume_lease.?.load(&session.project_root);
        defer session.allocator.free(bytes);
        const saved = try resume_codec.decode(session.allocator, bytes, session.session_id);
        defer saved.state.deinit();
        try std.testing.expectEqualStrings("fresh", saved.state.value.next_suggestion.?);
    }
    try session.beginOwnerTask();
    try std.testing.expectEqual(.idle, session.suggestionView().status);
    session.finishOwnerTask();
    session.launchSuggestion(try session.allocator.create(SuggestionJob), &stale_warning);
    try Gate.wait(&stale_warning.entered);
    const connection = session.connection();
    const stale_job = session.suggestion_jobs.?;
    const generation = session.suggestion_view.generation;
    const paid = session.usageTotals().total;
    stale_job.usage = .{ .input_tokens = 7, .output_tokens = 3 }; // Worker only writes its result in this fixture.
    try connection.suggestion_model_fn.?(connection.context, .off);
    try std.testing.expect(stale_job.cancel.isRequested());
    try std.testing.expect(session.suggestion_view.generation > generation);
    try std.testing.expectEqual(.idle, session.suggestion_view.status);
    try session.beginOwnerTask();
    session.finishOwnerTask();
    warning.release.store(true, .release);
    session.launchSuggestion(try session.allocator.create(SuggestionJob), &warning);
    try Gate.wait(&session.suggestion_jobs.?.done);
    const published = session.suggestionView();
    try std.testing.expectEqual(.model_unavailable, published.status);
    try std.testing.expectEqual(@as(usize, 0), published.text.len);
    stale_warning.release.store(true, .release);
    try Gate.wait(&session.suggestion_jobs.?.done);
    try std.testing.expectEqual(published, session.suggestionView());
    try std.testing.expectEqual(paid + 10, session.usageTotals().total);
    try connection.suggestion_model_fn.?(connection.context, .off);
    try std.testing.expectEqual(.idle, session.suggestionView().status);
    try session.beginOwnerTask();
    session.finishOwnerTask();
    session.launchSuggestion(try session.allocator.create(SuggestionJob), &closing);
    try Gate.wait(&closing.entered);
    const start = std.Io.Clock.awake.now(std.testing.io);
    session.closeSuggestions();
    try std.testing.expect(start.untilNow(std.testing.io, .awake).toMilliseconds() < 2000);
    try std.testing.expect(closing.destroyed.load(.acquire));
    try std.testing.expect(session.suggestion_jobs == null);
    try session.beginOwnerTask();
    session.finishOwnerTask();
    session.closeSuggestions();
    try std.testing.expectEqual(.idle, session.suggestionView().status);
}

test "next suggestion prefers native Flash only on the inherited account and route" {
    const t = std.testing;
    const pro = "deepseek-v4-pro";
    const base =
        \\{"llm":{"default":"ds/deepseek-v4-pro","providers":{"ds":{"base_url":"https://api.deepseek.com","api_key":"fake-test-key"}}},"limits":{"request_timeout_ms":2300}
    ;
    for ([_]struct { extra: []const u8 = "", delisted: bool = false, expected: []const u8 = pro }{
        .{ .expected = "deepseek-flash" },
        .{ .extra = ",\"suggestion\":{\"model\":\"ds/deepseek-v4-pro\"}" },
        .{ .extra = ",\"proxy\":{\"address\":\"127.0.0.1\",\"port\":8181,\"models\":[\"ds/deepseek-v4-pro\"]}" },
        .{ .delisted = true },
    }) |case| {
        var fixture = try SessionTestFixture.init();
        defer fixture.deinit();
        const config = try std.mem.concat(t.allocator, u8, &.{ base, case.extra, "}" });
        defer t.allocator.free(config);
        try writeSessionTestConfig(fixture.tmp.dir, config);
        var session = try fixture.open(.{});
        defer session.deinit();
        const app = session.app.?;
        app.runtime.selector.selected = .chat;
        if (case.delisted) {
            const mask = metadata.bit(.deepseek);
            var listing: metadata.Listing = .{ .directory_mask = mask };
            defer listing.deinit(t.allocator);
            const row = try listing.directory.upsert(t.allocator, .deepseek, pro);
            row.available = true;
            row.protocol = .chat;
            var published = try metadata.commitAt(&session.store.root, mask, listing, 100);
            published.deinit(t.allocator);
        }
        const work = try app.prepareSelectedSuggestion(t.allocator, &session.store, &fixture.env, "question", "answer");
        defer work.destroy();
        try t.expectEqualStrings(case.expected, work.config.model.name);
        try t.expectEqualStrings("ds", work.config.selected_provider.?);
        try t.expectEqualStrings("Bearer fake-test-key", work.client.authorization);
        try t.expectEqual(@as(u32, 2300), work.config.limits.request_timeout_ms);
        try t.expectEqualStrings(pro, app.client.config.model.name);
        try t.expect((work.client.route.proxy_url != null) == (app.client.route.proxy_url != null));
    }
}
