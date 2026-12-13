test "Anthropic session resume invalidates null-hash replay when the schema is unknown" {
    const a = std.testing.allocator;
    const adapter = @import("../llm/anthropic.zig");
    const native = "{\"role\":\"assistant\",\"content\":[{\"type\":\"thinking\",\"thinking\":\"private null-hash plan\",\"signature\":\"signed null-hash fixture\"},{\"type\":\"redacted_thinking\",\"data\":\"opaque null-hash fixture\"},{\"type\":\"tool_use\",\"id\":\"saved-call\",\"name\":\"write_file\",\"input\":{\"path\":\"must-not-run.txt\",\"content\":\"no\"}}]}";
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    try writeSessionTestConfig(fixture.tmp.dir,
        \\{"llm":{"default":"opencode-go/claude-haiku-5-5","providers":{"opencode-go":{"base_url":"https://opencode.ai/zen/go/v1","kind":"opencode_go","api_key":"fake-null-hash-resume","models":{"claude-haiku-5-5":{"protocol":"anthropic","context_tokens":32768,"output_tokens":4096}}}}}}
    );
    var id: ids.Id = undefined;
    {
        var source = try fixture.open(.{});
        defer source.deinit();
        id = source.session_id;
        const state: checkpoint.State = .{
            .tool_schema_hash = null,
            .system = "frozen Anthropic system",
            .selector = .{ .configured = .anthropic, .selected = .anthropic, .initial_attempted = true },
            .estimator = .{ .per_mille = 1200 },
            .last_context_tokens = 77,
            .context_tokens = 32768,
            .permission_id = 19,
            .messages = &.{
                .{ .role = .user, .blocks = &.{.{ .text = "original question" }} },
                .{ .role = .assistant, .blocks = &.{
                    .{ .reasoning = "private null-hash plan" },
                    .{ .tool_call = .{ .id = "saved-call", .name = "write_file", .arguments = "{\"path\":\"must-not-run.txt\",\"content\":\"no\"}" } },
                }, .replay = .{ .scope = .{ .connection = ProviderId.opencode_go.baseUrl(), .model = "claude-haiku-5-5", .protocol = .anthropic }, .json = native } },
                .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "saved-call", .text = "prior result" } }} },
                .{ .role = .assistant, .blocks = &.{.{ .text = "original answer" }} },
            },
        };
        // Save the nullable-hash DTO directly: Runtime export/saveOnExit would
        // replace null with the current schema hash and miss this restore path.
        const payload = try checkpoint.encode(a, state);
        defer a.free(payload);
        const selection = try selections.capture(source.app.?.config.value);
        const bytes = try resume_codec.encode(a, id, &selection, payload);
        defer a.free(bytes);
        var lease = try resume_store.Lease.create(&source.project_root, id);
        defer lease.deinit();
        try lease.save(&source.project_root, bytes);
    }
    var restored = try fixture.open(.{ .resume_session = id });
    defer restored.deinit();
    const app = restored.app.?;
    try std.testing.expectEqual(id, restored.session_id);
    try std.testing.expect(restored.resume_lease.?.writable and !restored.read_only);
    try std.testing.expect(!restored.global_config.?.value.imageActive());
    try std.testing.expectEqual(@as(?u64, 77), app.runtime.last_context_tokens);
    try std.testing.expect(restored.initial_context.?.known);
    try std.testing.expectEqual(@as(u64, 77), restored.initial_context.?.tokens);
    try std.testing.expectEqual(@as(u64, 0), app.runtime.permission_id);
    try std.testing.expect(!app.journal.started);
    const expected: []const p.Message = &.{
        .{ .role = .user, .blocks = &.{.{ .text = "original question" }} },
        .{ .role = .assistant, .blocks = &.{.{ .tool_call = .{ .id = "saved-call", .name = "write_file", .arguments = "{\"path\":\"must-not-run.txt\",\"content\":\"no\"}" } }} },
        .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "saved-call", .text = "prior result" } }} },
        .{ .role = .assistant, .blocks = &.{.{ .text = "original answer" }} },
    };
    try std.testing.expectEqualDeep(expected, app.runtime.messages());
    const wire = try adapter.encode(a, .{
        .scope = .{ .connection = app.config.value.provider.base_url, .model = app.config.value.model.name, .protocol = .anthropic },
        .system = app.runtime.system,
        .messages = app.runtime.messages(),
        .tools = app.runtime.executor.schemas,
        .model_output_tokens = app.config.value.model.output_tokens,
    });
    defer a.free(wire);
    for ([_][]const u8{ "signed null-hash fixture", "opaque null-hash fixture", "private null-hash plan", "\"thinking\"", "\"redacted_thinking\"" }) |stale| {
        try std.testing.expect(std.mem.indexOf(u8, wire, stale) == null);
    }
    const encoded = try std.json.parseFromSlice(std.json.Value, a, wire, .{});
    defer encoded.deinit();
    const wire_tools = encoded.value.object.get("tools").?.array.items;
    try std.testing.expectEqual(app.runtime.executor.schemas.len, wire_tools.len);
    try std.testing.expectEqualStrings("background", wire_tools[wire_tools.len - 2].object.get("name").?.string);
    try std.testing.expectEqualStrings("edit_file", wire_tools[wire_tools.len - 1].object.get("name").?.string);
    const messages = encoded.value.object.get("messages").?.array.items;
    try std.testing.expectEqual(@as(usize, 4), messages.len);
    try std.testing.expectEqualStrings("original question", messages[0].object.get("content").?.array.items[0].object.get("text").?.string);
    const call = messages[1].object.get("content").?.array.items[0].object;
    try std.testing.expectEqualStrings("tool_use", call.get("type").?.string);
    try std.testing.expectEqualStrings("saved-call", call.get("id").?.string);
    try std.testing.expectEqualStrings("write_file", call.get("name").?.string);
    const result = messages[2].object.get("content").?.array.items[0].object;
    try std.testing.expectEqualStrings("tool_result", result.get("type").?.string);
    try std.testing.expectEqualStrings("saved-call", result.get("tool_use_id").?.string);
    try std.testing.expectEqualStrings("prior result", result.get("content").?.string);
    try std.testing.expectEqualStrings("original answer", messages[3].object.get("content").?.array.items[0].object.get("text").?.string);
    try std.testing.expectError(error.FileNotFound, fixture.tmp.dir.statFile(std.testing.io, "must-not-run.txt", .{}));
}
test "closed turn checkpoint is resumable before exit" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const home = sandbox.path();
    var id: ids.Id = undefined;
    {
        var source = try Session.init(a, io, &sandbox.env, home, .{});
        defer source.deinit();
        try source.connection().configure("fake-incremental-checkpoint");
        id = source.session_id;
        try source.app.?.runtime.restoreCheckpoint(.{
            .system = "saved system",
            .selector = source.app.?.runtime.selector,
            .estimator = .{},
            .last_context_tokens = null,
            .permission_id = 0,
            .messages = &.{
                .{ .role = .user, .blocks = &.{.{ .text = "incremental question" }} },
                .{ .role = .assistant, .blocks = &.{.{ .text = "incremental answer" }} },
            },
        });
        source.app.?.runtime.observer.notify(.{ .event = .{ .assistant_committed = &.{.{ .text = "incremental answer" }} } });
        try std.testing.expect(source.checkpointError() == null);
        try std.testing.expect(source.resume_lease != null);
        try std.testing.expect(source.resume_lease.?.writable);
        var selection_path: [80]u8 = undefined;
        const relative = try std.fmt.bufPrint(&selection_path, ".thin/sessions/{s}.selection.json", .{id});
        try std.testing.expectError(error.FileNotFound, sandbox.tmp.dir.statFile(io, relative, .{}));
        releaseLease(&source);
    }
    {
        var resumed = try Session.initWithOptions(a, io, &sandbox.env, home, .{}, .{ .resume_session = id });
        defer resumed.deinit();
        try std.testing.expectEqual(@as(usize, 2), resumed.app.?.runtime.messages().len);
        try std.testing.expectEqualStrings("incremental question", resumed.app.?.runtime.messages()[0].blocks[0].text);
        try std.testing.expectEqualStrings("incremental answer", resumed.app.?.runtime.messages()[1].blocks[0].text);
        try std.testing.expect(resumed.resume_lease.?.writable);
    }
}
test "checkpoint save conflict reaches UI without changing restored history" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    var source = try fixture.open(.{});
    defer source.deinit();
    try source.connection().configure("fake-checkpoint-conflict");
    try seedSessionTestHistory(&source);
    source.publishCheckpoint();
    try std.testing.expect(source.resume_lease != null);
    try std.testing.expect(source.checkpointError() == null);
    source.setCheckpointFailure(error.NoSpaceLeft);
    try std.testing.expectEqual(error.NoSpaceLeft, source.connection().current().checkpoint_error.?);
    try std.testing.expect(source.connection().current().log_error == null);
    source.publishCheckpoint();
    try std.testing.expect(source.checkpointError() == null);
    var buffer: [100]u8 = undefined;
    const path = try std.fmt.bufPrint(&buffer, ".thin/sessions/{s}.session", .{source.session_id});
    // Simulate a noncooperating writer; publication must retain the disk CAS.
    try fixture.tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = "externally changed generation" });
    source.publishCheckpoint();
    try std.testing.expectEqual(error.ResumeConflict, source.checkpointError().?);
    try std.testing.expectEqual(error.ResumeConflict, source.connection().current().checkpoint_error.?);
    try expectSessionTestHistory(&source);
}
test "metadata publication failures survive both stage orders through terminal publication" {
    for ([_]bool{ true, false }) |official_first| {
        for ([_]MetadataPublicationFixture.Fault{ .cache, .display, .none }) |fault| {
            for ([_]bool{ true, false }) |manual| try MetadataPublicationFixture.check(official_first, fault, manual);
        }
    }
}
test "initial default adopts late public metadata without cycling or normalizing preference" {
    const Fetch = struct {
        var release: std.atomic.Value(bool) = .init(false);
        fn official(a: std.mem.Allocator, _: metadata.Request, id: ProviderId, key: ?[]const u8) !metadata.Listing {
            try std.testing.expectEqual(ProviderId.opencode_go, id);
            try std.testing.expectEqualStrings("fake-public-effort", key.?);
            return metadata.parseListing(a, "{\"data\":[{\"id\":\"gpt-6-luna\",\"context_window\":131072}]}", id);
        }
        fn public(a: std.mem.Allocator, request: metadata.Request) !metadata.Listing {
            const io = request.io;
            const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + 5000;
            while (!release.load(.acquire)) {
                if (std.Io.Clock.awake.now(io).toMilliseconds() >= deadline) return error.FixtureCompletionTimeout;
                try std.Io.sleep(io, .fromMilliseconds(1), .awake);
            }
            return metadata.parseDev(a, @embedFile("models_dev_fixture.json"));
        }
    };
    const a = std.testing.allocator;
    const io = std.testing.io;
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const home = sandbox.path();
    var session = try Session.initWithOptions(a, io, &sandbox.env, home, .{}, .{ .auto_refresh_models = true });
    defer session.deinit();
    Fetch.release.store(false, .release);
    defer Fetch.release.store(true, .release);
    session.metadata_fetch = Fetch.official;
    session.metadata_dev_fetch = Fetch.public;
    try session.connection().configureProvider(.opencode_go, "fake-public-effort");
    try session.connection().selectModel("opencode-go/gpt-6-luna");
    const before = session.app.?.config.value.model;
    try std.testing.expect(before.reasoning == null);
    try std.testing.expect(Session.pollModels(&session, true));
    const job = session.metadata_job.?;
    if (job.future) |*future| future.await(io);
    job.future = null;
    try std.testing.expect(Session.pollModels(&session, true));
    try std.testing.expectError(error.ThinkingCapabilitiesLoading, Session.cycleEffort(&session));
    try std.testing.expect(session.app.?.config.value.model.reasoning == null);
    Fetch.release.store(true, .release);
    MetadataFixture.finish(&session);
    try std.testing.expect(Session.pollModels(&session, true));
    try std.testing.expect(session.metadata_job == null);
    try std.testing.expect(session.pending_default_origin == null);
    if (session.settings_notice) |notice| try std.testing.expect(std.mem.find(u8, notice.text, "not applied") == null);
    try std.testing.expectEqual(presentation.ReasoningEffort.off, try persistedEffortForTest(&session));
    const config = session.app.?.config.value;
    const next = presentation.ReasoningEffort.off;
    try std.testing.expectEqual(presentation.ReasoningEffort.off, session.preferred_effort.?);
    try std.testing.expectEqual(cfg.ReasoningSource.metadata, config.model.reasoning_source);
    try std.testing.expectEqualStrings(next.name().?, config.model.reasoning_effort.?);
    try std.testing.expect(session.capabilitiesFor(config).levels.contains(next));
    try std.testing.expectEqual(before.context_tokens, config.model.context_tokens);
    try std.testing.expectEqual(before.output_tokens, config.model.output_tokens);
    try std.testing.expectEqual(before.protocol, config.model.protocol);
    // Subsequent refreshes must not replace the now-accepted map.
    const accepted = config.model.reasoning;
    session.metadata_cache.deinit(session.allocator);
    session.metadata_cache = .{};
    try std.testing.expectEqualStrings(next.name().?, session.app.?.config.value.model.reasoning_effort.?);
    _ = try Session.cycleEffort(&session);
    try std.testing.expect(Session.sameDeclaration(accepted, session.app.?.config.value.model.reasoning));
    try std.testing.expect(!session.app.?.journal.started);
}
test "provider reasoning source DeepSeek then Go Haiku applies global default with early or late capabilities" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    for ([_]bool{ false, true }) |late| {
        for ([_]presentation.ReasoningEffort{ .medium, .high }) |wanted| {
            var sandbox = try TempHome.init();
            defer sandbox.deinit();
            const home = sandbox.path();
            var session = try Session.initWithOptions(a, io, &sandbox.env, home, .{}, .{});
            defer session.deinit();
            try setGlobalEffortForTest(&session, wanted);
            var deepseek_listing = try metadata.parseListing(a,
                \\{"data":[{"id":"deepseek-flash","effort":{"supported_levels":["off","low","high","max"]}}]}
            , .deepseek);
            defer deepseek_listing.deinit(a);
            session.metadata_cache.deinit(a);
            session.metadata_cache = try metadata.commit(&session.store.root, metadata.bit(.deepseek), deepseek_listing);
            try session.connection().configureProvider(.deepseek, "fake-haiku-sequence-ds");
            try std.testing.expectEqualStrings("deepseek-flash", session.app.?.config.value.model.name);
            try std.testing.expectEqualStrings("high", session.app.?.config.value.model.reasoning_effort.?);
            var go_unknown = try metadata.parseListing(a,
                \\{"data":[{"id":"claude-haiku-5-5","protocol":"anthropic"}]}
            , .opencode_go);
            defer go_unknown.deinit(a);
            var go_known = try metadata.parseListing(a,
                \\{"data":[{"id":"claude-haiku-5-5","protocol":"anthropic","effort":{"format":"anthropic","supported_levels":["off","low","medium","high","max"]}}]}
            , .opencode_go);
            defer go_known.deinit(a);
            publicReasoningFixture(&go_known, "claude-haiku-5-5");
            session.metadata_cache.deinit(a);
            session.metadata_cache = try metadata.commit(&session.store.root, metadata.bit(.opencode_go), if (late) go_unknown else go_known);
            try session.connection().configureProvider(.opencode_go, "fake-haiku-sequence-go");
            try std.testing.expectEqualStrings("deepseek-flash", session.app.?.config.value.model.name);
            try session.connection().selectModel("opencode-go/claude-haiku-5-5");
            const before = session.app.?.config.value.model;
            if (late) {
                try std.testing.expect(session.pending_default_origin != null);
                try std.testing.expect(before.reasoning == null and before.reasoning_effort == null);
                try std.testing.expectEqual(wanted, session.connection().current().pending_default_effort.?);
                session.metadata_cache.deinit(a);
                session.metadata_cache = try metadata.commit(&session.store.root, metadata.bit(.opencode_go), go_known);
                const borrowed = session.effortCandidate(session.app.?.config.value).model.reasoning.?.map.high.?;
                try std.testing.expect(!(try session.completeInitialDefault(false)));
                session.app.?.runtime.busy.store(true, .release);
                try std.testing.expect(!(try session.completeInitialDefault(true)));
                session.app.?.runtime.busy.store(false, .release);
                try std.testing.expect(try session.completeInitialDefault(true));
                try std.testing.expect(borrowed.ptr != session.app.?.config.value.model.reasoning.?.map.high.?.ptr);
            }
            const model = session.app.?.config.value.model;
            try std.testing.expectEqualStrings(wanted.name().?, model.reasoning_effort.?);
            try std.testing.expectEqual(thinking.Format.anthropic, model.reasoning.?.format);
            try std.testing.expectEqual(wanted, session.connection().current().reasoning_effort);
            try std.testing.expectEqual(wanted, session.app.?.journal.selection.?.effort.?);
            try std.testing.expectEqual(model.protocol, session.app.?.journal.selection.?.protocol);
            try std.testing.expectEqualStrings(model.name, session.app.?.journal.selection.?.model());
            try std.testing.expectEqual(before.context_tokens, model.context_tokens);
            try std.testing.expectEqual(before.output_tokens, model.output_tokens);
            try std.testing.expectEqual(before.protocol, model.protocol);
            try std.testing.expect(session.pending_default_origin == null);
            try std.testing.expectEqual(wanted, try persistedEffortForTest(&session));
            var disk = try session.store.loadExisting();
            defer cfg.release(&disk);
            try std.testing.expectEqualStrings("opencode-go/claude-haiku-5-5", disk.value.registry.?.default);
            try std.testing.expect(disk.value.registry.?.find("opencode-go").?.patchFor("claude-haiku-5-5") == null);
            session.metadata_cache.deinit(a);
            session.metadata_cache = .{};
            try std.testing.expect(!(try session.completeInitialDefault(true)));
            try std.testing.expectEqualStrings(wanted.name().?, session.app.?.config.value.model.reasoning_effort.?);
            try std.testing.expect(!session.app.?.journal.started);
            try std.testing.expectError(error.FileNotFound, sandbox.tmp.dir.statFile(io, ".thin/settings.json", .{}));
        }
    }
}
test "thinking adjustment is announced on selection but not on restart, even with late capabilities" {
    try checkThinkingAdjustment(.medium);
    try checkThinkingAdjustment(.off);
}

fn checkThinkingAdjustment(saved: presentation.ReasoningEffort) !void {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |late| {
        var sandbox = try TempHome.init();
        defer sandbox.deinit();
        for ([_]bool{ true, false }) |select| {
            var session = try Session.initWithOptions(a, std.testing.io, &sandbox.env, sandbox.path(), .{}, .{});
            defer session.deinit();
            if (select) {
                try session.connection().configureProvider(.opencode_go, "fixture-key");
                try setGlobalEffortForTest(&session, saved);
            }
            var listing = try metadata.parseListing(a,
                \\{"data":[{"id":"gpt-6-luna","protocol":"responses","effort":{"supported_levels":["low","high"]}}]}
            , .opencode_go);
            defer listing.deinit(a);
            publicReasoningFixture(&listing, "gpt-6-luna");
            if (!late and select) {
                session.metadata_cache.deinit(a);
                session.metadata_cache = try metadata.commit(&session.store.root, metadata.bit(.opencode_go), listing);
            }
            if (select) try session.connection().selectModel("opencode-go/gpt-6-luna");
            if (late) {
                try std.testing.expectEqual(SettingsNotice.Kind.capability_pending, session.settings_notice.?.kind);
                // Supply capabilities in memory so the restart also starts without a cache.
                std.mem.swap(@TypeOf(listing.directory), &session.metadata_cache.directory, &listing.directory);
                session.metadata_cache.directory_mask = metadata.bit(.opencode_go);
                try std.testing.expect(try session.completeInitialDefault(true));
            }
            const state = session.connection().current();
            try std.testing.expectEqualStrings("gpt-6-luna", session.app.?.config.value.model.name);
            const expected: presentation.ReasoningEffort = if (saved == .off) .unspecified else .high;
            try std.testing.expectEqual(expected, state.reasoning_effort);
            try std.testing.expectEqualStrings(saved.name().?, session.global_config.?.value.registry.?.reasoning_effort.?);
            const request = r.withReasoning(session.app.?.config.value, @import("../tests/adapter_test_support.zig").request(.responses));
            try std.testing.expectEqual(expected, presentation.ReasoningEffort.fromName(request.reasoning_effort));
            try std.testing.expect(request.thinking == null);
            if (select) {
                const message = if (saved == .off) "Thinking off unsupported by this model" else "Saved thinking level adjusted for this model; preference unchanged";
                try std.testing.expectEqualStrings(message, state.settings_notice.?.text);
                try std.testing.expect(state.settings_notice.?.controller_only);
                try session.connection().selectModel("opencode-go/gpt-6-luna");
                try std.testing.expect(session.settings_notice == null);
            } else try std.testing.expect(state.settings_notice == null);
        }
    }
}
test "unsupported off stays unset when login activates the configured model" {
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    try writeSessionTestConfig(sandbox.tmp.dir,
        \\{"llm":{"default":"opencode-go/gpt-6-luna","reasoning_effort":"off","providers":{"opencode-go":{"base_url":"https://opencode.ai/zen/go/v1","kind":"opencode_go","models":{"gpt-6-luna":{"protocol":"responses","context_tokens":65536,"reasoning":{"map":{"low":"low","high":"high"}}}}}}}}
    );
    var session = try Session.initWithOptions(std.testing.allocator, std.testing.io, &sandbox.env, sandbox.path(), .{}, .{});
    defer session.deinit();
    try std.testing.expectEqual(SettingsNotice.Kind.login_required, session.settings_notice.?.kind);
    try session.connection().configureProvider(.opencode_go, "fixture-key");
    try std.testing.expect(session.app.?.config.value.model.reasoning_effort == null);
    try std.testing.expect(session.settings_notice == null);
    try std.testing.expectEqual(presentation.ReasoningEffort.off, try persistedEffortForTest(&session));
}

test "unresolved startup model takes priority over unknown thinking levels" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    try fixture.env.put("SESSION_TEST_KEY", "fixture-key");
    try writeSessionTestConfig(fixture.tmp.dir,
        \\{"llm":{"default":"local/missing","providers":{"local":{"base_url":"https://local.invalid/v1","api_key_env":"SESSION_TEST_KEY","models":{"available":{"protocol":"chat","context_tokens":32768}}}}}}
    );
    var session = try fixture.open(.{});
    defer session.deinit();
    try std.testing.expect(session.pending.?.value.selection_pending);
    try std.testing.expectEqual(SettingsNotice.Kind.model_unavailable, session.connection().current().settings_notice.?.kind);
    try session.connection().selectModel("local/available");
    try std.testing.expectEqual(SettingsNotice.Kind.capability_pending, session.settings_notice.?.kind);
}

test "first activation defaults clamp without changing preference and own late cache maps" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    for ([_]presentation.ReasoningEffort{ .medium, .off, .high }) |saved| {
        for ([_]bool{ false, true }) |late| {
            var sandbox = try TempHome.init();
            defer sandbox.deinit();
            const home = sandbox.path();
            // Login activates the preselected alias. Declare it without a key;
            // selecting an undeclared provider before /login is not onboarding.
            try writeSessionTestConfig(sandbox.tmp.dir,
                \\{"llm":{"default":"opencode-go/gpt-6-luna","providers":{"opencode-go":{"base_url":"https://opencode.ai/zen/go/v1","kind":"opencode_go"}}}}
            );
            var session = try Session.initWithOptions(a, io, &sandbox.env, home, .{}, .{});
            defer session.deinit();
            try setGlobalEffortForTest(&session, saved);
            var listing = try metadata.parseListing(a, "{\"data\":[{\"id\":\"gpt-6-luna\",\"protocol\":\"responses\",\"effort\":{\"supported_levels\":[\"off\",\"low\",\"high\",\"max\"]}}]}", .opencode_go);
            defer listing.deinit(a);
            publicReasoningFixture(&listing, "gpt-6-luna");
            if (!late) {
                session.metadata_cache.deinit(a);
                session.metadata_cache = try metadata.commit(&session.store.root, metadata.bit(.opencode_go), listing);
            }
            try session.connection().configureProvider(.opencode_go, "fake-default-effort");
            const before = session.app.?.config.value.model;
            if (late) {
                try std.testing.expect(session.pending_default_origin != null);
                try std.testing.expectEqual(saved, session.connection().current().pending_default_effort.?);
                try std.testing.expect(before.reasoning_effort == null);
                session.metadata_cache.deinit(a);
                session.metadata_cache = try metadata.commit(&session.store.root, metadata.bit(.opencode_go), listing);
                const borrowed = session.effortCandidate(session.app.?.config.value).model.reasoning.?.map.high.?;
                try std.testing.expect(!(try session.completeInitialDefault(false)));
                session.app.?.runtime.busy.store(true, .release);
                try std.testing.expect(!(try session.completeInitialDefault(true)));
                session.app.?.runtime.busy.store(false, .release);
                session.read_only = true;
                try std.testing.expect(!(try session.completeInitialDefault(true)));
                session.read_only = false;
                try std.testing.expect(try session.completeInitialDefault(true));
                try std.testing.expect(borrowed.ptr != session.app.?.config.value.model.reasoning.?.map.high.?.ptr);
            }
            const config = session.app.?.config.value;
            const cap = session.capabilitiesFor(config);
            try std.testing.expectEqualStrings(cap.effective(saved.name()).?, config.model.reasoning_effort.?);
            try std.testing.expectEqual(saved, try persistedEffortForTest(&session));
            try std.testing.expect(session.pending_default_origin == null);
            try std.testing.expectEqual(before.context_tokens, config.model.context_tokens);
            try std.testing.expectEqual(before.output_tokens, config.model.output_tokens);
            try std.testing.expectEqual(before.protocol, config.model.protocol);
            const accepted = config.model.reasoning;
            session.metadata_cache.deinit(a);
            session.metadata_cache = .{};
            try std.testing.expect(!(try session.completeInitialDefault(true)));
            try std.testing.expect(Session.sameDeclaration(accepted, session.app.?.config.value.model.reasoning));
            try std.testing.expectEqualStrings(cap.map.high.?, session.app.?.config.value.model.reasoning.?.map.high.?);
            try std.testing.expect(!session.app.?.journal.started);
        }
    }
}
test "owner thinking selections merge only after join and preserve cache ownership" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const home = sandbox.path();
    var session = try Session.initWithOptions(a, io, &sandbox.env, home, .{}, .{});
    defer session.deinit();
    try session.connection().configureProvider(.opencode_go, "fixture-key");
    try session.connection().selectModel("opencode-go/gpt-6-luna");
    var listing = try metadata.parseListing(a, "{\"data\":[{\"id\":\"gpt-6-luna\",\"protocol\":\"responses\",\"effort\":{\"supported_levels\":[\"low\",\"high\"]}}]}", .opencode_go);
    defer listing.deinit(a);
    publicReasoningFixture(&listing, "gpt-6-luna");
    session.metadata_cache.deinit(a);
    session.metadata_cache = try metadata.commit(&session.store.root, metadata.bit(.opencode_go), listing);
    const app = session.app.?;
    const before = app.config.value.model;
    const borrowed = session.effortCandidate(app.config.value).model.reasoning.?.map.high.?;
    try session.beginOwnerTask();
    try std.testing.expectError(error.Busy, session.guardSelection());
    try Session.setEffort(&session, .high);
    try std.testing.expectEqualStrings("high", session.connection().current().reasoning_effort.name().?);
    try std.testing.expectEqual(before.reasoning_effort, app.config.value.model.reasoning_effort);
    try std.testing.expect(Session.sameDeclaration(before.reasoning, app.config.value.model.reasoning));
    const owned = app.thinking_control.get().?.reasoning.?.map.high.?;
    try std.testing.expect(borrowed.ptr != owned.ptr);
    session.metadata_cache.deinit(a);
    session.metadata_cache = .{};
    try std.testing.expectEqualStrings("high", owned);
    session.read_only = true;
    try std.testing.expectError(error.ResumeReadOnly, Session.setEffort(&session, .low));
    session.read_only = false;
    try std.testing.expectError(error.InvalidReasoningEffort, Session.setEffort(&session, .unknown));
    try Session.setEffort(&session, .low);
    _ = try Session.cycleEffort(&session);
    const last = try Session.cycleEffort(&session);
    try std.testing.expectEqual(before.reasoning_effort, app.config.value.model.reasoning_effort);
    // No worker was spawned in this fixture; finish models the completed join.
    session.finishOwnerTask();
    try std.testing.expectEqualStrings(last.name().?, app.config.value.model.reasoning_effort.?);
    try std.testing.expect(app.thinking_control.get() == null);
    try std.testing.expect(!session.owner_task_active);
}
