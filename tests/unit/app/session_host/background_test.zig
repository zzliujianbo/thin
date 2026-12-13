test "background completion reaches watch while foreground request remains gated" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const home = sandbox.path();
    try sandbox.env.put("PATH", "/usr/bin:/bin");
    var fake: ThinkingTaskFixture = .{ .io = io };
    const host = try SessionHost.init(a, io, &sandbox.env, .{ .project = home, .id = try ids.generate(io), .owner = .daemon });
    defer host.deinit();
    defer host.cancel.cancel();
    try host.connection.configureProvider(.deepseek, "fixture-bg-key");
    const app = host.session.app.?;
    app.config.value.model.reasoning = .{ .map = .{ .low = "low" } };
    app.config.value.model.reasoning_effort = "low";
    app.runtime.model = .{ .context = &fake, .call_fn = ThinkingTaskFixture.call };
    host.controller = .{ .epoch = 1, .connection = 7 };
    const receipt = try app.background.start(a, .{ .command = "exec sleep 60 # fixture-bg-key", .startup_timeout_ms = 2000, .term_grace_ms = 100, .cleanup_timeout_ms = 2000 }, &host.cancel);
    defer a.free(receipt.text);
    const request = try host.startTask(.prompt, "wait here");
    try waitThinkingFlag(host, &fake.entered, true);
    host.pump(0); // Drain all pre-request events. The model emits nothing more until cancellation.
    const active = host.watchStamp();
    try std.testing.expectEqual(request, active.task);
    const jobs = host.session.backgroundView();
    try std.testing.expectEqual(@as(usize, 1), jobs.active_count);
    const job = jobs.latest.?;
    try std.testing.expectEqualStrings("[command hidden]", job.command.slice());
    // Leave one delta unread after the first full page. No ACK or later
    // snapshot is needed to observe the independent change in activity.
    for (0..protocol.max_events + 1) |_| host.observe(.{ .text = "before" }, false, true);
    const first = (try host.watchEvents(a, 1, 1, active.sequence)).?;
    defer a.free(first.frame);
    const framed = (try host.buildWatchPage(a, 1, 1, active.sequence, null, .wire)).?;
    defer a.free(framed.frame);
    try std.testing.expectEqual(first.through, framed.through);
    try std.testing.expectEqualStrings(first.frame, framed.frame[@backingInt(protocol.Framing.wire)..]);
    try std.testing.expectEqual(active.sequence + protocol.max_events, first.through);
    try std.testing.expectEqualDeep(active.background, first.background);
    const first_doc = try parseJson(a, first.frame);
    defer first_doc.deinit();
    const rows = first_doc.value.object.get("background").?.object.get("rows").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqualDeep(job, try protocol.decodeJob(rows[0]));
    try host.watchOffered(1, first.through);
    const stopped = try app.background.control(a, .{ .action = .stop, .id = job.id.slice() }, &host.cancel);
    defer a.free(stopped.text);
    try std.testing.expect(!stopped.is_error and !stopped.cleanup_failed);

    // The count drops without any owner pump, admission, or display ACK.
    var done = host.watchStamp();
    try std.testing.expectEqual(first.through + 1, done.sequence);
    try std.testing.expectEqual(active.revision, done.revision);
    try std.testing.expect(!active.eql(done));
    try std.testing.expect(done.background.latest_id == null);
    try std.testing.expectEqualDeep(job.id, active.background.latest_id.?); // Old token never borrowed rows.
    const snapshot_frame = try host.watchSnapshot(a, 1, 1, &done);
    defer a.free(snapshot_frame);
    const snapshot_doc = try parseJson(a, snapshot_frame);
    defer snapshot_doc.deinit();
    const snapshot = snapshot_doc.value.object.get("snapshot").?.object;
    try std.testing.expect(snapshot.get("busy").?.bool);
    try std.testing.expectEqual(@as(i64, 0), snapshot.get("background").?.object.get("active_count").?.integer);

    host.pump(0);
    for (0..protocol.max_events * 2) |_| host.observe(.{ .text = "after" }, false, true);
    const page = (try host.watchEventsSince(a, 1, 1, first.through, first.background)) orelse return error.ExpectedBusyCompletion;
    defer a.free(page.frame);
    try std.testing.expectEqual(first.through + protocol.max_events, page.through);
    try std.testing.expect(page.through < host.next_seq - 1);
    const doc = try parseJson(a, page.frame);
    defer doc.deinit();
    const events = doc.value.object.get("events").?.array.items;
    try std.testing.expectEqual(@as(usize, protocol.max_events), events.len);
    try std.testing.expectEqual(@as(i64, 0), doc.value.object.get("background").?.object.get("active_count").?.integer);
    try std.testing.expect(doc.value.object.get("snapshot") == null);
    const unchanged = (try host.watchEventsSince(a, 1, 1, page.through, page.background)).?;
    defer a.free(unchanged.frame);
    const same_doc = try parseJson(a, unchanged.frame);
    defer same_doc.deinit();
    try std.testing.expect(same_doc.value.object.get("background").? == .null);
    for (events, first.through + 1..) |event, position| try std.testing.expectEqual(@as(i64, @intCast(position)), event.object.get("seq").?.integer);
    var decoded = try protocol.decodeEventValue(a, events[1]);
    defer decoded.deinit();
    try std.testing.expect(decoded.event == .background_completed);
    const terminal = decoded.event.background_completed;
    try std.testing.expectEqualDeep(job.id, terminal.id);
    try std.testing.expectEqualStrings("[command hidden]", terminal.command.slice());
    try std.testing.expectEqual(.canceled, terminal.result);
    try std.testing.expect(app.peekBackgroundCompletion() == null);
    try std.testing.expect(host.task.?.id == request and !host.task.?.job.done.load(.acquire));
    try host.watchOffered(1, page.through);
    try std.testing.expectEqual(@as(u64, 0), host.events.reclaimed_through);
    _ = try host.watchAcknowledge(1, page.through);
    host.pump(0);
    const tail = (try host.watchEvents(a, 1, 1, page.through)).?;
    defer a.free(tail.frame);
    try std.testing.expectEqual(page.through + protocol.max_events, tail.through);
    try std.testing.expect(std.mem.indexOf(u8, tail.frame, "background_completed") == null);
    const last = (try host.watchEvents(a, 1, 1, tail.through)).?;
    defer a.free(last.frame);
    try std.testing.expectEqual(tail.through + 2, last.through);
    try std.testing.expect(std.mem.indexOf(u8, last.frame, "background_completed") == null);
    try std.testing.expect((try host.watchEvents(a, 1, 1, last.through)) == null);
}

test "background completion retains exact id across backpressure and acknowledgement" {
    const a = std.testing.allocator;
    var fixture_host: TestHost = .{};
    const host = try fixture_host.open(.foreground);
    defer fixture_host.deinit();
    host.controller = .{ .epoch = 1, .connection = 7 };
    var source: BackgroundFixture = .{
        .first = .{ .id = background_status.Id.from("first"), .command = background_status.Command.from("one"), .result = .failed, .duration_ms = 42, .failure = .exit, .exit_code = 2 },
        .second = .{ .id = background_status.Id.from("second"), .command = background_status.Command.from("two"), .result = .success, .duration_ms = 1 },
    };
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    host.allocator = failing.allocator();
    const allocation = host.admitBackgroundCompletion(&source);
    host.allocator = a;
    try std.testing.expectEqual(SessionHost.Admission.unavailable, allocation);
    try std.testing.expect(source.taken == null and source.first_pending and source.second_pending);
    try std.testing.expectEqual(@as(u64, 1), host.next_seq);
    var ring_failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    host.events.allocator = ring_failing.allocator();
    const ring_allocation = host.admitBackgroundCompletion(&source);
    host.events.allocator = a;
    try std.testing.expectEqual(SessionHost.Admission.unavailable, ring_allocation);
    try std.testing.expect(source.taken == null and source.first_pending and source.second_pending);
    try std.testing.expectEqual(@as(u64, 1), host.next_seq);
    source.switch_on_peek = true;
    try std.testing.expectEqual(SessionHost.Admission.admitted, host.admitBackgroundCompletion(&source));
    const taken = source.taken.?;
    try std.testing.expectEqualStrings("first", taken.slice());
    try std.testing.expect(source.head_at_take_was_second);
    try std.testing.expect(!source.first_pending and source.second_pending);
    try std.testing.expectEqualStrings("second", source.peekBackgroundCompletion().?.id.slice());
    try std.testing.expect(!SessionHost.canonicalForHistory(.{ .background_completed = source.first }));
    try std.testing.expectEqual(@as(usize, 0), host.history.items.items.len);
    const page = (try host.watchEvents(a, 1, 1, 0)).?;
    defer a.free(page.frame);
    try std.testing.expect(std.mem.indexOf(u8, page.frame, "\"background_completed\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, page.frame, "\"command\":\"one\"") != null);
    try host.watchOffered(1, page.through);
    try std.testing.expectError(error.StaleControl, host.watchAcknowledge(2, page.through));
    _ = try host.watchAcknowledge(1, page.through);
    try std.testing.expectEqual(@as(usize, 0), host.events.items.items.len);
    try std.testing.expectEqual(SessionHost.Admission.admitted, host.admitBackgroundCompletion(&source));
    try std.testing.expectEqualStrings("second", source.taken.?.slice());
    try std.testing.expect(!source.second_pending);
    const second_page = (try host.watchEvents(a, 1, 1, page.through)).?;
    defer a.free(second_page.frame);
    try std.testing.expect(std.mem.indexOf(u8, second_page.frame, "\"command\":\"two\"") != null);
}
test "idle refresh publishes restored context after login without requests" {
    const Spy = struct {
        calls: usize = 0,
        fn call(raw: *anyopaque, _: std.mem.Allocator, _: p.Request, _: p.ModelSink) !p.Outcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            return error.UnexpectedModelCall;
        }
        fn expectSnapshot(host: *SessionHost, expected: r.ContextSnapshot) !void {
            const a = std.testing.allocator;
            const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":9,\"op\":\"snapshot\"}", 7);
            defer a.free(frame);
            var doc = try parseJson(a, frame);
            defer doc.deinit();
            try std.testing.expect(doc.value.object.get("ok").?.bool);
            const snapshot = doc.value.object.get("snapshot").?.object;
            try std.testing.expect(!snapshot.get("busy").?.bool);
            const context = snapshot.get("ctx").?.object;
            try std.testing.expectEqual(@as(i64, @intCast(expected.tokens)), context.get("tokens").?.integer);
            try std.testing.expectEqual(@as(i64, @intCast(expected.limit)), context.get("limit").?.integer);
            try std.testing.expectEqual(expected.known, context.get("known").?.bool);
        }
    };
    const a = std.testing.allocator;
    const io = std.testing.io;
    for ([_]?u64{ 77, 0, null }) |reported| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path: [4096]u8 = undefined;
        const home = path[0..try tmp.dir.realPath(io, &path)];
        var env = std.process.Environ.Map.init(a);
        defer env.deinit();
        try env.put("HOME", home);
        try env.put("CONTEXT_FIXTURE_KEY", "fake-source-key");
        try tmp.dir.createDir(io, ".thin", .default_dir);
        try tmp.dir.writeFile(io, .{ .sub_path = ".thin/config.json", .data =
            \\{"llm":{"default":"archive/saved","providers":{"archive":{"base_url":"https://archive.invalid/v1","api_key_env":"CONTEXT_FIXTURE_KEY","models":{"saved":{"protocol":"chat","context_tokens":131072}}}}}}
        });
        const id = try ids.generate(io);
        {
            var source = try Session.initWithOptions(a, io, &env, home, .{}, .{ .session_id = id });
            defer source.deinit();
            const app = source.app.?;
            try app.runtime.restoreCheckpoint(.{
                .system = "archived system",
                .selector = app.runtime.selector,
                .estimator = .{},
                .last_context_tokens = reported,
                .permission_id = 19,
                .messages = &.{
                    .{ .role = .user, .blocks = &.{.{ .text = "saved question" }} },
                    .{ .role = .assistant, .blocks = &.{.{ .tool_call = .{ .id = "old-tool", .name = "write_file", .arguments = "{\"path\":\"must-not-run.txt\",\"content\":\"no\"}" } }} },
                    .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "old-tool", .text = "old result" } }} },
                    .{ .role = .assistant, .blocks = &.{.{ .text = "saved answer" }} },
                },
            });
            try std.testing.expect(try source.saveOnExit());
        }
        try env.put("CONTEXT_FIXTURE_KEY", "");
        const host = try SessionHost.init(a, io, &env, .{ .project = home, .id = id, .@"resume" = id, .owner = .foreground });
        defer host.deinit();
        try std.testing.expect(host.session.app == null and host.session.loaded_checkpoint != null);
        try std.testing.expectError(error.Unavailable, host.startTask(.prompt, "not sent"));
        const attached = try dispatchJson(host, a, "{\"v\":20,\"id\":1,\"op\":\"attach\",\"write\":true}", 7);
        defer a.free(attached);
        try std.testing.expect(std.mem.indexOf(u8, attached, "\"epoch\":1") != null);
        const recalled_frame = try dispatchJson(host, a, "{\"v\":20,\"id\":3,\"op\":\"snapshot\"}", 7);
        defer a.free(recalled_frame);
        var recalled_doc = try parseJson(a, recalled_frame);
        defer recalled_doc.deinit();
        const recalled = recalled_doc.value.object.get("snapshot").?.object.get("input_history").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), recalled.len);
        try std.testing.expectEqualStrings("saved question", recalled[0].string);
        const expected = r.ContextSnapshot{ .tokens = reported orelse 0, .limit = 131072, .known = reported != null };
        try Spy.expectSnapshot(host, expected);
        const history_count = host.history.items.items.len;
        try std.testing.expect(history_count != 0);
        // Refresh without an App must republish the pending display projection.
        host.context = null;
        host.refreshConnection();
        try Spy.expectSnapshot(host, expected);
        // Simulate an older cached host value to prove login really refreshes it.
        host.context = .{ .tokens = 999, .limit = 1 };
        const login = try dispatchJson(host, a, "{\"v\":20,\"id\":2,\"op\":\"login\",\"epoch\":1,\"key\":\"fake-login-key\"}", 7);
        defer a.free(login);
        try std.testing.expect(std.mem.indexOf(u8, login, "\"ok\":true") != null);
        const app = host.session.app.?;
        try std.testing.expect(host.session.loaded_checkpoint == null);
        try Spy.expectSnapshot(host, expected);
        try std.testing.expectEqual(history_count, host.history.items.items.len);
        try std.testing.expectEqual(@as(usize, 4), app.runtime.messages().len);
        try std.testing.expectEqualStrings("saved answer", app.runtime.messages()[3].blocks[0].text);
        try std.testing.expectEqual(@as(u64, 0), app.runtime.permission_id);
        try std.testing.expect(!app.journal.started and app.client.last_request_finish == null and app.client.transport.pool == null);
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "must-not-run.txt", .{}));
        try std.testing.expectEqual(@as(u64, 0), host.task_seq);
        try std.testing.expect(host.task == null and host.session.metadata_job == null);

        var spy: Spy = .{};
        const original_model = app.runtime.model;
        defer app.runtime.model = original_model;
        app.runtime.model = .{ .context = &spy, .call_fn = Spy.call };
        // Model usage and the corresponding bridge event advance independently
        // of Session.initial_context, which remains the login-time value.
        app.runtime.last_context_tokens = 246;
        host.observe(.{ .context_snapshot = app.runtime.contextSnapshot() }, false, true);
        // The restored history also yields a next-request estimate.
        const live = host.session.initial_context.?;
        try std.testing.expectEqual(expected.tokens, live.tokens);
        try std.testing.expectEqual(expected.limit, live.limit);
        try std.testing.expectEqual(expected.known, live.known);
        try std.testing.expect(live.estimated > 0);
        const latest = r.ContextSnapshot{ .tokens = 246, .limit = 131072 };
        try Spy.expectSnapshot(host, latest);
        // Disabling an already-disabled image model is an unrelated settings
        // no-op: it does not update Session.initial_context itself.
        const setting = try dispatchJson(host, a, "{\"v\":20,\"id\":3,\"op\":\"image_model\",\"epoch\":1,\"off\":true}", 7);
        defer a.free(setting);
        try std.testing.expect(std.mem.indexOf(u8, setting, "\"ok\":true") != null);
        // The restored history also yields a next-request estimate.
        const refreshed = host.session.initial_context.?;
        try std.testing.expectEqual(expected.tokens, refreshed.tokens);
        try std.testing.expectEqual(expected.limit, refreshed.limit);
        try std.testing.expectEqual(expected.known, refreshed.known);
        try std.testing.expect(refreshed.estimated > 0);
        try Spy.expectSnapshot(host, latest);
        try std.testing.expectEqual(@as(usize, 0), spy.calls);
        try std.testing.expectEqual(@as(u64, 0), host.task_seq);
        try std.testing.expect(!app.journal.started and app.client.last_request_finish == null and app.client.transport.pool == null);
    }
}
test "connection refresh refuses an unjoined or busy runtime" {
    var fixture_host: TestHost = .{};
    const host = try fixture_host.open(.foreground);
    defer fixture_host.deinit();
    try host.connection.configureProvider(.deepseek, "fake-idle-guard-key");
    const app = host.session.app.?;
    app.runtime.last_context_tokens = 246;
    const sentinel = r.ContextSnapshot{ .tokens = 7, .limit = 1 };
    host.context = sentinel;
    {
        // No worker is launched: this only represents the unjoined interval,
        // including the period before Runtime.busy is set.
        host.task = .{ .job = undefined, .future = undefined, .id = 1, .kind = .prompt, .prompt = undefined };
        defer host.task = null;
        try std.testing.expectError(error.Busy, host.ensureIdle());
        host.refreshConnection();
        try std.testing.expectEqualDeep(sentinel, host.context.?);
    }
    {
        app.runtime.busy.store(true, .release);
        defer app.runtime.busy.store(false, .release);
        try std.testing.expectError(error.Busy, host.ensureIdle());
        host.refreshConnection();
        try std.testing.expectEqualDeep(sentinel, host.context.?);
    }
    host.refreshConnection();
    try std.testing.expectEqualDeep(app.runtime.contextSnapshot(), host.context.?);
}
test "metadata owner idle is independent of client wait field" {
    const a = std.testing.allocator;
    var fixture_host: TestHost = .{};
    const host = try fixture_host.open(.foreground);
    defer fixture_host.deinit();
    const attached = try dispatchJson(host, a, "{\"v\":20,\"id\":1,\"op\":\"attach\",\"write\":true}", 7);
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
    for ([_][]const u8{
        "{\"v\":20,\"id\":2,\"op\":\"poll_metadata\",\"wait\":false}",
        "{\"v\":20,\"id\":3,\"op\":\"poll_metadata\"}",
        "{\"v\":20,\"id\":4,\"op\":\"poll_metadata\",\"wait\":true}",
    }) |json| {
        const frame = try dispatchJson(host, a, json, 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"ok\":true") != null);
    }
    try std.testing.expectEqual(@as(usize, 3), spy.count);
    try std.testing.expectEqual([3]bool{ true, true, true }, spy.values);
}
