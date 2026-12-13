test "history baseline keeps newest rows within a byte budget" {
    const a = std.testing.allocator;
    var fixture_host: TestHost = .{};
    const host = try fixture_host.open(.daemon);
    defer fixture_host.deinit();

    for (0..10) |i| {
        var text_buf: [16]u8 = undefined;
        const text = try std.fmt.bufPrint(&text_buf, "item-{d}", .{i});
        const json = try protocol.encodeEventMeta(a, .{ .user_committed = .{ .id = @intCast(i + 1), .text = text } }, .{ .epoch = 0, .truncated = false, .canonical_complete = true });
        try host.history.push(host.takeSeq(), json);
    }

    host.test_history_budget = 300;
    const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":70,\"op\":\"history\"}", 1);
    defer a.free(frame);
    var parsed = try parseJson(a, frame);
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("truncated").?.bool);
    const entries = parsed.value.object.get("entries").?.array.items;
    try std.testing.expect(entries.len > 0 and entries.len < 10);
    try std.testing.expectEqualStrings("item-9", entries[entries.len - 1].object.get("v").?.string);
}
test "accepted queue entries are kept when no runtime can start them" {
    const a = std.testing.allocator;
    var fixture_host: TestHost = .{};
    const host = try fixture_host.open(.daemon);
    defer fixture_host.deinit();

    const attach = try dispatchJson(host, a, "{\"v\":20,\"id\":60,\"op\":\"attach\",\"write\":true}", 1);
    defer a.free(attach);
    const queued = try dispatchJson(host, a, "{\"v\":20,\"id\":61,\"op\":\"enqueue\",\"epoch\":1,\"kind\":\"follow_up\",\"text\":\"next step\"}", 1);
    defer a.free(queued);
    try std.testing.expect(std.mem.indexOf(u8, queued, "\"ok\":true") != null);
    try std.testing.expectEqual(@as(usize, 1), host.inbox.snapshot().follow_up);

    // No configured Runtime: the pump must not drop or duplicate the message.
    host.pump(0);
    try std.testing.expectEqual(@as(usize, 1), host.inbox.snapshot().follow_up);
    try std.testing.expect(host.task == null);
}
test "snapshot reply encodes caller-owned queued previews consistently" {
    const a = std.testing.allocator;
    var fixture_host: TestHost = .{};
    const host = try fixture_host.open(.daemon);
    defer fixture_host.deinit();

    const attach = try dispatchJson(host, a, "{\"v\":20,\"id\":80,\"op\":\"attach\",\"write\":true}", 1);
    defer a.free(attach);
    var attach_parsed = try parseJson(a, attach);
    defer attach_parsed.deinit();
    try std.testing.expectEqual(@as(i64, 1), attach_parsed.value.object.get("epoch").?.integer);

    const expected = [_][]const u8{ "第一条 \"引号\" 预览", "第二条 中文 \"quotes\" 预览" };
    const enqueued = [_][]const u8{
        "{\"v\":20,\"id\":81,\"op\":\"enqueue\",\"epoch\":1,\"kind\":\"steering\",\"text\":\"第一条 \\\"引号\\\" 预览\"}",
        "{\"v\":20,\"id\":82,\"op\":\"enqueue\",\"epoch\":1,\"kind\":\"follow_up\",\"text\":\"第二条 中文 \\\"quotes\\\" 预览\"}",
    };
    for (enqueued) |request| {
        const reply = try dispatchJson(host, a, request, 1);
        defer a.free(reply);
        var parsed = try parseJson(a, reply);
        defer parsed.deinit();
        try std.testing.expect(parsed.value.object.get("ok").?.bool);
    }

    var round: usize = 0;
    while (round < 3) : (round += 1) {
        // Stack churn between rounds: sibling replies reuse the frames that held
        // the previous projection. Only caller-owned storage survives this.
        const churn_requests = [_][]const u8{
            "{\"v\":20,\"id\":83,\"op\":\"history\",\"limit\":8}",
            "{\"v\":20,\"id\":84,\"op\":\"events\",\"since\":0,\"max\":8}",
        };
        for (churn_requests) |request| {
            const churn = try dispatchJson(host, a, request, 1);
            var churn_parsed = try parseJson(a, churn);
            churn_parsed.deinit();
            a.free(churn);
        }

        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":90,\"op\":\"snapshot\"}", 1);
        var parsed = try parseJson(a, frame);
        a.free(frame);
        defer parsed.deinit();
        // Missing or mistyped fields fail the test as errors instead of
        // panicking through `.?` on the optional.
        const Probe = struct {
            fn of(object: std.json.ObjectMap, name: []const u8) !std.json.Value {
                return object.get(name) orelse error.TestExpectedField;
            }
            fn integer(object: std.json.ObjectMap, name: []const u8) !i64 {
                return switch (try of(object, name)) {
                    .integer => |value| value,
                    else => error.TestUnexpectedFieldType,
                };
            }
            fn boolean(object: std.json.ObjectMap, name: []const u8) !bool {
                return switch (try of(object, name)) {
                    .bool => |value| value,
                    else => error.TestUnexpectedFieldType,
                };
            }
            fn string(object: std.json.ObjectMap, name: []const u8) ![]const u8 {
                return switch (try of(object, name)) {
                    .string => |value| value,
                    else => error.TestUnexpectedFieldType,
                };
            }
            fn objectOf(value: std.json.Value) !std.json.ObjectMap {
                return switch (value) {
                    .object => |value_object| value_object,
                    else => error.TestUnexpectedFieldType,
                };
            }
            fn arrayOf(value: std.json.Value) ![]std.json.Value {
                return switch (value) {
                    .array => |value_array| value_array.items,
                    else => error.TestUnexpectedFieldType,
                };
            }
        };

        const root = parsed.value.object;
        try std.testing.expectEqual(true, try Probe.boolean(root, "ok"));
        // protocol.encodeSnapshot publishes every probe field inside the
        // `snapshot` object; the reply root only carries `ok`.
        const object = try Probe.objectOf(try Probe.of(root, "snapshot"));
        try std.testing.expectEqual(@as(i64, 1), try Probe.integer(object, "steering"));
        try std.testing.expectEqual(@as(i64, 1), try Probe.integer(object, "follow_up"));
        try std.testing.expectEqual(@as(i64, 2), try Probe.integer(object, "queue_revision"));
        try std.testing.expectEqual(@as(i64, 2), try Probe.integer(object, "newest_id"));
        try std.testing.expectEqual(@as(i64, @intCast(expected[1].len)), try Probe.integer(object, "newest_bytes"));

        const previews = try Probe.arrayOf(try Probe.of(object, "previews"));
        try std.testing.expectEqual(expected.len, previews.len);
        const kinds = [_][]const u8{ "steering", "follow_up" };
        for (previews, 0..) |item, i| {
            const entry = try Probe.objectOf(item);
            try std.testing.expectEqual(@as(i64, @intCast(i + 1)), try Probe.integer(entry, "id"));
            try std.testing.expectEqualStrings(kinds[i], try Probe.string(entry, "kind"));
            try std.testing.expectEqualStrings(expected[i], try Probe.string(entry, "text"));
        }
    }
}
test "snapshot receipt query is read-only and reports known accepted rejected unknown" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const project = sandbox.path();

    const id = try ids.generate(io);
    const host = try SessionHost.init(a, io, &sandbox.env, .{ .project = project, .id = id, .owner = .daemon });
    defer host.deinit();

    const digest = submitDigest(.prompt, "alpha");
    host.submissions.record(55, .prompt, digest, true, 42);
    host.submissions.record(66, .prompt, digest, false, 0);

    // Accepted, rejected and unknown receipts are answered without any task.
    const cases = [_]struct { id: u64, known: bool, accepted: bool, task: i64 }{
        .{ .id = 55, .known = true, .accepted = true, .task = 42 },
        .{ .id = 66, .known = true, .accepted = false, .task = 0 },
        .{ .id = 777, .known = false, .accepted = false, .task = 0 },
    };
    for (cases) |case| {
        const request = try std.fmt.allocPrint(a, "{{\"v\":20,\"id\":70,\"op\":\"snapshot\",\"receipt\":{d}}}", .{case.id});
        defer a.free(request);
        const frame = try dispatchJson(host, a, request, 1);
        defer a.free(frame);
        var parsed = try parseJson(a, frame);
        defer parsed.deinit();
        const object = parsed.value.object;
        try std.testing.expect(object.get("ok").?.bool);
        try std.testing.expectEqual(case.known, object.get("receipt_known").?.bool);
        try std.testing.expectEqual(case.accepted, object.get("receipt_accepted").?.bool);
        try std.testing.expectEqual(case.task, object.get("receipt_task").?.integer);
        try std.testing.expect(host.task == null);
        try std.testing.expectEqual(@as(usize, 0), host.events.items.items.len);
        try std.testing.expectEqual(@as(usize, 0), host.history.items.items.len);
    }

    // A malformed nonce is rejected; it never starts work either.
    const bad = try dispatchJson(host, a, "{\"v\":20,\"id\":71,\"op\":\"snapshot\",\"receipt\":\"abc\"}", 1);
    defer a.free(bad);
    try std.testing.expect(std.mem.indexOf(u8, bad, "\"ok\":false") != null);
    try std.testing.expect(host.task == null);
}
test "settings reply publishes only the five user limits and never internal cleanup policy" {
    const a = std.testing.allocator;
    var fixture_host: TestHost = .{};
    const host = try fixture_host.open(.daemon);
    defer fixture_host.deinit();

    // Owner settings remain state-backed; static cleanup policy is not a DTO.
    {
        var fake = FakeLimitsView{
            .prev_fn = host.connection.current_fn,
            .prev_context = host.connection.context,
            .limits = .{ .command_timeout_ms = 4_000, .request_timeout_ms = 12_000, .compaction_enabled = false, .show_reported_usage = false },
        };
        defer {
            host.connection.current_fn = fake.prev_fn;
            host.connection.context = fake.prev_context;
        }
        host.connection.current_fn = FakeLimitsView.current;
        host.connection.context = &fake;
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":30,\"op\":\"settings\"}", 7);
        defer a.free(frame);
        try std.testing.expect(try settingsFieldIs(frame, "command_timeout_ms", 4_000));
        try std.testing.expect(try settingsFieldIs(frame, "request_timeout_ms", 12_000));
        var doc = try parseJson(a, frame);
        defer doc.deinit();
        const limits = doc.value.object.get("limits").?.object;
        try std.testing.expectEqual(@as(usize, 4), limits.count());
        try std.testing.expect(!limits.get("compaction_enabled").?.bool);
        try std.testing.expect(!limits.get("show_reported_usage").?.bool);
        try std.testing.expect(limits.get("cleanup_grace_ms") == null);
        try std.testing.expect(limits.get("cleanup_timeout_ms") == null);
    }

    // The restored real projection reports its own defaults, so both fields are
    // wired to owner state rather than written as literals in the encoder.
    {
        const defaults: cfg.Limits = .{};
        try std.testing.expectEqual(@as(u32, 300_000), defaults.command_timeout_ms);
        try std.testing.expectEqual(@as(u32, 300_000), defaults.request_timeout_ms);
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":31,\"op\":\"settings\"}", 7);
        defer a.free(frame);
        try std.testing.expect(try settingsFieldIs(frame, "command_timeout_ms", defaults.command_timeout_ms));
        try std.testing.expect(try settingsFieldIs(frame, "request_timeout_ms", defaults.request_timeout_ms));
        try std.testing.expect(!try settingsFieldIs(frame, "command_timeout_ms", 4_000));
        try std.testing.expect(!try settingsFieldIs(frame, "request_timeout_ms", 12_000));
    }
}
test "a re-attach on the same socket invalidates cached settings frames by epoch" {
    const a = std.testing.allocator;
    var fixture_host: TestHost = .{};
    const host = try fixture_host.open(.daemon);
    defer fixture_host.deinit();

    {
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":40,\"op\":\"attach\",\"write\":true}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"epoch\":1") != null);
    }
    // The same owner and socket attach again: this is a real new epoch.
    {
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":41,\"op\":\"attach\",\"write\":true}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"epoch\":2") != null);
    }

    var sink = PreferenceSink{};
    // A cached frame from the replaced epoch is refused before any owner
    // callback runs: no mutation and no persistence.
    {
        host.connection.preference_fn = PreferenceSink.set;
        host.connection.context = &sink;
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":42,\"op\":\"preference\",\"epoch\":1,\"key\":\"command_timeout_ms\",\"value\":7500}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "stale_control") != null);
        try std.testing.expectEqual(@as(usize, 0), sink.calls);
    }
    // The current epoch on the same socket is allowed and reaches the owner.
    {
        host.connection.preference_fn = PreferenceSink.set;
        host.connection.context = &sink;
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":43,\"op\":\"preference\",\"epoch\":2,\"key\":\"command_timeout_ms\",\"value\":7500}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"ok\":false") == null);
        try std.testing.expectEqual(@as(usize, 1), sink.calls);
        try std.testing.expectEqual(settings_preferences.Key.command_timeout_ms, sink.last_key.?);
        try std.testing.expectEqual(@as(?u32, 7500), sink.last_value);
    }
    // A different socket still has no authority, even with the live epoch.
    {
        host.connection.preference_fn = PreferenceSink.set;
        host.connection.context = &sink;
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":44,\"op\":\"preference\",\"epoch\":2,\"key\":\"command_timeout_ms\",\"value\":4000}", 8);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "stale_control") != null);
        try std.testing.expectEqual(@as(usize, 1), sink.calls);
    }
    // A missing epoch never degrades to socket-only authority.
    {
        host.connection.preference_fn = PreferenceSink.set;
        host.connection.context = &sink;
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":45,\"op\":\"preference\",\"key\":\"command_timeout_ms\",\"value\":4000}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"ok\":false") != null);
        try std.testing.expectEqual(@as(usize, 1), sink.calls);
    }
}
test "proxy mutations require the live epoch and one exact model id" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const project = sandbox.path();

    const id = try ids.generate(io);
    const host = try SessionHost.init(a, io, &sandbox.env, .{ .project = project, .id = id, .owner = .daemon });
    defer host.deinit();

    {
        const attached = try dispatchJson(host, a, "{\"v\":20,\"id\":1,\"op\":\"attach\",\"write\":true}", 7);
        defer a.free(attached);
        try std.testing.expect(std.mem.indexOf(u8, attached, "\"epoch\":1") != null);
    }

    var sink = ProxySink{};

    // The current epoch on the controller socket reaches the owner with the
    // complete provider/raw-model id and the explicit enable flag. A successful
    // mutation refreshes the connection, so the sink is reinstalled per call.
    {
        host.connection.proxy_fn = ProxySink.set;
        host.connection.context = &sink;
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":2,\"op\":\"proxy_model\",\"epoch\":1,\"name\":\"opencode-go/deepseek-v3\",\"enabled\":true}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"ok\":true") != null);
        try std.testing.expectEqual(@as(usize, 1), sink.calls);
        try std.testing.expectEqualStrings("opencode-go/deepseek-v3", sink.recorded());
        try std.testing.expect(sink.last_enabled);
    }
    // Disabling the same entry is a real mutation, not a no-op inference.
    {
        host.connection.proxy_fn = ProxySink.set;
        host.connection.context = &sink;
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":3,\"op\":\"proxy_model\",\"epoch\":1,\"name\":\"opencode-go/deepseek-v3\",\"enabled\":false}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"ok\":true") != null);
        try std.testing.expectEqual(@as(usize, 2), sink.calls);
        try std.testing.expect(!sink.last_enabled);
    }
    // Every later refusal keeps the owner callback untouched.
    host.connection.proxy_fn = ProxySink.set;
    host.connection.context = &sink;
    // A stale epoch and a foreign socket both fail with stale_control; a
    // missing epoch is a bad request. None of them reaches the callback.
    {
        const stale = try dispatchJson(host, a, "{\"v\":20,\"id\":4,\"op\":\"proxy_model\",\"epoch\":9,\"name\":\"p/m\",\"enabled\":true}", 7);
        defer a.free(stale);
        try std.testing.expect(std.mem.indexOf(u8, stale, "stale_control") != null);
    }
    {
        const foreign = try dispatchJson(host, a, "{\"v\":20,\"id\":5,\"op\":\"proxy_model\",\"epoch\":1,\"name\":\"p/m\",\"enabled\":true}", 8);
        defer a.free(foreign);
        try std.testing.expect(std.mem.indexOf(u8, foreign, "stale_control") != null);
    }
    {
        const bare = try dispatchJson(host, a, "{\"v\":20,\"id\":6,\"op\":\"proxy_model\",\"name\":\"p/m\",\"enabled\":true}", 7);
        defer a.free(bare);
        try std.testing.expect(std.mem.indexOf(u8, bare, "\"ok\":false") != null);
    }
    try std.testing.expectEqual(@as(usize, 2), sink.calls);
    // Loose parameter shapes are rejected instead of defaulted.
    for ([_][]const u8{
        "{\"v\":20,\"id\":7,\"op\":\"proxy_model\",\"epoch\":1,\"name\":\"p/m\"}",
        "{\"v\":20,\"id\":8,\"op\":\"proxy_model\",\"epoch\":1,\"name\":\"p/m\",\"enabled\":\"true\"}",
        "{\"v\":20,\"id\":9,\"op\":\"proxy_model\",\"epoch\":1,\"name\":\"\",\"enabled\":true}",
        "{\"v\":20,\"id\":10,\"op\":\"proxy_model\",\"epoch\":1,\"enabled\":true}",
    }) |json| {
        const frame = try dispatchJson(host, a, json, 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"ok\":false") != null);
        try std.testing.expectEqual(@as(usize, 2), sink.calls);
    }
    // A busy owner refuses before the callback runs.
    {
        host.reset_failed = error.ResetFailed;
        defer host.reset_failed = null;
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":11,\"op\":\"proxy_model\",\"epoch\":1,\"name\":\"p/m\",\"enabled\":true}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "busy") != null);
        try std.testing.expectEqual(@as(usize, 2), sink.calls);
    }
    // Without an owner callback the op is unsupported, never silently accepted.
    {
        host.connection.proxy_fn = null;
        defer host.connection.proxy_fn = ProxySink.set;
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":12,\"op\":\"proxy_model\",\"epoch\":1,\"name\":\"p/m\",\"enabled\":true}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "unsupported") != null);
        try std.testing.expectEqual(@as(usize, 2), sink.calls);
    }
}
