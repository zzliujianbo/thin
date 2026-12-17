test "bridge display metadata is stored and the approval detail survives reconnect" {
    const a = std.testing.allocator;
    var fixture_host: TestHost = .{};
    const host = try fixture_host.open(.daemon);
    defer fixture_host.deinit();

    // A truncated canonical array must keep both flags in the stored ring.
    const blocks = try a.alloc(p.Block, 257);
    defer a.free(blocks);
    for (blocks) |*block| block.* = .{ .text = "x" };
    host.observe(.{ .assistant_committed = blocks }, true, false);
    const stored = host.history.items.items[host.history.items.items.len - 1].json;
    try std.testing.expect(std.mem.indexOf(u8, stored, "\"disp_trunc\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, stored, "\"canon_complete\":false") != null);
    // Stored events are epoch-free: old history replays after takeover.
    try std.testing.expect(std.mem.indexOf(u8, stored, "\"epoch\":0") != null);

    // These live notices seal the rolling tool stage; replay needs the same boundaries.
    host.observe(.{ .fallback = .chat }, false, true);
    host.observe(.{ .compaction_skipped = .{ .reason = .recent } }, false, true);
    host.setPending(9, "bash", "rm -rf /var/tmp/x");
    const frame = try dispatchJson(host, a, "{\"v\":21,\"id\":22,\"op\":\"history\"}", 1);
    defer a.free(frame);
    var parsed = try parseJson(a, frame);
    defer parsed.deinit();
    var saw_permission = false;
    var boundaries: usize = 0;
    for (parsed.value.object.get("entries").?.array.items) |entry| {
        const tag = entry.object.get("t").?.string;
        if (std.mem.eql(u8, tag, "fallback")) {
            try std.testing.expectEqual(@as(usize, 0), boundaries);
            boundaries += 1;
        }
        if (std.mem.eql(u8, tag, "compaction_skipped")) {
            try std.testing.expectEqual(@as(usize, 1), boundaries);
            boundaries += 1;
        }
        if (!std.mem.eql(u8, tag, "permission")) continue;
        try std.testing.expectEqual(@as(i64, 9), entry.object.get("id").?.integer);
        try std.testing.expectEqualStrings("bash", entry.object.get("name").?.string);
        try std.testing.expectEqualStrings("rm -rf /var/tmp/x", entry.object.get("desc").?.string);
        saw_permission = true;
    }
    try std.testing.expect(saw_permission);
    try std.testing.expectEqual(@as(usize, 2), boundaries);
    host.clearPending();
}
test "long approval detail survives reconnect whole and stays approvable" {
    const a = std.testing.allocator;
    var fixture_host: TestHost = .{};
    const host = try fixture_host.open(.daemon);
    defer fixture_host.deinit();

    // 12 KiB of a real destructive command: far past the old 4096 display
    // bound but inside the Bridge's 64 KiB per-event budget.
    const command = try a.alloc(u8, 1024 * 1024 + 123);
    defer a.free(command);
    @memset(command, 'x');
    @memcpy(command[0.."rm -rf /".len], "rm -rf /");
    @memcpy(command[command.len - 3 ..], "-rf");

    const runtime_host = host.bridge.host();
    try runtime_host.emit_fn(runtime_host.context, .{ .permission = .{ .id = 1, .tool_name = "bash", .description = command } }, &host.cancel);
    host.pump(0);
    try std.testing.expectEqual(@as(?u64, 1), host.pending_permission);
    try std.testing.expectEqual(command.len, host.pending_desc.?.len);

    // A reconnected viewer sees the whole command and no clipping marker.
    const frame = try dispatchJson(host, a, "{\"v\":21,\"id\":80,\"op\":\"history\"}", 1);
    defer a.free(frame);
    var parsed = try parseJson(a, frame);
    defer parsed.deinit();
    var seen = false;
    for (parsed.value.object.get("entries").?.array.items) |entry| {
        if (!std.mem.eql(u8, entry.object.get("t").?.string, "permission")) continue;
        const desc = entry.object.get("desc").?.string;
        try std.testing.expect(command.len > 4096);
        try std.testing.expectEqualStrings(command, desc);
        try std.testing.expect(entry.object.get("disp_trunc") == null);
        seen = true;
    }
    try std.testing.expect(seen);

    // Offline approval of an untruncated dangerous request still works.
    const attach = try dispatchJson(host, a, "{\"v\":21,\"id\":81,\"op\":\"attach\",\"write\":true}", 1);
    defer a.free(attach);
    const granted = try dispatchJson(host, a, "{\"v\":21,\"id\":82,\"op\":\"approve\",\"epoch\":1,\"permission_id\":1,\"allow\":true}", 1);
    defer a.free(granted);
    try std.testing.expect(std.mem.indexOf(u8, granted, "\"ok\":true") != null);
}
test "live review submit runs as review without publishing its internal user row" {
    const a = std.testing.allocator;
    var fixture_host: TestHost = .{};
    const host = try fixture_host.open(.foreground);
    defer fixture_host.deinit();
    try host.connection.configureProvider(.deepseek, "fake-review-key");
    const Model = struct {
        fn call(_: *anyopaque, _: std.mem.Allocator, _: p.Request, _: p.ModelSink) !p.Outcome {
            return .{ .success = .{ .message = .{ .role = .assistant, .blocks = &.{.{ .text = "findings" }} }, .finish = .stop } };
        }
    };
    host.session.app.?.runtime.model = .{ .context = host, .call_fn = Model.call };
    a.free(try dispatchJson(host, a, "{\"v\":21,\"id\":1,\"op\":\"attach\",\"write\":true}", 7));
    const frame = try dispatchJson(host, a, "{\"v\":21,\"id\":2,\"op\":\"submit\",\"epoch\":1,\"req\":32,\"kind\":\"review\",\"text\":\"internal template\"}", 7);
    defer a.free(frame);
    var reply = try parseJson(a, frame);
    defer reply.deinit();
    try std.testing.expect(reply.value.object.get("accepted").?.bool);
    try std.testing.expect(host.task.?.job.kind == .review);
    try std.testing.expectEqual(@as(usize, 0), host.input_history.items.len);
    try std.testing.expectEqual(@as(usize, 0), host.history.items.items.len);
}

test "manual retry submit consumes only the failed step and a lost receipt cannot replay it" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const Fixture = struct {
        calls: usize = 0,
        fn call(raw: *anyopaque, _: std.mem.Allocator, req: p.Request, _: p.ModelSink) !p.Outcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            if (self.calls == 1) return .{ .failure = .{ .kind = .timeout, .exhausted_pre_send = .pre_timeout, .message = "fixture" } };
            try std.testing.expectEqual(@as(usize, 2), self.calls);
            var count: usize = 0;
            for (req.messages) |message| if (message.role == .user) {
                count += 1;
                try std.testing.expectEqualStrings("original", message.blocks[0].text);
            };
            try std.testing.expectEqual(@as(usize, 1), count);
            return .{ .success = .{ .message = .{ .role = .assistant, .blocks = &.{.{ .text = "done" }} }, .finish = .stop } };
        }
        fn expectCompletions(a_: std.mem.Allocator, frame: []u8, key: []const u8, expected: []const r.Status) !void {
            defer a_.free(frame);
            var doc = try parseJson(a_, frame);
            defer doc.deinit();
            var count: usize = 0;
            for (doc.value.object.get(key).?.array.items) |row| {
                if (!std.mem.eql(u8, row.object.get("t").?.string, "finished")) continue;
                try std.testing.expect(count < expected.len);
                try std.testing.expectEqualStrings(@tagName(expected[count]), row.object.get("status").?.string);
                try std.testing.expect(row.object.get("duration_ms").? == .integer);
                try std.testing.expectEqual(expected[count] == .failed, if (row.object.get("retry_available")) |v| v.bool else false);
                count += 1;
            }
            try std.testing.expectEqual(expected.len, count);
        }
        fn join(host: *SessionHost) !void {
            const start = Io.Clock.awake.now(host.io);
            while (host.task != null) {
                if (start.untilNow(host.io, .awake).toMilliseconds() > 5000) return error.TestTimeout;
                host.pump(0);
                try Io.sleep(host.io, .fromMilliseconds(1), .awake);
            }
        }
    };
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const home = sandbox.path();
    var fixture: Fixture = .{};
    const host = try SessionHost.init(a, io, &sandbox.env, .{ .project = home, .id = try ids.generate(io), .owner = .foreground });
    defer host.deinit();
    try host.connection.configureProvider(.deepseek, "fake-manual-key");
    host.session.app.?.runtime.model = .{ .context = &fixture, .call_fn = Fixture.call };
    a.free(try dispatchJson(host, a, "{\"v\":21,\"id\":1,\"op\":\"attach\",\"write\":true}", 7));
    try std.testing.expectError(error.NoRetryAvailable, host.startTask(.retry, ""));
    a.free(try dispatchJson(host, a, "{\"v\":21,\"id\":2,\"op\":\"submit\",\"epoch\":1,\"req\":41,\"kind\":\"prompt\",\"text\":\"original\"}", 7));
    try std.testing.expectError(error.Busy, host.startTask(.retry, ""));
    try Fixture.join(host);
    // An unacknowledged completion belongs only to the ordered page, never
    // prematurely to the restored baseline (where it would draw a second summary).
    try Fixture.expectCompletions(a, try host.watchBaseline(a, 10, 1), "entries", &.{});
    const page = (try host.watchEvents(a, 11, 1, 0)).?;
    try Fixture.expectCompletions(a, page.frame, "events", &.{.failed});
    try host.watchOffered(1, page.through);
    _ = try host.watchAcknowledgeRange(1, 0, page.through);
    try Fixture.expectCompletions(a, try host.watchBaseline(a, 12, 1), "entries", &.{.failed});
    try std.testing.expectError(error.InvalidInput, host.startTask(.retry, "not a prompt"));
    const retry_request = "{\"v\":21,\"id\":3,\"op\":\"submit\",\"epoch\":1,\"req\":42,\"kind\":\"retry\",\"text\":\"\"}";
    a.free(try dispatchJson(host, a, retry_request, 7));
    try Fixture.join(host);
    try Fixture.expectCompletions(a, try host.watchBaseline(a, 13, 1), "entries", &.{.failed});
    const after_retry = (try host.watchEvents(a, 14, 1, page.through)).?;
    try Fixture.expectCompletions(a, after_retry.frame, "events", &.{.success});
    try host.watchOffered(1, after_retry.through);
    _ = try host.watchAcknowledgeRange(1, 0, after_retry.through);
    try Fixture.expectCompletions(a, try host.watchBaseline(a, 15, 1), "entries", &.{ .failed, .success });
    try Fixture.expectCompletions(a, try host.historyFrame(a, 16, null, true), "entries", &.{ .failed, .success });
    const replay = try dispatchJson(host, a, retry_request, 7);
    defer a.free(replay);
    var parsed = try parseJson(a, replay);
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("duplicate").?.bool and parsed.value.object.get("accepted").?.bool);
    try std.testing.expect(host.task == null and fixture.calls == 2);
    try std.testing.expectEqual(@as(usize, 1), host.input_history.items.len);
    try std.testing.expectEqualStrings("original", host.input_history.items[0]);
    try std.testing.expectError(error.NoRetryAvailable, host.startTask(.retry, ""));
}

test "host reconciles late stop before live and history retry guidance but not after release" {
    const Fixture = struct {
        fn fail(_: *anyopaque, _: std.mem.Allocator, _: p.Request, _: p.ModelSink) !p.Outcome {
            return .{ .failure = .{ .kind = .transport, .exhausted_pre_send = .pre_connect, .message = "fixture" } };
        }
    };
    const a = std.testing.allocator;
    const io = std.testing.io;
    var fixture_host: TestHost = .{};
    const host = try fixture_host.open(.foreground);
    defer fixture_host.deinit();
    try host.connection.configureProvider(.deepseek, "fixture-key");
    const rt = &host.session.app.?.runtime;
    rt.model = .{ .context = host, .call_fn = Fixture.fail };
    a.free(try dispatchJson(host, a, "{\"v\":21,\"id\":1,\"op\":\"attach\",\"write\":true}", 7));
    var stop = try protocol.parseRequest(a, "{\"v\":21,\"id\":2,\"op\":\"cancel\",\"epoch\":1}");
    defer stop.deinit();
    for ([_]bool{ true, false }) |late_stop| {
        _ = try host.startTask(.prompt, "original");
        const owned = &host.task.?;
        owned.future.await(io);
        owned.joined = true;
        try std.testing.expect((try owned.job.result()).retry_available and rt.canRetry());
        // Place the control action after worker completion and before owner reap.
        if (late_stop) a.free(try host.handleCancel(a, &stop, 7));
        host.pump(0);
        try std.testing.expect(host.task == null);
        if (!late_stop) a.free(try host.handleCancel(a, &stop, 7));
        try std.testing.expectEqual(!late_stop, rt.canRetry());
        for ([_][]const u8{ host.events.items.items[host.events.items.items.len - 1].json, host.history.items.items[host.history.items.items.len - 1].json }) |bytes| {
            var event = try protocol.decodeEvent(a, bytes);
            defer event.deinit();
            try std.testing.expect(event.event == .finished and event.event.finished.status == .failed);
            try std.testing.expectEqual(!late_stop, event.event.finished.retry_available);
        }
    }
}

test "submit receipt nonce is bound to kind and exact content" {
    const a = std.testing.allocator;
    var fixture_host: TestHost = .{};
    const host = try fixture_host.open(.daemon);
    defer fixture_host.deinit();

    // Attach a controller epoch on connection 1.
    {
        const frame = try dispatchJson(host, a, "{\"v\":21,\"id\":30,\"op\":\"attach\",\"write\":true}", 1);
        defer a.free(frame);
    }
    const zero = try dispatchJson(host, a, "{\"v\":21,\"id\":35,\"op\":\"submit\",\"epoch\":1,\"req\":0,\"kind\":\"prompt\",\"text\":\"alpha\"}", 1);
    defer a.free(zero);
    var parsed_zero = try parseJson(a, zero);
    defer parsed_zero.deinit();
    try std.testing.expect(!parsed_zero.value.object.get("ok").?.bool);
    try std.testing.expectEqualStrings("protocol", parsed_zero.value.object.get("err").?.string);
    try std.testing.expectEqual(@as(usize, 0), host.submissions.receipt_next);
    try std.testing.expect(host.task == null);

    const first = try dispatchJson(host, a, "{\"v\":21,\"id\":31,\"op\":\"submit\",\"epoch\":1,\"req\":77,\"kind\":\"prompt\",\"text\":\"alpha\"}", 1);
    defer a.free(first);
    // No credentials: the task is rejected but the rejection is recorded.
    try std.testing.expect(std.mem.indexOf(u8, first, "\"ok\":false") != null);

    const replay = try dispatchJson(host, a, "{\"v\":21,\"id\":32,\"op\":\"submit\",\"epoch\":1,\"req\":77,\"kind\":\"prompt\",\"text\":\"alpha\"}", 1);
    defer a.free(replay);
    var parsed_replay = try parseJson(a, replay);
    defer parsed_replay.deinit();
    try std.testing.expect(parsed_replay.value.object.get("ok").?.bool);
    try std.testing.expect(!parsed_replay.value.object.get("accepted").?.bool);
    try std.testing.expect(parsed_replay.value.object.get("duplicate").?.bool);

    // Same nonce, different content/kind: rejected instead of "already accepted".
    const other_text = try dispatchJson(host, a, "{\"v\":21,\"id\":33,\"op\":\"submit\",\"epoch\":1,\"req\":77,\"kind\":\"prompt\",\"text\":\"beta\"}", 1);
    defer a.free(other_text);
    try std.testing.expect(std.mem.indexOf(u8, other_text, "invalid_input") != null);
    const other_kind = try dispatchJson(host, a, "{\"v\":21,\"id\":34,\"op\":\"submit\",\"epoch\":1,\"req\":77,\"kind\":\"compact\",\"text\":\"alpha\"}", 1);
    defer a.free(other_kind);
    try std.testing.expect(std.mem.indexOf(u8, other_kind, "invalid_input") != null);
}
test "history retains full multi MiB content and live pages preserve exact continuation" {
    const a = std.testing.allocator;
    var fixture_host: TestHost = .{};
    const host = try fixture_host.open(.daemon);
    defer fixture_host.deinit();

    const chunk = try a.alloc(u8, 60 * 1024);
    defer a.free(chunk);
    @memset(chunk, 'a');
    for (0..40) |_| {
        const json = try protocol.encodeEventMeta(a, .{ .user_committed = .{ .id = 1, .text = chunk } }, .{ .epoch = 0, .truncated = false, .canonical_complete = true });
        try host.history.push(host.takeSeq(), json);
        const text_json = try protocol.encodeEventMeta(a, .{ .text = chunk }, .{ .epoch = 0, .truncated = false, .canonical_complete = true });
        try host.events.push(host.takeSeq(), text_json);
    }

    const frame = try dispatchJson(host, a, "{\"v\":21,\"id\":40,\"op\":\"history\",\"limit\":32}", 1);
    defer a.free(frame);
    try std.testing.expect(frame.len <= protocol.max_response);
    var parsed = try parseJson(a, frame);
    defer parsed.deinit();
    try std.testing.expect(!parsed.value.object.get("truncated").?.bool);
    try std.testing.expect(frame.len > 1024 * 1024);
    const history_entries = parsed.value.object.get("entries").?.array.items;
    try std.testing.expectEqual(@as(usize, 40), history_entries.len);
    for (history_entries) |entry| try std.testing.expectEqualStrings(chunk, entry.object.get("v").?.string);

    const events = try dispatchJson(host, a, "{\"v\":21,\"id\":41,\"op\":\"events\",\"since\":0,\"max\":32}", 1);
    defer a.free(events);
    try std.testing.expect(events.len <= protocol.max_response);
    var events_parsed = try parseJson(a, events);
    defer events_parsed.deinit();
    try std.testing.expect(events_parsed.value.object.get("truncated").?.bool);
    const page_entries = events_parsed.value.object.get("events").?.array.items;
    try std.testing.expectEqual(@as(usize, 32), page_entries.len);
    for (page_entries) |entry| try std.testing.expectEqualStrings(chunk, entry.object.get("v").?.string);
    const next = events_parsed.value.object.get("next").?.integer;
    try std.testing.expect(next > 0);
    const followup_request = try std.fmt.allocPrint(a, "{{\"v\":21,\"id\":42,\"op\":\"events\",\"since\":{d},\"max\":32}}", .{next});
    defer a.free(followup_request);
    const followup = try dispatchJson(host, a, followup_request, 1);
    defer a.free(followup);
    var tail = try parseJson(a, followup);
    defer tail.deinit();
    try std.testing.expect(!tail.value.object.get("truncated").?.bool);
    try std.testing.expectEqual(@as(usize, 8), tail.value.object.get("events").?.array.items.len);
    for (tail.value.object.get("events").?.array.items) |entry| try std.testing.expectEqualStrings(chunk, entry.object.get("v").?.string);
}
test "direct input is history-only while queued input is rendered exactly once" {
    const a = std.testing.allocator;
    var fixture_host: TestHost = .{};
    const host = try fixture_host.open(.daemon);
    defer fixture_host.deinit();

    _ = host.noteSubmittedUser("direct prompt");
    host.noteQueuedUser(11, "queued follow-up");

    // The direct prompt is canonical history but was never echoed as an event.
    var direct_in_events = false;
    for (host.events.items.items) |entry| {
        if (std.mem.indexOf(u8, entry.json, "direct prompt") != null) direct_in_events = true;
    }
    try std.testing.expect(!direct_in_events);

    const queued_events = blk: {
        var count: usize = 0;
        for (host.events.items.items) |entry| {
            if (std.mem.indexOf(u8, entry.json, "queued follow-up") != null) count += 1;
        }
        break :blk count;
    };
    try std.testing.expectEqual(@as(usize, 1), queued_events);

    const frame = try dispatchJson(host, a, "{\"v\":21,\"id\":50,\"op\":\"history\",\"limit\":8}", 1);
    defer a.free(frame);
    var parsed = try parseJson(a, frame);
    defer parsed.deinit();
    var direct_rows: usize = 0;
    var queued_rows: usize = 0;
    for (parsed.value.object.get("entries").?.array.items) |entry| {
        const value = entry.object.get("v") orelse continue;
        const text = switch (value) {
            .string => |bytes| bytes,
            else => continue,
        };
        if (std.mem.eql(u8, text, "direct prompt")) direct_rows += 1;
        if (std.mem.eql(u8, text, "queued follow-up")) queued_rows += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), direct_rows);
    try std.testing.expectEqual(@as(usize, 1), queued_rows);
}
