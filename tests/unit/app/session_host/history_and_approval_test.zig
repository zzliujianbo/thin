test "input recall preserves absolute path messages and excludes slash commands" {
    var fixture_host: TestHost = .{};
    const host = try fixture_host.open(.foreground);
    defer fixture_host.deinit();
    const message = "/Users/demo/Library/Containers/example.png 请检查";
    host.appendInputHistory("/cd /tmp/notes");
    host.appendInputHistory("\u{3000}/login example/value");
    host.appendInputHistory(message);
    try std.testing.expectEqual(@as(usize, 1), host.input_history.items.len);
    try std.testing.expectEqualStrings(message, host.input_history.items[0]);
}

test "confirming barrier is controller-bound and released with its view" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const project_len = try tmp.dir.realPath(io, &path_buffer);
    const project = path_buffer[0..project_len];

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", project);

    const id = try ids.generate(io);
    const host = try SessionHost.init(a, io, &env, .{ .project = project, .id = id, .owner = .foreground });
    defer host.deinit();

    const first = try dispatchJson(host, a, "{\"v\":21,\"id\":1,\"op\":\"attach\",\"write\":true}", 7);
    defer a.free(first);
    try std.testing.expect(std.mem.indexOf(u8, first, "\"epoch\":1") != null);
    const base_rev = host.inbox.snapshot().revision;

    // Pausing claims moves the real revision and the reply already carries it.
    const paused = try dispatchJson(host, a, "{\"v\":21,\"id\":2,\"op\":\"confirming\",\"epoch\":1,\"active\":true}", 7);
    defer a.free(paused);
    try std.testing.expect(std.mem.indexOf(u8, paused, "\"ok\":true") != null);
    try std.testing.expect(host.inbox.snapshot().confirming);
    const paused_rev = try snapshotRevision(a, paused);
    try std.testing.expect(paused_rev != base_rev);
    try std.testing.expectEqual(paused_rev, host.inbox.snapshot().revision);

    // A foreign socket and a stale epoch can neither read nor release it.
    const foreign = try dispatchJson(host, a, "{\"v\":21,\"id\":3,\"op\":\"confirming\",\"epoch\":1,\"active\":false}", 8);
    defer a.free(foreign);
    try std.testing.expect(std.mem.indexOf(u8, foreign, "stale_control") != null);
    const stale = try dispatchJson(host, a, "{\"v\":21,\"id\":4,\"op\":\"confirming\",\"epoch\":9,\"active\":false}", 7);
    defer a.free(stale);
    try std.testing.expect(std.mem.indexOf(u8, stale, "stale_control") != null);
    try std.testing.expect(host.inbox.snapshot().confirming);
    try std.testing.expectEqual(paused_rev, host.inbox.snapshot().revision);

    // A refused takeover leaves the owner's barrier alone.
    const refused = try dispatchJson(host, a, "{\"v\":21,\"id\":5,\"op\":\"attach\",\"write\":true}", 8);
    defer a.free(refused);
    try std.testing.expect(std.mem.indexOf(u8, refused, "busy") != null);
    try std.testing.expect(host.inbox.snapshot().confirming);

    // An explicit resume is real: the flag drops and the revision moves again.
    const resumed = try dispatchJson(host, a, "{\"v\":21,\"id\":6,\"op\":\"confirming\",\"epoch\":1,\"active\":false}", 7);
    defer a.free(resumed);
    try std.testing.expect(!host.inbox.snapshot().confirming);
    try std.testing.expect((try snapshotRevision(a, resumed)) != paused_rev);

    // A granted takeover retires the previous owner's barrier.
    const again = try dispatchJson(host, a, "{\"v\":21,\"id\":7,\"op\":\"confirming\",\"epoch\":1,\"active\":true}", 7);
    defer a.free(again);
    try std.testing.expect(host.inbox.snapshot().confirming);
    const takeover = try dispatchJson(host, a, "{\"v\":21,\"id\":8,\"op\":\"attach\",\"write\":true,\"takeover\":true}", 8);
    defer a.free(takeover);
    try std.testing.expect(std.mem.indexOf(u8, takeover, "\"epoch\":2") != null);
    try std.testing.expect(!host.inbox.snapshot().confirming);
    // The old socket's epoch is dead, so it cannot re-open the barrier.
    const old = try dispatchJson(host, a, "{\"v\":21,\"id\":9,\"op\":\"confirming\",\"epoch\":1,\"active\":true}", 7);
    defer a.free(old);
    try std.testing.expect(std.mem.indexOf(u8, old, "stale_control") != null);
    try std.testing.expect(!host.inbox.snapshot().confirming);

    // EOF releases the controlling socket only; a non-owner EOF changes nothing.
    const paused_new = try dispatchJson(host, a, "{\"v\":21,\"id\":10,\"op\":\"confirming\",\"epoch\":2,\"active\":true}", 8);
    defer a.free(paused_new);
    try std.testing.expect(host.inbox.snapshot().confirming);
    host.disconnected(7);
    try std.testing.expect(host.inbox.snapshot().confirming);
    host.disconnected(8);
    try std.testing.expect(!host.inbox.snapshot().confirming);

    // A stale detach does not release; the live epoch does.
    const third = try dispatchJson(host, a, "{\"v\":21,\"id\":11,\"op\":\"attach\",\"write\":true}", 9);
    defer a.free(third);
    try std.testing.expect(std.mem.indexOf(u8, third, "\"epoch\":3") != null);
    const paused_third = try dispatchJson(host, a, "{\"v\":21,\"id\":12,\"op\":\"confirming\",\"epoch\":3,\"active\":true}", 9);
    defer a.free(paused_third);
    const stale_detach = try dispatchJson(host, a, "{\"v\":21,\"id\":13,\"op\":\"detach\",\"epoch\":3}", 7);
    defer a.free(stale_detach);
    try std.testing.expect(host.inbox.snapshot().confirming);
    const detach = try dispatchJson(host, a, "{\"v\":21,\"id\":14,\"op\":\"detach\",\"epoch\":3}", 9);
    defer a.free(detach);
    try std.testing.expect(!host.inbox.snapshot().confirming);

    try host.shutdown();
}
test "batch parent duration survives a saved session and cold history projection" {
    const Fixture = struct {
        const args = "{\"commands\":[{\"command\":\"printf first\"},{\"command\":\"printf second\"}]}";
        const block: p.Block = .{ .tool_call = .{ .id = "batch-id", .name = "bash", .arguments = args } };
        calls: usize = 0,
        measured: ?u64 = null,

        fn call(raw: *anyopaque, _: std.mem.Allocator, _: p.Request, _: p.ModelSink) !p.Outcome {
            const f: *@This() = @ptrCast(@alignCast(raw));
            f.calls += 1;
            return switch (f.calls) {
                1 => .{ .success = .{ .message = .{ .role = .assistant, .blocks = &.{block} }, .finish = .tool_calls } },
                2 => .{ .success = .{ .message = .{ .role = .assistant, .blocks = &.{.{ .text = "done" }} }, .finish = .stop } },
                else => error.UnexpectedRequest,
            };
        }
        fn emit(raw: ?*anyopaque, event: r.Event, _: *const p.Cancellation) !void {
            const f: *@This() = @ptrCast(@alignCast(raw.?));
            if (event == .tool_result) {
                try std.testing.expect(!event.tool_result.result.is_error and f.measured == null);
                f.measured = event.tool_result.result.duration_ms orelse return error.MissingLiveTime;
            }
        }
    };
    const a = std.testing.allocator;
    const io = std.testing.io;
    for ([_]bool{ false, true }) |old| {
        var sandbox = try TempHome.init();
        defer sandbox.deinit();
        const home = sandbox.path();
        try sandbox.env.put("ARCHIVE_KEY", "offline-fixture");
        try sandbox.tmp.dir.createDir(io, ".thin", .default_dir);
        try sandbox.tmp.dir.writeFile(io, .{ .sub_path = ".thin/config.json", .data =
            \\{"llm":{"default":"archive/saved","providers":{"archive":{"base_url":"https://archive.invalid/v1","api_key_env":"ARCHIVE_KEY","models":{"saved":{"protocol":"chat","context_tokens":131072}}}}}}
        });
        const id = try ids.generate(io);
        var f: Fixture = .{};
        {
            var session = try Session.initWithOptions(a, io, &sandbox.env, home, .{ .context = &f, .emit_fn = Fixture.emit }, .{ .session_id = id });
            defer session.deinit();
            const rt = &session.app.?.runtime;
            if (old) {
                // Old result has real child timings but no measured parent field.
                try rt.restoreCheckpoint(.{ .system = "saved", .selector = rt.selector, .estimator = .{}, .last_context_tokens = null, .permission_id = 1, .messages = &.{
                    .{ .role = .user, .blocks = &.{.{ .text = "old batch" }} },
                    .{ .role = .assistant, .blocks = &.{Fixture.block} },
                    .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "batch-id", .text = "{\"commands\":[{\"index\":1,\"command\":\"printf first\",\"duration_ms\":17},{\"index\":2,\"command\":\"printf second\",\"duration_ms\":23}]}" } }} },
                } });
            } else {
                rt.model = .{ .context = &f, .call_fn = Fixture.call };
                var cancel: p.Cancellation = .{};
                try std.testing.expectEqual(r.Status.success, (try rt.run("run the batch", &cancel)).status);
                try std.testing.expect(f.calls == 2 and f.measured != null);
            }
            try std.testing.expect(try session.saveOnExit());
        }
        // No runtime or executor on cold open; history is seeded from the lease.
        try sandbox.env.put("ARCHIVE_KEY", "");
        const host = try SessionHost.init(a, io, &sandbox.env, .{ .project = home, .id = id, .@"resume" = id, .owner = .foreground });
        defer host.deinit();
        try std.testing.expect(host.session.app == null);
        const attached = try dispatchJson(host, a, "{\"v\":21,\"id\":10,\"op\":\"attach\"}", 1);
        defer a.free(attached);
        const baseline = try host.watchBaseline(a, 11, 1);
        defer a.free(baseline);
        try std.testing.expect(std.mem.find(u8, baseline, if (old) "old batch" else "run the batch") != null);
        const cursor = try host.watchResume(1, null);
        try std.testing.expectEqual(host.watchStamp().sequence, cursor);
        try std.testing.expect(try host.watchEvents(a, 12, 1, cursor) == null);
        const frame = try dispatchJson(host, a, "{\"v\":21,\"id\":1,\"op\":\"history\",\"limit\":8}", 1);
        defer a.free(frame);
        var doc = try parseJson(a, frame);
        defer doc.deinit();
        var rows: usize = 0;
        for (doc.value.object.get("entries").?.array.items) |entry| {
            if (!std.mem.eql(u8, entry.object.get("t").?.string, "tool_result")) continue;
            rows += 1;
            try std.testing.expect(std.mem.find(u8, entry.object.get("v").?.string, "duration_ms") != null);
            try std.testing.expect(entry.object.get("opts").? == .null);
            const ms = entry.object.get("ms").?;
            if (f.measured) |expected| try std.testing.expectEqual(@as(i64, @intCast(expected)), ms.integer) else try std.testing.expect(ms == .null);
        }
        try std.testing.expectEqual(@as(usize, 1), rows);
    }
}

test "seeded tool results replay as tool_result rows, not assistant text" {
    const a = std.testing.allocator;
    var fixture_host: TestHost = .{};
    const host = try fixture_host.open(.daemon);
    defer fixture_host.deinit();

    const messages = [_]p.Message{
        .{ .role = .context, .blocks = &.{.{ .text = "prefix" }} },
        .{ .role = .user, .origin = .review_instruction, .blocks = &.{.{ .text = "question" }} },
        .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "orphan", .text = "private denial rationale", .denied = true, .is_error = true } }} },
        .{ .role = .assistant, .blocks = &.{ .{ .text = r.local_command_note }, .{ .tool_call = .{ .id = "local_command_8", .name = "read_file", .arguments = "{\"path\":\"src/main.zig\"}" } } } },
        .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "local_command_8", .text = "file body", .is_error = true, .progress = .{ .chinese = true, .commands = 4, .failed = 1 } } }} },
        .{ .role = .user, .blocks = &.{.{ .text = "question" }} }, // Same bytes submitted by the user remain visible.
        .{ .role = .user, .blocks = &.{.{ .text = "!printf hi" }} },
        .{ .role = .assistant, .origin = .local_command, .blocks = &.{
            .{ .text = "A different host explanation" },
            .{ .tool_call = .{ .id = "local_command_7", .name = "bash", .arguments = "{\"command\":\"printf hi\"}" } },
        } },
        .{ .role = .tool, .origin = .local_command, .blocks = &.{.{ .tool_result = .{ .call_id = "local_command_7", .text = "{\"stdout\":\"hi\"}" } }} },
    };
    const stats = [_]checkpoint.ToolStat{.{ .call_id = "local_command_8", .modified = 2, .added = 12, .removed = 3 }};
    host.seedHistory(&messages, &stats, &.{.{ .after_messages = 5, .status = .success, .files_edited = 0, .tool_calls = 1, .duration_ms = 321 }});

    const frame = try dispatchJson(host, a, "{\"v\":21,\"id\":31,\"op\":\"history\",\"limit\":8}", 1);
    defer a.free(frame);
    var parsed = try parseJson(a, frame);
    defer parsed.deinit();
    const entries = parsed.value.object.get("entries").?.array.items;
    try std.testing.expectEqual(@as(usize, 8), entries.len);
    try std.testing.expectEqualStrings("finished", entries[3].object.get("t").?.string);
    try std.testing.expectEqual(@as(i64, 321), entries[3].object.get("duration_ms").?.integer);
    try std.testing.expectEqualStrings("user", entries[4].object.get("t").?.string);
    try std.testing.expectEqualStrings("question", entries[4].object.get("v").?.string);
    var user_rows: usize = 0;
    var assistant_rows: usize = 0;
    var tool_rows: usize = 0;
    var saw_paired = false;
    var saw_orphan = false;
    var saw_local = false;
    for (entries) |entry| {
        const kind = entry.object.get("t").?.string;
        if (std.mem.eql(u8, kind, "user")) user_rows += 1;
        if (std.mem.eql(u8, kind, "assistant")) assistant_rows += 1;
        if (!std.mem.eql(u8, kind, "tool_result")) continue;
        tool_rows += 1;
        // A saved tool message must never become assistant text again.
        try std.testing.expect(entry.object.get("blocks") == null);
        const name = entry.object.get("name").?.string;
        if (std.mem.eql(u8, entry.object.get("v").?.string, "file body")) {
            try std.testing.expectEqualStrings("read_file", name);
            try std.testing.expect(entry.object.get("is_error").?.bool);
            // Keep the file statistics and omit the legacy stage summary.
            const opts = entry.object.get("opts").?.object;
            try std.testing.expect(!opts.contains("progress"));
            const changes = opts.get("changes").?.object;
            try std.testing.expectEqual(@as(i64, 12), changes.get("added").?.integer);
            try std.testing.expectEqual(@as(i64, 3), changes.get("removed").?.integer);
            try std.testing.expect(entry.object.get("local") == null);
            saw_paired = true;
        }
        if (std.mem.eql(u8, entry.object.get("v").?.string, "{\"stdout\":\"hi\"}")) {
            // A saved !command keeps its own row plus the local-output marker.
            try std.testing.expectEqualStrings("bash", name);
            try std.testing.expect(entry.object.get("local").?.bool);
            saw_local = true;
        }
        if (entry.object.get("denied")) |denied| {
            try std.testing.expect(denied.bool);
            try std.testing.expectEqualStrings("", entry.object.get("v").?.string);
            try std.testing.expect(std.mem.indexOf(u8, frame, "private denial rationale") == null);
            // A result without its call still replays; only the caption is lost.
            try std.testing.expectEqualStrings("", name);
            saw_orphan = true;
        }
    }
    // The !command wrapper is provenance, never a replayed assistant row.
    try std.testing.expect(std.mem.indexOf(u8, frame, "A different host explanation") == null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame, r.local_command_note));
    try std.testing.expectEqual(@as(usize, 2), user_rows);
    try std.testing.expectEqual(@as(usize, 2), assistant_rows);
    try std.testing.expectEqual(@as(usize, 3), tool_rows);
    try std.testing.expect(saw_paired and saw_orphan and saw_local);

    // Input recall is seeded from the same checkpoint rows even when display
    // history is later windowed or skipped.
    const snapshot_frame = try dispatchJson(host, a, "{\"v\":21,\"id\":32,\"op\":\"snapshot\"}", 1);
    defer a.free(snapshot_frame);
    var snapshot_doc = try parseJson(a, snapshot_frame);
    defer snapshot_doc.deinit();
    const recalled = snapshot_doc.value.object.get("snapshot").?.object.get("input_history").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), recalled.len);
    try std.testing.expectEqualStrings("question", recalled[0].string);
    try std.testing.expectEqualStrings("!printf hi", recalled[1].string);
}

test "restored file counts exclude non-starts and withhold ambiguous partial results" {
    var operations: SessionHost.ReplayedOperations = .{};
    operations.observe("read_file", .{ .call_id = "ok", .text = "ok" });
    operations.observe("write_file", .{ .call_id = "denied", .denied = true, .is_error = true, .text = "denied" });
    operations.observe("edit_file", .{ .call_id = "skip", .is_error = true, .text = p.ToolResult.steering_skip });
    try std.testing.expectEqual(1, operations.counts(1, true).reads);
    operations.observe("read_file", .{ .call_id = "invalid", .is_error = true, .text = "InvalidArguments" });
    try std.testing.expectEqual(1, operations.counts(1, false).reads);
    try std.testing.expectEqual(0, operations.counts(1, false).edits);
    try std.testing.expectEqual(0, operations.counts(1, true).reads);
    try std.testing.expectEqual(0, operations.counts(3, false).reads);
}

test "cold tool ordinals honor end-only statistics and hidden review starts without claiming earlier users" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const project = sandbox.path();
    const user: p.Message = .{ .role = .user, .blocks = &.{.{ .text = "visible" }} };
    const review: p.Message = .{ .role = .user, .origin = .review_instruction, .blocks = &.{.{ .text = "hidden" }} };
    const Pair = struct {
        fn call(comptime id: []const u8) p.Message {
            return .{ .role = .assistant, .blocks = &.{.{ .tool_call = .{ .id = id, .name = "read_file", .arguments = "{}" } }} };
        }
        fn result(comptime id: []const u8) p.Message {
            return .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = id, .text = "ok" } }} };
        }
    };
    const messages = [_]p.Message{
        user,   Pair.call("a"), Pair.result("a"), user,           Pair.call("b"),   Pair.result("b"),
        review, Pair.call("c"), Pair.result("c"), Pair.call("d"), Pair.result("d"),
    };
    // Both an end-only v5 row and a measured review leave the older ordinary
    // prefix unattributed. The known end still separates a userless /retry.
    const end_only = [_]checkpoint.TurnStat{.{ .after_messages = 9, .status = .failed, .files_edited = null, .tool_calls = 1, .duration_ms = 27 }};
    var measured = end_only;
    measured[0].before_messages = 6;
    var retry_only = end_only;
    retry_only[0].before_messages = 9; // No preceding statistic or new user, but an observed start.
    retry_only[0].after_messages = messages.len;
    var partial = measured;
    partial[0].tool_calls = 2; // Compaction retained just one of the two pairs.
    for ([_][]const checkpoint.TurnStat{ &measured, &end_only, &retry_only, &partial, &.{} }, [_]u32{ 1, 0, 1, 0, 0 }) |turns, reads| {
        const expected = [_]u64{ 1, 1, 1, if (turns.len == 0) 2 else 1 };
        const host = try SessionHost.init(a, io, &sandbox.env, .{ .project = project, .id = try ids.generate(io), .owner = .daemon });
        defer host.deinit();
        host.seedHistory(&messages, &.{}, turns);
        var tools: usize = 0;
        var users: usize = 0;
        var terminals: usize = 0;
        for (host.history.items.items) |entry| {
            var decoded = try protocol.decodeEvent(a, entry.json);
            defer decoded.deinit();
            switch (decoded.event) {
                .tool_result => {
                    try std.testing.expect(tools < expected.len);
                    try std.testing.expectEqual(expected[tools], decoded.tool_ordinal.?);
                    tools += 1;
                },
                .user_committed => |u| {
                    try std.testing.expectEqualStrings("visible", u.text);
                    try std.testing.expectEqual(@as(u64, 0), decoded.tool_ordinal.?);
                    users += 1;
                },
                .finished => |t| {
                    try std.testing.expect(t.archived_summary and t.status == .failed and t.files_edited == null);
                    try std.testing.expectEqual(turns[terminals].tool_calls, t.tool_calls);
                    try std.testing.expectEqual(reads, t.file_ops.reads);
                    try std.testing.expectEqual(0, t.file_ops.edits);
                    try std.testing.expectEqual(@as(u64, 27), t.duration_ms.?);
                    terminals += 1;
                },
                .assistant_committed => {},
                else => return error.UnexpectedEvent,
            }
        }
        try std.testing.expectEqual(expected.len, tools);
        try std.testing.expectEqual(@as(usize, 2), users);
        try std.testing.expectEqual(turns.len, terminals);
    }
}

test "v4 prefix keeps per-user ordinals after continuing with a measured steering turn and reopening v5" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    // Actual v4 payload: two complete ordinary turns, one measured bash batch.
    const user: p.Message = .{ .role = .user, .blocks = &.{.{ .text = "same words" }} };
    const reply: p.Message = .{ .role = .assistant, .blocks = &.{.{ .text = "done" }} };
    const prefix = [_]p.Message{
        user,
        .{ .role = .assistant, .blocks = &.{.{ .tool_call = .{ .id = "a", .name = "read_file", .arguments = "{}" } }} },
        .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "a", .text = "ok" } }} },
        reply,
        user,
        .{ .role = .assistant, .blocks = &.{.{ .tool_call = .{ .id = "b", .name = "bash", .arguments = "{\"commands\":[{\"command\":\"job\"}]}" } }} },
        .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "b", .batch_duration_ms = 7, .text = "{\"commands\":[{\"index\":1,\"command\":\"job\",\"exit_code\":0}]}" } }} },
        reply,
    };
    const v4 = try checkpoint.encode(a, .{ .messages = &prefix, .system = "system", .selector = .init(.chat), .estimator = .{}, .last_context_tokens = null, .permission_id = 0 });
    defer a.free(v4);
    try std.testing.expect(std.mem.find(u8, v4, "\"version\":4,") != null);
    const old = try checkpoint.decode(a, v4);
    defer old.deinit();
    var box: inbox_mod.Inbox = .{};
    defer box.deinit();
    const Fake = struct {
        box: *inbox_mod.Inbox,
        calls: usize = 0,

        fn call(raw: *anyopaque, _: std.mem.Allocator, _: p.Request, _: p.ModelSink) !p.Outcome {
            const f: *@This() = @ptrCast(@alignCast(raw));
            f.calls += 1;
            const blocks: []const p.Block = switch (f.calls) {
                1 => &.{.{ .tool_call = .{ .id = "c", .name = "read_file", .arguments = "{}" } }},
                2 => &.{.{ .tool_call = .{ .id = "d", .name = "read_file", .arguments = "{}" } }},
                3 => &.{.{ .text = "done" }},
                else => return error.UnexpectedRequest,
            };
            return .{ .success = .{ .finish = if (f.calls == 3) .stop else .tool_calls, .message = .{ .role = .assistant, .blocks = blocks } } };
        }
        fn prepare(raw: *anyopaque, _: std.mem.Allocator, tool: p.ToolCall) !r.Prepared {
            return .{ .payload = raw, .description = tool.id };
        }
        fn execute(raw: *anyopaque, _: std.mem.Allocator, prepared: r.Prepared, _: *const p.Cancellation) !r.Execution {
            const f: *@This() = @ptrCast(@alignCast(raw));
            if (std.mem.eql(u8, prepared.description, "c")) _ = try f.box.enqueueForRun(std.testing.allocator, .steering, "same words");
            return .{ .text = "ok" };
        }
    };
    var fake: Fake = .{ .box = &box };
    const config: cfg.Config = .{ .provider = .{ .base_url = "https://fixture.invalid/v1" }, .model = .{ .name = "fixture", .protocol = .chat, .context_tokens = 65536 } };
    var rt = try r.Runtime.init(a, io, &config, .{ .context = &fake, .call_fn = Fake.call }, .{ .context = &fake, .schemas = &.{}, .prepare_fn = Fake.prepare, .execute_fn = Fake.execute }, .{}, "");
    defer rt.deinit();
    try rt.restoreCheckpoint(old.value);
    rt.inbox = &box;
    var cancel: p.Cancellation = .{};
    try std.testing.expectEqual(r.Status.success, (try rt.run("same words", &cancel)).status);
    // Turn statistics require v5. Tool-only turns no longer add v7 stage metadata.
    const v5 = try checkpoint.encode(a, try rt.checkpoint());
    defer a.free(v5);
    try std.testing.expect(std.mem.find(u8, v5, "\"version\":5,") != null);
    const saved = try checkpoint.decode(a, v5);
    defer saved.deinit();
    try std.testing.expectEqual(@as(usize, 1), saved.value.turn_stats.len);
    try std.testing.expectEqual(@as(?usize, prefix.len), saved.value.turn_stats[0].before_messages);
    try std.testing.expectEqual(saved.value.messages.len, saved.value.turn_stats[0].after_messages);

    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const project = sandbox.path();
    for ([_]checkpoint.State{ old.value, saved.value }, [_][]const u64{ &.{ 1, 1 }, &.{ 1, 1, 1, 2 } }) |state, expected| {
        const host = try SessionHost.init(a, io, &sandbox.env, .{ .project = project, .id = try ids.generate(io), .owner = .daemon });
        defer host.deinit();
        host.seedHistory(state.messages, &.{}, state.turn_stats);
        var tools: usize = 0;
        var users: usize = 0;
        var completions: usize = 0;
        for (host.history.items.items) |entry| {
            var decoded = try protocol.decodeEvent(a, entry.json);
            defer decoded.deinit();
            switch (decoded.event) {
                .tool_result => {
                    try std.testing.expect(tools < expected.len);
                    try std.testing.expectEqual(expected[tools], decoded.tool_ordinal.?);
                    tools += 1;
                },
                .user_committed => {
                    // All four inputs have identical text. Only the last is steering.
                    try std.testing.expectEqual(@as(u64, @intFromBool(users == 3)), decoded.tool_ordinal.?);
                    users += 1;
                },
                .finished => |t| {
                    try std.testing.expect(t.archived_summary and t.status == .success and t.tool_calls == 2);
                    completions += 1;
                },
                else => {},
            }
        }
        try std.testing.expectEqual(expected.len, tools);
        try std.testing.expectEqual(expected.len, users);
        try std.testing.expectEqual(state.turn_stats.len, completions); // No fabricated v4 statistics.
    }
}

test "history reply is valid JSON with truncated outside the entries array" {
    const a = std.testing.allocator;
    var fixture_host: TestHost = .{};
    const host = try fixture_host.open(.daemon);
    defer fixture_host.deinit();

    // Startup canonical rows, exactly as a restored checkpoint publishes them.
    const messages = [_]p.Message{
        .{ .role = .context, .blocks = &.{.{ .text = "machine prefix must not be displayed" }} },
        .{ .role = .user, .blocks = &.{.{ .text = "first question" }} },
        .{ .role = .assistant, .blocks = &.{.{ .text = "first answer" }} },
    };
    host.seedHistory(&messages, &.{}, &.{});
    try std.testing.expect(host.history.items.items.len == 2);

    const frame = try dispatchJson(host, a, "{\"v\":21,\"id\":21,\"op\":\"history\",\"limit\":4}", 1);
    defer a.free(frame);
    var parsed = try parseJson(a, frame);
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expect(object.get("ok").?.bool);
    try std.testing.expect(object.get("truncated") != null);
    try std.testing.expectEqual(std.json.Value{ .bool = false }, object.get("truncated").?);
    const entries = object.get("entries").?.array.items;
    var saw_user = false;
    var saw_assistant = false;
    var saw_prefix = false;
    for (entries) |entry| {
        const kind = entry.object.get("t").?.string;
        if (std.mem.eql(u8, kind, "user")) {
            const value = entry.object.get("v").?;
            if (std.mem.eql(u8, value.string, "first question")) saw_user = true;
        }
        if (std.mem.eql(u8, kind, "assistant")) {
            const blocks = entry.object.get("blocks").?.array.items;
            for (blocks) |block| {
                const text = block.object.get("v") orelse continue;
                if (std.mem.eql(u8, text.string, "first answer")) saw_assistant = true;
                if (std.mem.indexOf(u8, text.string, "machine prefix") != null) saw_prefix = true;
            }
        }
    }
    try std.testing.expect(saw_user and saw_assistant and !saw_prefix);
    try std.testing.expect(object.get("base").?.integer > 0);

    // Each draft independently reports actual lost bytes in both projections,
    // without relying on a fatal error or a clipped history frame.
    for ([_]*Draft{ &host.partial_text, &host.partial_reasoning }) |draft| {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
        draft.allocator = failing.allocator();
        defer draft.allocator = a;
        try std.testing.expectError(error.OutOfMemory, draft.append("lost"));
        const history_frame = try dispatchJson(host, a, "{\"v\":21,\"id\":22,\"op\":\"history\"}", 1);
        defer a.free(history_frame);
        const history_doc = try parseJson(a, history_frame);
        defer history_doc.deinit();
        try std.testing.expect(history_doc.value.object.get("truncated").?.bool);
        const snapshot_frame = try dispatchJson(host, a, "{\"v\":21,\"id\":23,\"op\":\"snapshot\"}", 1);
        defer a.free(snapshot_frame);
        const snapshot_doc = try parseJson(a, snapshot_frame);
        defer snapshot_doc.deinit();
        try std.testing.expect(snapshot_doc.value.object.get("snapshot").?.object.get("truncated").?.bool);
        draft.reset();
    }
}
