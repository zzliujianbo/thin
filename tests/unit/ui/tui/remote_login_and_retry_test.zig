test "remote codex login opens only after the owner receipt and cancels its exact generation" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .control_epoch = 6, .session_id = @splat(3) } };
    // A previous completed login must never open or complete the next attempt.
    fake.codex = .{ .generation = 4, .status = .succeeded };
    var actions: FakeAsync = .{};
    defer actions.deinit();
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = remoteUi(&fake, &bridge, &cancel);
    defer ui.deinit();
    ui.connection.async_actions = actions.channel();
    ui.startCodexLogin();
    // Queue admission is not owner acceptance: no panel, no bound generation.
    try std.testing.expect(ui.codex_opening and !ui.codex_open and ui.codex_generation == null);
    try std.testing.expectEqual(@as(usize, 1), actions.next);
    try std.testing.expect(actions.requests[0].?.action.codex_login.action == .start);
    try std.testing.expectEqual(@as(u64, 0), actions.requests[0].?.action.codex_login.generation);
    ui.observeCodexLogin();
    try std.testing.expect(!ui.codex_open and ui.records.items.len == 0);

    // Esc before the receipt defers cancellation instead of guessing a generation.
    try Ui.key(&ui, .escape);
    try std.testing.expect(ui.codex_cancel_waiting and !ui.codex_open);
    try std.testing.expectEqual(@as(usize, 1), actions.next);

    // The owner accepts the start and publishes the pending attempt; the
    // deferred Esc then travels as a typed cancel for that exact generation.
    fake.codex = pendingCodexFixture(5);
    actions.complete(.none, null, false);
    ui.pumpAsync();
    try std.testing.expect(ui.codex_open and ui.codex_generation == 5);
    try std.testing.expect(ui.presentationWaiting());
    try std.testing.expectEqual(@as(usize, 2), actions.next);
    try std.testing.expect(actions.requests[1].?.action.codex_login.action == .cancel);
    try std.testing.expectEqual(@as(u64, 5), actions.requests[1].?.action.codex_login.generation);
    try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);

    // Another generation's success is not this attempt's success.
    fake.codex = .{ .generation = 6, .status = .succeeded };
    ui.observeCodexLogin();
    try std.testing.expect(ui.codex_open and ui.codex_generation == 5);
    try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);

    // A rejected cancel keeps both the panel and its generation.
    actions.complete(.none, error.Transport, false);
    ui.pumpAsync();
    try std.testing.expect(ui.codex_open and ui.codex_generation == 5);
    try std.testing.expectEqualStrings("Transport", ui.notice.text);
    ui.observeAdvisories();
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "Transport") != null);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);

    // Cancel admission is not closure either: only the receipt for THIS
    // generation closes the panel, and it never publishes a success.
    fake.codex = .{ .generation = 5, .status = .pending };
    try Ui.key(&ui, .escape);
    try std.testing.expectEqual(@as(usize, 3), actions.next);
    try std.testing.expect(ui.codex_open and ui.codex_generation == 5);
    actions.complete(.none, null, false);
    ui.pumpAsync();
    try std.testing.expect(!ui.codex_open and ui.codex_generation == null);
    try std.testing.expect(!ui.presentationWaiting());
    try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);

    // A rejected start clears the opening state and never shows a panel.
    ui.startCodexLogin();
    try std.testing.expect(ui.codex_opening and !ui.codex_open);
    actions.complete(.none, error.PublicationUnavailable, false);
    ui.pumpAsync();
    try std.testing.expect(!ui.codex_opening and !ui.codex_open and ui.codex_generation == null);
    try std.testing.expectEqualStrings("PublicationUnavailable", ui.notice.text);
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);

    // A superseded receipt retires the placeholder without a stale success.
    ui.startCodexLogin();
    try std.testing.expect(ui.codex_opening and !ui.codex_open);
    actions.complete(.none, null, true);
    ui.pumpAsync();
    try std.testing.expect(!ui.codex_opening and !ui.codex_open and ui.codex_generation == null);
    try std.testing.expectEqualStrings("Ready", ui.notice.text);
    try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);
}
test "Codex launcher login adopts its worker and drops private read tails across reconnect" {
    var fake = FakeRemote{ .snapshot = .{ .available = true } };
    var actions: FakeAsync = .{};
    defer actions.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initAsync(&fake, &actions);
    defer harness.deinit(&ui);
    ui.startCodexLogin();
    ui.observeCodexLogin();
    try std.testing.expect(ui.codex_opening);
    fake.snapshot.attached = true;
    fake.snapshot.control_epoch = 7;
    fake.codex = pendingCodexFixture(1);
    actions.complete(.none, null, false);
    ui.pumpAsync();
    try std.testing.expectEqual(@as(u64, 7), ui.remote_epoch);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    const keys: input.Sink = .{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed(test_codex_callback ++ "\r", keys);
    try std.testing.expectEqual(@as(usize, 2), actions.next);
    try std.testing.expectEqualStrings(test_codex_callback, actions.requests[1].?.action.codex_login.action.submit);
    try std.testing.expectEqual(@as(u64, 1), actions.requests[1].?.action.codex_login.generation);
    try std.testing.expect(std.mem.allEqual(u8, &ui.codex_callback.bytes, 0));
    try ui.parser.feed("\x1b[20", keys); // Start marker split by loss of ownership.
    fake.snapshot.control_epoch = 8;
    try ui.resetSessionView(&fake.snapshot);
    actions.complete(.none, null, false);
    ui.pumpAsync();
    try std.testing.expect(ui.codex_quarantine and !ui.codex_open);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("0~" ++ test_codex_callback ++ "\x1b[201~\x1b", keys);
    try ui.parser.expireEscape(keys);
    try ui.parser.feed("delayed\r", keys);
    try std.testing.expect(ui.codex_quarantine and ui.editor.bytes.items.len == 0);
    try std.testing.expectEqual(@as(usize, 0), ui.input_history.entries.items.len);
    try std.testing.expectEqual(@as(usize, 2), actions.next);
    try ui.parser.feed("\x1b", keys);
    try ui.parser.expireEscape(keys);
    try std.testing.expect(!ui.codex_quarantine);
}

test "local stop keeps gating the UI inbox without a remote barrier request" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    ui.busy = true;
    try Ui.key(&ui, .cancel);
    try std.testing.expect(ui.stop_open and ui.inbox.snapshot().confirming);
    try Ui.key(&ui, .escape);
    try std.testing.expect(!ui.stop_open and !ui.inbox.snapshot().confirming);
    try std.testing.expect(!cancel.isRequested());
}

/// Replay one owned history-page item exactly as the client delivers it, so
/// history coverage exercises the real resume path instead of a projection.
fn replayItem(ui: *Ui, a: std.mem.Allocator, event: r.Event) !void {
    var item = session_client.Item{ .event = event, .history_replay = true, .storage = &.{}, .allocator = a };
    defer item.deinit();
    ui.inject_epoch = item.epoch;
    ui.adoptReplayHistory(&item);
    try ui.applyHistoryItem(&item);
}

fn replayToolName(messages: []const p.Message, index: usize, call_id: []const u8) []const u8 {
    for (messages[0..index]) |prior| for (prior.blocks) |candidate| {
        if (candidate == .tool_call and std.mem.eql(u8, candidate.tool_call.id, call_id)) return candidate.tool_call.name;
    };
    return "";
}

/// Replay saved canonical messages as the worker's seed pass does.
fn replayMessages(ui: *Ui, a: std.mem.Allocator, messages: []const p.Message) !void {
    var tool_id: u64 = 0;
    for (messages, 0..) |message, index| switch (message.role) {
        .context => {},
        .user => for (message.blocks) |block| switch (block) {
            .text => |value| try replayItem(ui, a, .{ .user_committed = .{ .id = 0, .text = value } }),
            else => {},
        },
        .assistant => {
            const blocks = message.displayBlocks();
            if (blocks.len == 0) continue;
            try replayItem(ui, a, .{ .assistant_committed = blocks });
        },
        .tool => for (message.blocks) |block| switch (block) {
            .tool_result => |result| {
                tool_id +%= 1;
                try replayItem(ui, a, .{ .tool_result = .{
                    .id = tool_id,
                    .name = replayToolName(messages, index, result.call_id),
                    .local = message.origin == .local_command,
                    .result = .{
                        .text = result.text,
                        .is_error = result.is_error,
                        .canceled = result.canceled,
                        .truncated = result.truncated,
                    },
                } });
            },
            else => {},
        },
    };
}

test "ssh editing shortcuts update the composer" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("one two", sink);
    try std.testing.expectEqual(@as(usize, 7), ui.editor.cursor);
    try ui.parser.feed("\x02\x06", sink);
    try std.testing.expectEqual(@as(usize, 7), ui.editor.cursor);
    try ui.parser.feed("\x17", sink);
    try std.testing.expectEqualStrings("one ", ui.editor.bytes.items);
    try ui.parser.feed("\x15", sink);
    try std.testing.expectEqualStrings("", ui.editor.bytes.items);
    try ui.parser.feed("one two three", sink);
    try ui.parser.feed("\x1bb", sink);
    try std.testing.expectEqual(@as(usize, 8), ui.editor.cursor);
    try ui.parser.feed("\x1bf", sink);
    try std.testing.expectEqual(@as(usize, 13), ui.editor.cursor);
    try ui.parser.feed("\x1b\x7f", sink);
    try std.testing.expectEqualStrings("one two ", ui.editor.bytes.items);
}

test "queue previews use upright colored labels and italic body only" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    _ = try ui.inbox.enqueue(std.testing.allocator, .steering, "keep-steer");
    _ = try ui.inbox.enqueue(std.testing.allocator, .follow_up, "keep-follow");
    try ui.draw();
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try screen.replay(ui.frame);
    try std.testing.expect(screen.visible("S ~ keep-steer"));
    try std.testing.expect(screen.visible("F ~ keep-follow"));
    const divider = theme.muted ++ " · " ++ theme.queue_body;
    try std.testing.expect(std.mem.find(u8, ui.frame, theme.reset ++ theme.tool_name ++ "S" ++ divider ++ "keep-steer" ++ theme.reset) != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, theme.reset ++ theme.accent ++ "F" ++ divider ++ "keep-follow" ++ theme.reset) != null);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, ui.frame, "\x1b[3m"));
    try std.testing.expect(!screen.visible("Steering pending"));
    try std.testing.expect(!screen.visible("#01"));
    try std.testing.expect(!screen.visible("#02"));
}

test "queue preview clips plain graphemes before styling and preserves the original input" {
    const t = std.testing;
    try text.initLocale();
    const raw = "中文e\u{301}X\t\r\n**raw**\x1b[2J";
    var entry = inbox_module.Preview{ .kind = .follow_up, .len = raw.len };
    @memcpy(entry.bytes[0..raw.len], raw);
    const prefix = theme.reset ++ theme.accent ++ "F";
    const body = prefix ++ theme.muted ++ " · " ++ theme.queue_body;
    const end = theme.reset ++ "\x1b[K";
    const Case = struct { cols: usize, expected: []const u8 };
    for ([_]Case{
        .{ .cols = 0, .expected = theme.reset ++ end },
        .{ .cols = 1, .expected = prefix ++ end },
        .{ .cols = 5, .expected = prefix ++ end },
        .{ .cols = 7, .expected = body ++ "中" ++ end },
        .{ .cols = 9, .expected = body ++ "中文e\u{301}" ++ end },
        .{ .cols = 80, .expected = body ++ "中文e\u{301}X   **raw**�[2J" ++ end },
    }) |case| {
        var out = std.Io.Writer.Allocating.init(t.allocator);
        defer out.deinit();
        try frame_renderer.putQueueLine(&out.writer, t.allocator, 1, &entry, case.cols);
        try t.expectEqualStrings(case.expected, out.written());
        try t.expectEqualStrings(raw, entry.text());
    }
}

test "queue preview styles stay local to the newest three messages on light backgrounds" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.connection.color_mode = .light;
    for ([_][]const u8{ "hidden-oldest", "second", "third", "fourth" }) |item|
        _ = try ui.inbox.enqueue(std.testing.allocator, .steering, item);
    _ = try ui.editor.insert("ordinary-draft");
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "hidden-oldest") == null);
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, ui.frame, "\x1b[3m"));
    try std.testing.expect(std.mem.find(u8, ui.frame, "\x1b[38;5;025mS\x1b[38;5;242m · \x1b[38;5;238m\x1b[3mfourth" ++ theme.reset) != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, theme.reset ++ " ordinary-draft") != null);
}

test "remote retry accepts steering while commands and compaction remain follow-up only" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .busy = true, .task_kind = .retry, .control_epoch = 6 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    try typeDraft(&ui, "new direction");
    for ([_]session_client.TaskKind{ .command, .compact }) |kind| {
        ui.remote_kind = kind;
        try ui.enqueueDraft(.steering);
        try std.testing.expect(fake.enqueues == 0 and ui.editor.bytes.items.len != 0);
    }
    ui.remote_kind = .retry;
    try ui.enqueueDraft(.steering);
    try std.testing.expect(fake.enqueues == 1 and fake.last_enqueue_kind == .steering and fake.last_enqueue_epoch == 6);
    try std.testing.expectEqualStrings("new direction", fake.text[0..fake.text_len]);
}

test "local join revokes a late stopped retry before displaying its terminal" {
    const Fixture = struct {
        fn fail(_: *anyopaque, _: std.mem.Allocator, _: p.Request, _: p.ModelSink) !p.Outcome {
            return .{ .failure = .{ .kind = .transport, .exhausted_pre_send = .pre_connect, .message = "fixture" } };
        }
    };
    for ([_]bool{ true, false }) |late_stop| {
        var config = core_config.Config{ .provider = .{ .base_url = "http://unused.invalid" }, .model = .{ .name = "test", .context_tokens = 32768, .protocol = .chat } };
        var cancel: p.Cancellation = .{};
        var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
        defer bridge.deinit();
        var fixture = AuthFixture{ .configured = true };
        var runtime = try r.Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &fixture, .call_fn = Fixture.fail }, .{ .context = &fixture, .schemas = &.{}, .prepare_fn = AuthFixture.prepare, .execute_fn = AuthFixture.execute }, bridge.host(), "");
        defer runtime.deinit();
        fixture.runtime = &runtime;
        var ui = fixtureUi(&bridge, &cancel);
        ui.connection = fixture.connection();
        defer ui.deinit();
        try ui.startPrompt(&runtime, "original", .prompt);
        const start = Io.Clock.awake.now(ui.io);
        while (!ui.job.done.load(.acquire)) {
            if (start.untilNow(ui.io, .awake).toMilliseconds() > 5000) return error.TestTimeout;
            try Io.sleep(ui.io, .fromMilliseconds(1), .awake);
        }
        try std.testing.expect(bridge.terminal.?.retry_available and runtime.canRetry());
        if (late_stop) cancel.cancel();
        try ui.finishReadyTask();
        try std.testing.expect(!ui.busy and bridge.terminal == null);
        if (!late_stop) {
            cancel.cancel();
            try ui.finishReadyTask(); // No owned task to revoke now.
        }
        try std.testing.expectEqual(!late_stop, runtime.canRetry());
        try std.testing.expect(ui.last_terminal.?.status == .failed);
        try std.testing.expectEqual(!late_stop, ui.last_terminal.?.retry_available);
        var guidance: usize = 0;
        for (ui.records.items) |record| guidance += std.mem.count(u8, record.body.items, "Use /retry");
        try std.testing.expectEqual(@as(usize, @intFromBool(!late_stop)), guidance);
    }
}

test "Enter steers a retry at the next safe point without changing its first request" {
    const Fixture = struct {
        calls: usize = 0,
        digest: [32]u8 = undefined,
        entered: std.atomic.Value(bool) = .init(false),
        release: std.atomic.Value(bool) = .init(false),
        fn wait(flag: *std.atomic.Value(bool)) !void {
            const io = std.testing.io;
            const start = Io.Clock.awake.now(io);
            while (!flag.load(.acquire)) {
                if (start.untilNow(io, .awake).toMilliseconds() > 5000) return error.TestTimeout;
                try Io.sleep(io, .fromMilliseconds(1), .awake);
            }
        }
        fn call(raw: *anyopaque, _: std.mem.Allocator, req: p.Request, _: p.ModelSink) !p.Outcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(req.wire.?, &digest, .{});
            switch (self.calls) {
                1 => {
                    self.digest = digest;
                    return .{ .failure = .{ .kind = .transport, .exhausted_pre_send = .pre_connect, .message = "fixture" } };
                },
                2 => {
                    try std.testing.expectEqualDeep(self.digest, digest);
                    self.entered.store(true, .release);
                    try wait(&self.release);
                },
                3 => {
                    const last = req.messages[req.messages.len - 1];
                    try std.testing.expect(last.role == .user);
                    try std.testing.expectEqualStrings("new direction", last.blocks[0].text);
                },
                else => return error.UnexpectedRequest,
            }
            return .{ .success = .{ .message = .{ .role = .assistant, .blocks = &.{.{ .text = "answer" }} }, .finish = .stop } };
        }
    };
    var config = core_config.Config{ .provider = .{ .base_url = "http://unused.invalid" }, .model = .{ .name = "test", .context_tokens = 32768, .protocol = .chat } };
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var f: Fixture = .{};
    var runtime = try r.Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &f, .call_fn = Fixture.call }, .{ .context = &f, .schemas = &.{}, .prepare_fn = AuthFixture.prepare, .execute_fn = AuthFixture.execute }, bridge.host(), "");
    defer runtime.deinit();
    var fixture = AuthFixture{ .runtime = &runtime, .configured = true };
    var ui = fixtureUi(&bridge, &cancel);
    ui.connection = fixture.connection();
    defer ui.deinit();
    defer f.release.store(true, .release);
    try ui.startPrompt(&runtime, "original", .prompt);
    try ui.complete();
    try std.testing.expect(runtime.canRetry());
    try ui.startHistoryTask(&runtime, .retry);
    try Fixture.wait(&f.entered);
    _ = try ui.editor.insert("new direction");
    try ui.parser.feed("\r", .{ .context = &ui, .emit_fn = Ui.key });
    try std.testing.expectEqual(@as(usize, 1), ui.inbox.snapshot().steering);
    f.release.store(true, .release);
    try ui.complete();
    try std.testing.expectEqual(r.Status.success, ui.last_terminal.?.status);
    try std.testing.expectEqual(@as(usize, 3), f.calls);
    try std.testing.expectEqual(@as(usize, 0), ui.inbox.snapshot().steering);
}

test "each scheduled connection retry draws exactly one notice with ordinal and delay" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    try ui.applyEvent(.{ .retry_progress = .{ .ordinal = 1, .delay_ms = 200 } }, false, true);
    try ui.applyEvent(.{ .retry_progress = .{ .ordinal = 2, .delay_ms = 500 } }, false, true);
    try ui.applyEvent(.{ .retry_progress = .{ .ordinal = 3, .delay_ms = 1000 } }, false, true);
    try ui.draw();
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try screen.replay(ui.frame);
    try std.testing.expectEqual(@as(usize, 1), screen.count("Connection retry 1/3 in 200 ms."));
    try std.testing.expectEqual(@as(usize, 1), screen.count("Connection retry 2/3 in 500 ms."));
    try std.testing.expectEqual(@as(usize, 1), screen.count("Connection retry 3/3 in 1000 ms."));
}

test "successful compaction leaves one blank row before the first tool" {
    for ([_]bool{ false, true }) |draw_start| for ([_]bool{ false, true }) |draw_result| {
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        ui.busy = true;
        ui.size.columns = if (draw_result) 64 else 120;
        var screen: @import("../tests/regular_screen.zig").Screen = .{ .columns = ui.size.columns };
        try ui.applyEvent(.{ .state = .compacting }, false, true);
        if (draw_start) try replayToolFrame(&ui, &screen);
        try ui.applyEvent(.{ .compacted = .{ .before = 1052223, .after = 595541 } }, false, true);
        if (draw_result) try replayToolFrame(&ui, &screen);
        try ui.applyEvent(.{ .tool_started = .{ .id = 1, .name = "bash" } }, false, true);
        try replayToolFrame(&ui, &screen);
        try expectBlankBetween(&screen, "separate.", "#01");

        try ui.applyEvent(.{ .tool_result = .{ .id = 1, .name = "bash", .result = .{ .text = "ok" } } }, false, true);
        try ui.toolCompleted(null, .{ .kind = .read, .label = "next.txt" }, .{ .text = "" }, false);
        try ui.applyEvent(.{ .finished = .{ .status = .success } }, false, true);
        try replayToolFrame(&ui, &screen);
        try std.testing.expectEqual(@as(usize, 1), screen.count("Context compacted:"));
        try expectBlankBetween(&screen, "separate.", "#01");
        try expectAdjacentRows(&screen, "#01", "#02");
    };
}

test "compaction status and result are visible in the conversation" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);

    try ui.applyEvent(.{ .state = .compacting }, false, true);
    try std.testing.expect(ui.compaction_active);
    var status = false;
    for (ui.records.items) |record| {
        if (std.mem.eql(u8, record.body.items, "Compacting context...")) status = true;
    }
    try std.testing.expect(status);

    try ui.applyEvent(.{ .compacted = .{ .before = 100, .after = 40 } }, false, true);
    try std.testing.expect(!ui.compaction_active);
    var compacted = false;
    for (ui.records.items) |record| {
        if (std.mem.startsWith(u8, record.body.items, "Context compacted:")) compacted = true;
    }
    try std.testing.expect(compacted);

    try ui.applyEvent(.{ .state = .compacting }, false, true);
    try ui.applyEvent(.{ .compaction_failed = .{ .err = error.InsufficientCompaction } }, false, true);
    try std.testing.expect(!ui.compaction_active);
    var failed = false;
    for (ui.records.items) |record| {
        if (std.mem.startsWith(u8, record.body.items, "Compaction did not reduce")) failed = true;
    }
    try std.testing.expect(failed);

    try ui.applyEvent(.{ .state = .compacting }, false, true);
    try ui.applyEvent(.{ .compaction_failed = .{ .err = error.CompactionImpossible } }, false, true);
    var impossible = false;
    for (ui.records.items) |record| {
        if (std.mem.startsWith(u8, record.body.items, "Nothing can be compacted")) impossible = true;
    }
    try std.testing.expect(impossible);

    try ui.applyEvent(.{ .compaction_skipped = .{ .reason = .recent } }, false, true);
    var skipped = false;
    for (ui.records.items) |record| {
        if (std.mem.startsWith(u8, record.body.items, "Automatic compaction skipped:")) skipped = true;
    }
    try std.testing.expect(skipped);
}

test "command composer hides the leading bang and restores it on cancel" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);

    try Ui.key(&ui, .{ .text = .{ .value = "!", .pasted = false } });
    try std.testing.expect(ui.command_mode);
    try std.testing.expectEqualStrings("", ui.editor.bytes.items);
    try Ui.key(&ui, .{ .text = .{ .value = "ls", .pasted = false } });
    try std.testing.expectEqualStrings("ls", ui.editor.bytes.items);
    try std.testing.expect(ui.command_mode);

    try Ui.key(&ui, .escape);
    try std.testing.expect(!ui.command_mode);
    try std.testing.expectEqualStrings("", ui.editor.bytes.items);

    try Ui.key(&ui, .{ .text = .{ .value = "!", .pasted = false } });
    try Ui.key(&ui, .backspace);
    try std.testing.expect(!ui.command_mode);

    try Ui.key(&ui, .{ .text = .{ .value = "!", .pasted = false } });
    try Ui.key(&ui, .delete);
    try std.testing.expect(!ui.command_mode);

    try Ui.key(&ui, .{ .text = .{ .value = "!", .pasted = false } });
    try Ui.key(&ui, .enter);
    try std.testing.expect(!ui.command_mode);
    try std.testing.expect(std.mem.find(u8, ui.notice.text, "Usage: !command") != null);
}

test "typed and explicitly submitted pasted multiline shell preserve raw bytes but never execute lossy input" {
    for ([_][]const u8{ "!printf one\nprintf two", "  !printf one\nprintf two" }) |script| for ([_]bool{ false, true }) |pasted| {
        var fake: FakeRemote = .{};
        var harness: UiFixture = .{};
        var ui = harness.init(&fake);
        defer harness.deinit(&ui);
        if (pasted) try ui.feedInput("\x1b[200~");
        try ui.feedInput(script);
        try ui.feedInput("\xff");
        if (pasted) try ui.feedInput("\x1b[201~");
        try ui.feedInput("\r");
        try std.testing.expect(fake.submits == 0 and ui.editor.paste_lossy);
        ui.wipeEditor();
        if (pasted) try ui.feedInput("\x1b[200~");
        try ui.feedInput(script);
        if (pasted) {
            try ui.feedInput("\x1b[201~\r");
            try std.testing.expect(fake.submits == 0 and ui.editor_pasted);
            try std.testing.expectEqualStrings(script, ui.editor.bytes.items);
        }
        try ui.feedInput("\r");
        try std.testing.expectEqual(@as(usize, 1), fake.submits);
        try std.testing.expectEqual(session_client.TaskKind.command, fake.last_submit_kind);
        try std.testing.expectEqualStrings(script, fake.text[0..fake.text_len]);
    };
}

test "command composer submits the hidden bang as a command task" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .control_epoch = 6 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);

    try Ui.key(&ui, .{ .text = .{ .value = "!", .pasted = false } });
    try Ui.key(&ui, .{ .text = .{ .value = "printf hi", .pasted = false } });
    try Ui.key(&ui, .enter);
    try std.testing.expectEqual(@as(usize, 1), fake.submits);
    try std.testing.expectEqual(session_client.TaskKind.command, fake.last_submit_kind);
    try std.testing.expectEqualStrings("!printf hi", fake.text[0..fake.text_len]);
    try std.testing.expect(!ui.command_mode);
    try std.testing.expectEqualStrings("", ui.editor.bytes.items);
}
