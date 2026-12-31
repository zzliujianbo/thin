test "metadata refresh reports stage and outcome independently of display text" {
    var event = (refresh_event.Event{}).begin(.manual);
    try std.testing.expect(event.valid());
    event.publish(.waiting_public, .official_updated);
    try std.testing.expect(event.valid());
    const partial = event;
    event.publish(.finished, .official_only);
    try std.testing.expect(event.valid() and !event.result.success() and event.newer(partial));
    const next = event.begin(.automatic);
    try std.testing.expect(next.valid() and next.newer(event));
    try std.testing.expectEqual(refresh_event.Result.pending, next.result);
}
test "display-only reported usage does not count as a policy limit change" {
    const current: cfg.Limits = .{};
    var declared = current;
    declared.show_reported_usage = false;
    try std.testing.expect(cfg.policyLimitsEqual(current, declared));
    declared.request_timeout_ms += 1;
    try std.testing.expect(!cfg.policyLimitsEqual(current, declared));
}
test "global defaults distinguish machine prefixes from summarized or assistant history" {
    const Message = @import("../core/protocol.zig").Message;
    const context = @import("../core/context.zig");
    const machine: Message = .{ .role = .context, .blocks = &.{.{ .text = "owned environment prefix" }} };
    try std.testing.expect(!hasConversationData(&.{machine}));
    const lookalike: Message = .{ .role = .context, .blocks = &.{.{ .text = context.summary_marker ++ "not an actual summary" }} };
    try std.testing.expect(!hasConversationData(&.{lookalike}));
    const summary: Message = .{ .role = .context, .origin = .summary, .blocks = &.{.{ .text = "prior user content" }} };
    try std.testing.expect(hasConversationData(&.{summary}));
    try std.testing.expect(hasConversationData(&.{ machine, .{ .role = .assistant, .blocks = &.{.{ .text = "saved reply" }} } }));
}
test "session usage cold restore includes idle auxiliary completion but never a selection-only copy" {
    const Totals = @import("../core/session_usage.zig").Totals;
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    var id: ids.Id = undefined;
    const expected: Totals = .{ .input = 17, .output = 9, .total = 26 };
    {
        var session = try fixture.open(.{});
        defer session.deinit();
        try session.connection().configure("fixture-key");
        id = session.session_id;
        session.app.?.runtime.session_usage.record(session.io, .{ .input_tokens = 10, .output_tokens = 5 });
        try session.persistCheckpointInner(false);
        const job = try session.allocator.create(SuggestionJob);
        const Work = struct {
            usage: *?p.Usage,
            pub fn run(self: *@This(), _: *const p.Cancellation) suggestion.Result {
                self.usage.* = .{ .input_tokens = 7, .output_tokens = 4 };
                return .idle; // A rejected/empty suggestion still consumed tokens.
            }
            pub fn destroy(_: *@This()) void {}
        };
        var work: Work = .{ .usage = &job.usage };
        session.launchSuggestion(job, &work);
        // Test owns a nonblocking fake worker. Join once before poll's normal
        // completion path; closeSuggestions must not collect this report twice.
        const start = std.Io.Clock.awake.now(session.io);
        while (session.suggestion_jobs != null) {
            session.pollSuggestions();
            if (session.suggestion_jobs == null) break;
            if (start.untilNow(session.io, .awake).toMilliseconds() >= 2000) return error.SuggestionTestTimeout;
            try std.Io.sleep(session.io, .fromMilliseconds(1), .awake);
        }
        try std.testing.expectEqual(expected, session.connection().current().usage_totals);
        // No saveOnExit: the post-terminal result itself must be durable.
    }
    try writeSessionTestConfig(fixture.tmp.dir, session_test_config); // No local credential.
    {
        var restored = try fixture.open(.{ .resume_session = id });
        defer restored.deinit();
        try std.testing.expect(restored.app == null);
        try std.testing.expectEqual(expected, restored.connection().current().usage_totals);
        try restored.connection().configure("fixture-key");
        try std.testing.expectEqual(expected, restored.connection().current().usage_totals);
        restored.app.?.runtime.session_usage.record(restored.io, .{ .input_tokens = 1, .output_tokens = 1 });
        try std.testing.expectEqual(Totals{ .input = 18, .output = 10, .total = 28 }, restored.connection().current().usage_totals);
    }
    var fresh = try fixture.open(.{ .restore_selection = id });
    defer fresh.deinit();
    try std.testing.expect(!std.mem.eql(u8, &id, &fresh.session_id));
    try std.testing.expectEqual(Totals{}, fresh.connection().current().usage_totals);
}

test "only a full resume restores a ready suggestion after login and a settings change revokes it" {
    const t = std.testing;
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    const draft = "检查代码的边界情况";
    const id = blk: {
        var source = try fixture.open(.{});
        defer source.deinit();
        try source.connection().configure("fixture-key");
        try seedSessionTestHistory(&source);
        source.suggestion_view = (suggestion.Result{ .ready = .from(draft) }).view(7);
        source.closeSuggestions();
        try t.expect(try source.saveOnExit());
        break :blk source.session_id;
    };
    {
        var fresh = try fixture.open(.{ .restore_selection = id });
        defer fresh.deinit();
        try t.expect(!fresh.suggestionView().present());
    }
    try writeSessionTestConfig(fixture.tmp.dir, session_test_config);
    {
        var restored = try fixture.open(.{ .resume_session = id });
        defer restored.deinit();
        try t.expect(restored.app == null and !restored.suggestionView().present());
        const conn = restored.connection();
        try conn.configure("fixture-key");
        const view = restored.suggestionView();
        try t.expect(view.generation != 0 and view.status == .ready);
        try t.expectEqualStrings(draft, view.text.slice());
        try t.expect(restored.suggestion_jobs == null);
        try conn.suggestion_model_fn.?(conn.context, .off);
        try t.expect(!restored.suggestionView().present());
        // The settings commit must revoke the saved draft without saveOnExit.
    }
    var again = try fixture.open(.{ .resume_session = id });
    defer again.deinit();
    try t.expect(again.app != null and !again.suggestionView().present());
}

test "unusable archived suggestions do not hide history or survive the next save" {
    const t = std.testing;
    const a = t.allocator;
    const oversized: [suggestion.Text.max_bytes + 1]u8 = @splat('x');
    for ([_][]const u8{ "first\nsecond", &oversized, "Authorization: example", "copy fixture-key" }) |draft| {
        var fixture = try SessionTestFixture.init();
        defer fixture.deinit();
        const id = blk: {
            var source = try fixture.open(.{});
            defer source.deinit();
            try source.connection().configure("fixture-key");
            try seedSessionTestHistory(&source);
            const app = source.app.?;
            // Write a well-formed checkpoint without passing through the live filter.
            var state = try app.runtime.checkpoint();
            state.next_suggestion = draft;
            const payload = try checkpoint.encode(a, state);
            defer a.free(payload);
            const selection = try selections.capture(app.config.value);
            const bytes = try resume_codec.encode(a, source.session_id, &selection, payload);
            defer a.free(bytes);
            var lease = try resume_store.Lease.create(&source.project_root, source.session_id);
            defer lease.deinit();
            try lease.save(&source.project_root, bytes);
            break :blk source.session_id;
        };
        var restored = try fixture.open(.{ .resume_session = id });
        defer restored.deinit();
        try t.expect(!restored.suggestionView().present());
        try t.expect(try restored.saveOnExit());
        const bytes = try restored.resume_lease.?.load(&restored.project_root);
        defer a.free(bytes);
        const saved = try resume_codec.decode(a, bytes, id);
        defer saved.state.deinit();
        try t.expect(saved.state.value.next_suggestion == null);
        try t.expectEqualStrings("saved answer", saved.state.value.messages[3].blocks[0].text);
    }
}

test "session usage retries a transient idle save once after cooldown and join" {
    const Totals = @import("../core/session_usage.zig").Totals;
    for ([_]bool{ false, true }) |fail_retry| {
        var fixture = try SessionTestFixture.init();
        defer fixture.deinit();
        var id: ids.Id = undefined;
        {
            var session = try fixture.open(.{});
            defer session.deinit();
            try session.connection().configure("fixture-key");
            id = session.session_id;
            session.app.?.runtime.session_usage.record(session.io, .{ .input_tokens = 1, .output_tokens = 2 });
            try session.persistCheckpointInner(false);
            const original = session.resume_lease.?.expected.?;
            var job: SuggestionJob = .{ .generation = 1, .next = null, .usage = .{ .input_tokens = 7, .output_tokens = 4 } };
            session.collectSuggestionUsage(&job);
            const allocator = session.allocator;
            var fault = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
            {
                session.allocator = fault.allocator();
                defer session.allocator = allocator;
                session.pollSuggestions();
            }
            try std.testing.expect(fault.has_induced_failure);
            try std.testing.expectEqual(error.OutOfMemory, session.checkpointError().?);
            try std.testing.expect(session.suggestion_save == .retry_at_ms);
            // Pin a future deadline; no sleeping or scheduler timing assumptions.
            session.suggestion_save = .{ .retry_at_ms = std.math.maxInt(i64) };
            session.pollSuggestions();
            try std.testing.expectEqual(original, session.resume_lease.?.expected.?);
            try session.beginOwnerTask();
            session.suggestion_save = .{ .retry_at_ms = 0 };
            session.pollSuggestions();
            try std.testing.expectEqual(original, session.resume_lease.?.expected.?);
            if (fail_retry) {
                fault = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
                session.allocator = fault.allocator();
                defer session.allocator = allocator;
                session.finishOwnerTask();
                try std.testing.expect(fault.has_induced_failure);
            } else session.finishOwnerTask();
            session.pollSuggestions();
            if (fail_retry) {
                try std.testing.expectEqual(error.OutOfMemory, session.checkpointError().?);
                try std.testing.expectEqual(original, session.resume_lease.?.expected.?); // No third attempt.
                try std.testing.expect(try session.saveOnExit()); // Ordinary safe point still recovers.
            } else try std.testing.expect(session.checkpointError() == null);
        }
        var restored = try fixture.open(.{ .resume_session = id });
        defer restored.deinit();
        try std.testing.expectEqual(Totals{ .input = 8, .output = 6, .total = 14 }, restored.usageTotals());
    }
}

test "session usage does not idle retry a checkpoint CAS conflict or write a read-only session" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    var session = try fixture.open(.{});
    defer session.deinit();
    try session.connection().configure("fixture-key");
    try seedSessionTestHistory(&session);
    try session.persistCheckpointInner(false);
    const expected = session.resume_lease.?.expected;
    var job: SuggestionJob = .{ .generation = 1, .next = null, .usage = .{ .input_tokens = 6 } };
    session.collectSuggestionUsage(&job);
    session.resume_lease.?.expected = null; // Simulate a stale CAS baseline.
    session.pollSuggestions();
    try std.testing.expectEqual(error.ResumeConflict, session.checkpointError().?);
    session.resume_lease.?.expected = expected;
    job.usage = .{ .output_tokens = 3 };
    session.collectSuggestionUsage(&job);
    session.pollSuggestions();
    try std.testing.expectEqual(error.ResumeConflict, session.checkpointError().?);
    try std.testing.expectEqual(expected, session.resume_lease.?.expected);
    session.clearCheckpointFailure();
    session.read_only = true;
    job.usage = .{ .output_tokens = 2 };
    session.collectSuggestionUsage(&job);
    session.pollSuggestions();
    try std.testing.expect(session.checkpointError() == null);
    try std.testing.expectEqual(expected, session.resume_lease.?.expected);
    try std.testing.expectEqual(@as(u64, 11), session.usageTotals().total);
}

test "session title fallback and resume follow successful checkpoints" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    var id: ids.Id = undefined;
    {
        var session = try fixture.open(.{});
        defer session.deinit();
        try session.connection().configure("fake-title-test");
        const app = session.app.?;
        try app.runtime.history.append(app.runtime.arena.allocator(), .{ .role = .context, .blocks = &.{.{ .text = "environment is not a title" }} });
        try app.runtime.history.append(app.runtime.arena.allocator(), .{ .role = .user, .origin = .review_instruction, .blocks = &.{.{ .text = "internal review template is not a title" }} });
        try app.runtime.history.append(app.runtime.arena.allocator(), .{ .role = .assistant, .blocks = &.{.{ .text = "review findings" }} });
        try session.persistCheckpointInner(false);
        try std.testing.expectEqualStrings("", session.saved_title.text());
        try app.runtime.history.append(app.runtime.arena.allocator(), .{ .role = .user, .blocks = &.{ .{ .text = "  \n " }, .{ .text = "  首条\n问题 " } } });
        try app.runtime.history.append(app.runtime.arena.allocator(), .{ .role = .assistant, .blocks = &.{.{ .tool_call = .{ .id = "old-title-tool", .name = "write_file", .arguments = "{\"path\":\"must-not-run.txt\",\"content\":\"no\"}" } }} });
        try app.runtime.history.append(app.runtime.arena.allocator(), .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "old-title-tool", .text = "old result" } }} });
        try session.persistCheckpointInner(false);
        try std.testing.expectEqualStrings("首条 问题", session.saved_title.text());
        try std.testing.expect(try session.saveOnExit());
        id = session.session_id;
    }
    {
        var restored = try fixture.open(.{ .resume_session = id });
        defer restored.deinit();
        try std.testing.expectEqualStrings("首条 问题", restored.saved_title.text());
        try restored.connection().configure("fake-title-resume");
        try std.testing.expectError(error.FileNotFound, fixture.tmp.dir.statFile(std.testing.io, "must-not-run.txt", .{}));
    }
    var buffer: [100]u8 = undefined;
    const path = try std.fmt.bufPrint(&buffer, ".thin/sessions/{s}.title", .{id});
    try fixture.tmp.dir.deleteFile(std.testing.io, path);
    {
        var root = try fs.Root.open(std.testing.allocator, std.testing.io, fixture.home);
        defer root.deinit();
        var writer = try resume_store.Lease.open(&root, id, true);
        defer writer.deinit();
        var viewer = try fixture.open(.{ .resume_session = id });
        defer viewer.deinit();
        try std.testing.expect(viewer.read_only);
        try std.testing.expectError(error.FileNotFound, fixture.tmp.dir.statFile(std.testing.io, path, .{}));
    }
    var repaired = try fixture.open(.{ .resume_session = id });
    defer repaired.deinit();
    try std.testing.expectEqualStrings("首条 问题", repaired.saved_title.text());
    try std.testing.expectEqualStrings("首条 问题", repaired.resume_lease.?.getTitle(&repaired.project_root).text());
}
test "automatic title and picker skip configured keys before and after a cold restore" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    var id: ids.Id = undefined;
    {
        var session = try fixture.open(.{});
        defer session.deinit();
        try session.connection().configure("fixture-title-key");
        const app = session.app.?;
        try app.runtime.history.append(app.runtime.arena.allocator(), .{ .role = .user, .blocks = &.{.{ .text = "do not copy fixture-title-key" }} });
        try session.persistCheckpointInner(true);
        try std.testing.expectEqualStrings("", session.saved_title.text());
        id = session.session_id;
    }
    var restored = try fixture.open(.{ .resume_session = id });
    defer restored.deinit();
    try std.testing.expectEqualStrings("", restored.saved_title.text());
    var rows = [_]resume_store.Summary{.{ .id = id, .modified_ms = 0 }};
    try resume_store.fillPickerTitles(std.testing.allocator, std.testing.io, fixture.home, &rows, restored.environ);
    try std.testing.expectEqualStrings("", rows[0].title.text());
}
test "title repair keeps a manual name published after the initial read" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    var session = try fixture.open(.{});
    defer session.deinit();
    try session.connection().configure("fake-title-test");
    const app = session.app.?;
    try app.runtime.history.append(app.runtime.arena.allocator(), .{ .role = .user, .blocks = &.{.{ .text = "Authorization: Bearer example" }} });
    try session.persistCheckpointInner(false);
    try std.testing.expectEqualStrings("", session.saved_title.text());
    try session.resume_lease.?.saveTitle(&session.project_root, session_metadata.Title.fromText("manual"));
    try app.runtime.history.append(app.runtime.arena.allocator(), .{ .role = .user, .blocks = &.{.{ .text = "suitable fallback" }} });
    try session.persistCheckpointInner(false);
    try std.testing.expectEqualStrings("manual", session.saved_title.text());
    try std.testing.expectEqualStrings("manual", session.resume_lease.?.getTitle(&session.project_root).text());
    try std.testing.expect(session.titleError() == null);
}
test "title is not created without conversation or a checkpoint" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    var session = try fixture.open(.{});
    defer session.deinit();
    try session.connection().configure("fake-title-empty");
    session.publishCheckpoint();
    try std.testing.expect(!try session.saveOnExit());
    try std.testing.expect(session.resume_lease == null);
    var buffer: [100]u8 = undefined;
    const path = try std.fmt.bufPrint(&buffer, ".thin/sessions/{s}.title", .{session.session_id});
    try std.testing.expectError(error.FileNotFound, fixture.tmp.dir.statFile(std.testing.io, path, .{}));
}
test "title write failure preserves checkpoint and surfaces recording warning" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    var id: ids.Id = undefined;
    {
        var session = try fixture.open(.{});
        defer session.deinit();
        try session.connection().configure("fake-title-failure");
        try seedSessionTestHistory(&session);
        try session.ensureWritableLease();
        id = session.session_id;
        var buffer: [100]u8 = undefined;
        const path = try std.fmt.bufPrint(&buffer, ".thin/sessions/{s}.title", .{id});
        try fixture.tmp.dir.createDir(std.testing.io, path, .default_dir);
        try session.persistCheckpointInner(false);
        const state = session.connection().current();
        try std.testing.expect(state.log_error == null and state.checkpoint_error == null);
        try std.testing.expectEqual(session.titleError().?, state.title_error.?);
        try expectSessionTestHistory(&session);
        try std.testing.expect(try session.saveOnExit());
    }
    var restored = try fixture.open(.{ .resume_session = id });
    defer restored.deinit();
    try expectSessionTestHistory(&restored);
}
test "failed checkpoint does not create a title" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    var session = try fixture.open(.{});
    defer session.deinit();
    try session.connection().configure("fake-title-checkpoint-failure");
    try seedSessionTestHistory(&session);
    try session.ensureWritableLease();
    var checkpoint_buffer: [100]u8 = undefined;
    const checkpoint_path = try std.fmt.bufPrint(&checkpoint_buffer, ".thin/sessions/{s}.session", .{session.session_id});
    try fixture.tmp.dir.createDir(std.testing.io, checkpoint_path, .default_dir);
    session.publishCheckpoint();
    try std.testing.expect(session.checkpointError() != null);
    var title_buffer: [100]u8 = undefined;
    const title_path = try std.fmt.bufPrint(&title_buffer, ".thin/sessions/{s}.title", .{session.session_id});
    try std.testing.expectError(error.FileNotFound, fixture.tmp.dir.statFile(std.testing.io, title_path, .{}));
}
test "checkpoint persistence ignores machine-only context but retains prior conversation" {
    const Message = @import("../core/protocol.zig").Message;
    const summary_marker = @import("../core/context.zig").summary_marker;
    const cases = [_]struct { messages: []const Message, persists: bool }{
        .{ .messages = &.{.{ .role = .context, .blocks = &.{.{ .text = "machine prefix" }} }}, .persists = false },
        .{ .messages = &.{.{ .role = .context, .origin = .summary, .blocks = &.{.{ .text = summary_marker ++ "prior conversation" }} }}, .persists = true },
        .{ .messages = &.{.{ .role = .user, .blocks = &.{.{ .text = "prior question" }} }}, .persists = true },
        .{ .messages = &.{.{ .role = .assistant, .blocks = &.{.{ .text = "prior answer" }} }}, .persists = true },
    };
    for (cases) |case| {
        var fixture = try SessionTestFixture.init();
        defer fixture.deinit();
        var session = try fixture.open(.{});
        defer session.deinit();
        try session.connection().configure("fake-checkpoint-test");
        const app = session.app.?;
        try app.runtime.restoreCheckpoint(.{
            .system = "saved system",
            .selector = app.runtime.selector,
            .estimator = .{},
            .last_context_tokens = null,
            .permission_id = 0,
            .messages = case.messages,
        });
        try session.persistCheckpointInner(false);
        var path_buffer: [100]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, ".thin/sessions/{s}.session", .{session.session_id});
        if (case.persists) {
            _ = try fixture.tmp.dir.statFile(std.testing.io, path, .{});
        } else {
            try std.testing.expect(session.resume_lease == null);
            try std.testing.expectError(error.FileNotFound, fixture.tmp.dir.statFile(std.testing.io, path, .{}));
        }
        try std.testing.expectEqual(case.persists, try session.saveOnExit());
        if (!case.persists) try std.testing.expectError(error.FileNotFound, fixture.tmp.dir.statFile(std.testing.io, path, .{}));
    }
}
test "session observer allocates only checkpoint spans for commit and finish" {
    for ([_]bool{ false, true }) |fail_checkpoint| {
        var fixture = try SessionTestFixture.init();
        defer fixture.deinit();
        var session = try fixture.open(.{});
        defer session.deinit();
        try session.connection().configure("fake-observer-spans");
        const app = session.app.?;
        try app.runtime.restoreCheckpoint(.{
            .system = "saved system",
            .selector = app.runtime.selector,
            .estimator = .{},
            .last_context_tokens = null,
            .permission_id = 0,
            .messages = &.{.{ .role = .user, .blocks = &.{.{ .text = "question" }} }},
        });
        session.installObserver();
        try std.testing.expect(app.runtime.observer.context == @as(*anyopaque, &session));
        try session.ensureWritableLease();
        var path_buffer: [100]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, ".thin/sessions/{s}.session", .{session.session_id});
        if (fail_checkpoint) try fixture.tmp.dir.createDir(std.testing.io, path, .default_dir);

        app.runtime.observer.notify(.{ .submitted = "question" });
        app.journal.flush();
        try std.testing.expectEqual(null, app.journal.failure());
        try std.testing.expect(app.journal.diagnostic_ready.load(.acquire));
        const observations = [_]r.Observation{
            .{ .event = .{ .assistant_committed = &.{.{ .text = "answer" }} } },
            .{ .event = .{ .finished = .{ .status = .success } } },
        };
        for (observations) |observation| {
            // IDs are allocated before the lossy diagnostic enqueue.
            const before = app.journal.diagnostic_span.load(.monotonic);
            app.runtime.observer.notify(observation);
            try std.testing.expectEqual(before + 1, app.journal.diagnostic_span.load(.monotonic));
            try std.testing.expectEqual(fail_checkpoint, session.checkpointError() != null);
            if (fail_checkpoint) {
                try std.testing.expectEqual(session.checkpointError().?, session.connection().current().checkpoint_error.?);
            } else {
                _ = try fixture.tmp.dir.statFile(std.testing.io, path, .{});
            }
        }
    }
}
test "stream delta observations do not allocate diagnostic spans" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    var session = try fixture.open(.{});
    defer session.deinit();
    try session.connection().configure("fake-archive-original");
    session.installObserver();
    const app = session.app.?;
    app.runtime.observer.notify(.{ .submitted = "test" });
    app.journal.flush();
    const before = app.journal.diagnostic_span;
    for (0..512) |_| {
        app.runtime.observer.notify(.{ .event = .{ .text = "delta" } });
        app.runtime.observer.notify(.{ .event = .{ .reasoning = "delta" } });
    }
    try std.testing.expectEqual(before, app.journal.diagnostic_span);
    try std.testing.expectEqual(@as(usize, 0), app.journal.diagnostic_outstanding);
    try std.testing.expectEqual(null, app.journal.failure());
}
test "empty HOME hides placeholder selection but retains initialized defaults" {
    const a = std.testing.allocator;
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const home = sandbox.path();
    var session = try Session.initWithOptions(a, std.testing.io, &sandbox.env, home, .{}, .{});
    defer session.deinit();
    try std.testing.expect(session.app == null);
    try std.testing.expect(session.loaded_checkpoint == null);
    const state = session.connection().current();
    try std.testing.expectEqualStrings("", state.model);
    try std.testing.expect(state.selection_name == null);
    try std.testing.expect(state.initial_context == null);
    try std.testing.expectEqual(@as(u32, 0), state.context_limit);
    try std.testing.expectEqual(@as(usize, 0), state.model_providers.len);
    try std.testing.expectEqualStrings("deepseek-flash", session.pending.?.value.model.name);
    const disk = try session.store.loadExisting();
    defer disk.deinit();
    try std.testing.expectEqualStrings("deepseek/deepseek-flash", disk.value.registry.?.default);
    try std.testing.expectEqualStrings("deepseek-flash", disk.value.model.name);
}
test "provider menu preserves local credential aliases and actual endpoint identity" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    try writeSessionTestConfig(fixture.tmp.dir,
        \\{"llm":{"default":"pending/saved","providers":{"pending":{"base_url":"https://pending.invalid/v1","models":{"saved":{"protocol":"chat","context_tokens":65536}}},"proxy-alias":{"base_url":"https://proxy.invalid/v1","kind":"deepseek","api_key":"fake-proxy"},"official-one":{"base_url":"https://api.deepseek.com","kind":"deepseek","api_key":"fake-official"},"official-two":{"base_url":"https://api.deepseek.com","kind":"deepseek","api_key_env":"MENU_KEY"},"empty-env":{"base_url":"https://api.deepseek.com","kind":"deepseek","api_key_env":"EMPTY_MENU_KEY"},"missing-env":{"base_url":"https://api.deepseek.com","kind":"deepseek","api_key_env":"MISSING_MENU_KEY"}}}}
    );
    try fixture.env.put("MENU_KEY", "fake-env");
    try fixture.env.put("EMPTY_MENU_KEY", "");
    var session = try fixture.open(.{});
    defer session.deinit();
    const state = session.connection().current();
    const providers = state.model_providers;
    try std.testing.expectEqual(@as(usize, 3), providers.len);
    var seen: u8 = 0;
    for (providers) |provider| {
        if (std.mem.eql(u8, provider.name, "proxy-alias")) {
            seen |= 1;
            try std.testing.expect(provider.allow_custom);
        } else if (std.mem.eql(u8, provider.name, "official-one")) {
            seen |= 2;
            try std.testing.expect(!provider.allow_custom);
        } else if (std.mem.eql(u8, provider.name, "official-two")) {
            seen |= 4;
            try std.testing.expect(!provider.allow_custom);
        } else return error.UnexpectedProvider;
    }
    try std.testing.expectEqual(@as(u8, 7), seen);
    // Fresh publication reflects local environment changes without rebuilding
    // model candidates or treating a kind hint as official identity.
    try fixture.env.put("MENU_KEY", "");
    try std.testing.expectEqual(@as(usize, 2), session.connection().current().model_providers.len);
    try std.testing.expectEqual(metadata.bit(.deepseek), session.configuredMask(session.global_config.?.value));
    const proxy = session.global_config.?.value.registry.?.find("proxy-alias").?;
    try std.testing.expect(session.hasLocalCredential(proxy.connection));
    var empty_literal = proxy.connection;
    empty_literal.api_key = "";
    try std.testing.expect(!session.hasLocalCredential(empty_literal));
}

test "terminal features rename persists only the title and rejects unsafe text" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    var id: ids.Id = undefined;
    {
        var session = try fixture.open(.{});
        defer session.deinit();
        try session.connection().configure("fake-title-test");
        try std.testing.expectError(error.ResumeNotFound, session.rename("unsaved"));
        const app = session.app.?;
        try app.runtime.history.append(app.runtime.arena.allocator(), .{ .role = .user, .blocks = &.{.{ .text = "seed" }} });
        try session.persistCheckpointInner(false);
        try session.rename(" 中文  标题 ");
        try fixture.env.put("SESSION_TEST_KEY", "fake-unselected-key");
        for ([_][]const u8{ " ", "x\r\ny", "bad\x1b[31m", "bad\u{200f}title", &@as([65]u8, @splat('a')), "fake-title-test", "private fake-unselected-key" }) |bad| {
            try std.testing.expectError(error.InvalidTitle, session.rename(bad));
        }
        try std.testing.expectEqualStrings("中文 标题", session.saved_title.text());
        try std.testing.expect(try session.saveOnExit());
        id = session.session_id;
    }
    var restored = try fixture.open(.{ .resume_session = id });
    defer restored.deinit();
    try std.testing.expectEqualStrings("中文 标题", restored.saved_title.text());
}
