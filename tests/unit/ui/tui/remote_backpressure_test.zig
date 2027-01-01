test "remote delivery revokes pending proof on epoch takeover" {
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.admitDelivery(9, 1);
    try ui.draw();
    fake.snapshot.control_epoch = 2;
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
    try ui.resetSessionView(&fake.snapshot);
    ui.retryDeliveryAck();
    try std.testing.expectEqual(@as(u64, 0), ui.delivery_proven);
    try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
}
test "display admission leaves remote event queued while cancel input remains live" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .busy = true, .control_epoch = 1 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    var sequence: u64 = 1;
    while (sequence <= delivery_fence_capacity) : (sequence += 1) ui.admitDelivery(9, sequence);
    try std.testing.expect(ui.displayBackpressured());
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = "not consumed" });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = delivery_fence_capacity + 1;
    defer if (fake.item) |*item| item.deinit();
    try ui.pumpDisplay();
    try std.testing.expect(fake.item != null);
    try std.testing.expect(ui.bridgeEmpty());
    try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
    ui.urgent_draw = false;
    ui.clock_ms = ui.last_draw_ms + draw_interval_ms - 2;
    try std.testing.expectEqual(2, ui.nextWaitMs(false));
    try Ui.key(&ui, .cancel);
    try std.testing.expect(ui.stop_open);
    try Ui.key(&ui, .escape);
    try ui.draw();
    try std.testing.expect(ui.nextWaitMs(false) != 0);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(u64, delivery_fence_capacity), ui.delivery_acked);
    try std.testing.expectEqual(0, ui.nextWaitMs(false));
    try ui.pumpDisplay();
    try std.testing.expect(fake.item == null);
    try std.testing.expectEqual(@as(u64, delivery_fence_capacity + 1), ui.delivery_admitted);
    try std.testing.expect(ui.draft != null);
    try std.testing.expectEqualStrings("not consumed", ui.records.items[ui.draft.?].body.items);
    try ui.pumpDisplay();
    try std.testing.expectEqualStrings("not consumed", ui.records.items[ui.draft.?].body.items);
}
test "synchronizing remote view never paints an idle prompt or invents a running task" {
    var fake = FakeRemote{ .snapshot = .{ .available = false, .attached = true, .control_epoch = 1 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    ui.adoptRemoteActivity(&fake.snapshot);
    try std.testing.expect(!ui.busy and ui.remoteSynchronizing());
    try std.testing.expect(!ui.settingsIdle());
    const before = try ui.prepareComposer(arena.allocator(), ui.connection.current(), 79);
    try std.testing.expectEqualStrings("fixture@?:--% ⠋ ", before.decoration.plain);
    try typeDraft(&ui, "kept");
    try std.testing.expect(!try ui.remoteStart(fake.client(), .prompt, ui.editor.bytes.items));
    try std.testing.expectEqualStrings("kept", ui.editor.bytes.items);
    try std.testing.expectEqual(@as(usize, 0), fake.submits);
    try std.testing.expectEqualStrings("Synchronizing session; draft kept", ui.notice.text);
    ui.dirty = false;
    fake.snapshot.available = true;
    ui.adoptRemoteActivity(&fake.snapshot);
    try std.testing.expect(ui.dirty and !ui.busy and !ui.remoteSynchronizing());
    try std.testing.expectEqualStrings("Ready", ui.notice.text);
    const after = try ui.prepareComposer(arena.allocator(), ui.connection.current(), 79);
    try std.testing.expectEqualStrings("fixture@?:--%> ", after.decoration.plain);
}
test "replayed terminal never acquires current quota even after a deferred notice" {
    const Source = enum { baseline, catchup, live };
    const Amount = @import("../core/quota.zig").Amount;
    for ([_]Source{ .baseline, .catchup, .live }) |source| {
        for ([_]bool{ false, true }) |postpone| {
            var fake: FakeRemote = .{ .quota = .{ .provider = .deepseek, .status = .ready, .cny = try Amount.parse("17.20") } };
            var harness: UiFixture = .{};
            var ui = harness.init(&fake);
            defer harness.deinit(&ui);
            var event = try session_client.ownEvent(std.testing.allocator, 1, .{ .finished = .{ .status = .success, .duration_ms = 25 } });
            event.history_replay = source == .baseline;
            event.terminal_predates_watch = source == .catchup;
            if (source != .baseline) {
                event.delivery_epoch = 1;
                event.delivery_sequence = 2;
            }
            fake.item = event;
            try ui.pumpRemote();
            var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
            if (postpone) ui.allocator = failing.allocator();
            try ui.finishReadyTask();
            try std.testing.expectEqual(postpone, ui.terminal_notice_pending != null);
            ui.allocator = std.testing.allocator;
            fake.quota.cny = try Amount.parse("3.00");
            ui.retryTerminalNotice();
            try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
            const record = ui.records.items[0];
            try std.testing.expectEqual(@as(?u64, 25), record.notice_duration_ms);
            try std.testing.expectEqual(source == .live, record.notice_completed_at != null);
            if (source == .live) try std.testing.expectEqualStrings("¥17.20", record.notice_quota.?) else try std.testing.expect(record.notice_quota == null);

            // Replayed terminals must not suppress the next genuinely live completion.
            fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .finished = .{ .status = .success, .duration_ms = 9 } });
            try ui.pumpDisplay();
            try ui.finishReadyTask();
            try std.testing.expectEqual(@as(usize, 2), ui.records.items.len);
            try std.testing.expectEqualStrings("¥3.00", ui.records.items[1].notice_quota.?);
        }
    }
}

test "terminal notice OOM backpressures buffered remote terminals and local launches" {
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    var items = [_]session_client.Item{
        try session_client.ownEvent(std.testing.allocator, 1, .{ .finished = .{ .status = .failed, .detail = error.TestFirstTerminal } }),
        try session_client.ownEvent(std.testing.allocator, 1, .{ .finished = .{ .status = .failed, .detail = error.TestSecondTerminal } }),
    };
    defer for (items[fake.buffered_index..]) |*item| item.deinit();
    for (&items, 1..) |*item, sequence| {
        item.delivery_epoch = 9;
        item.delivery_sequence = @intCast(sequence);
    }
    fake.buffered_items = &items;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    ui.allocator = failing.allocator();
    try ui.pumpDisplay();
    try std.testing.expectEqual(@as(usize, 1), fake.buffered_index);
    try std.testing.expect(ui.terminal_notice_pending != null and ui.terminal_delivery != null);
    try std.testing.expectEqual(error.TestFirstTerminal, ui.last_terminal.?.detail.?);
    try std.testing.expectEqual(@as(u64, 0), ui.delivery_admitted);
    try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
    ui.retryTerminalNotice();
    try ui.pumpDisplay();
    try std.testing.expect(ui.terminal_notice_pending != null);
    try std.testing.expectEqual(@as(usize, 1), fake.buffered_index);
    try std.testing.expectEqual(@as(u64, 0), ui.delivery_admitted);
    // A blocked notice must not turn the next buffered item into a busy loop.
    const retry_ms = ui.nextWaitMs(false);
    try std.testing.expect(retry_ms > 0 and retry_ms <= 16);
    for ([_][]const u8{ "ordinary draft", "!echo keep", "/compact" }) |draft| {
        ui.wipeEditor();
        try typeDraft(&ui, draft);
        try ui.submit();
        try std.testing.expectEqualStrings(draft, ui.editor.bytes.items);
        try std.testing.expectEqual(@as(usize, 0), fake.submits);
    }
    ui.allocator = std.testing.allocator;
    ui.retryTerminalNotice();
    try std.testing.expect(ui.terminal_notice_pending == null);
    try std.testing.expectEqual(0, ui.nextWaitMs(false));
    try ui.pumpDisplay();
    try std.testing.expectEqual(@as(usize, 2), fake.buffered_index);
    try ui.pumpDisplay();
    try std.testing.expectEqual(error.TestSecondTerminal, ui.last_terminal.?.detail.?);
    try std.testing.expectEqual(@as(usize, 2), ui.records.items.len);
    try std.testing.expect(std.mem.find(u8, ui.records.items[0].body.items, "TestFirstTerminal") != null);
    try std.testing.expect(std.mem.find(u8, ui.records.items[1].body.items, "TestSecondTerminal") != null);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(u64, 2), fake.ack_sequence);

    var local_cancel: p.Cancellation = .{};
    var local_bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &local_cancel);
    defer local_bridge.deinit();
    var local = fixtureUi(&local_bridge, &local_cancel);
    defer local.deinit();
    _ = try local.inbox.enqueue(std.testing.allocator, .follow_up, "retained lease");
    local.terminal_notice_pending = .{ .result = .{ .status = .failed, .detail = error.TestFirstTerminal } };
    try local.dispatchNext();
    try std.testing.expectEqual(@as(usize, 1), local.queueSnapshot().follow_up);
    try std.testing.expect(!local.busy and local.future == null);
}
test "remote display drains a bounded batch without polling empty pages or settling queued output" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .busy = true, .control_epoch = 4 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    var items: [72]session_client.Item = undefined;
    var initialized: usize = 0;
    defer for (items[fake.buffered_index..initialized]) |*item| item.deinit();
    for (0..70) |index| {
        items[index] = try session_client.ownEvent(std.testing.allocator, 4, .{ .text = "x" });
        initialized += 1;
    }
    const body: [70]u8 = @splat('x');
    const blocks = [_]p.Block{.{ .text = &body }};
    items[70] = try session_client.ownEvent(std.testing.allocator, 4, .{ .assistant_committed = &blocks });
    initialized += 1;
    items[71] = try session_client.ownEvent(std.testing.allocator, 4, .{ .finished = (session_client.Terminal{ .status = .success }).toRuntime() });
    initialized += 1;
    fake.buffered_items = &items;
    // The owner has already finished, but queued live events still own display.
    fake.snapshot.busy = false;
    try ui.pumpDisplay();
    try std.testing.expectEqual(@as(usize, 64), fake.buffered_index);
    try std.testing.expectEqual(@as(usize, 64), ui.records.items[ui.draft.?].body.items.len);
    try std.testing.expectEqual(@as(usize, 0), fake.empty_polls);
    try std.testing.expect(ui.busy and ui.last_terminal == null);
    try std.testing.expectEqual(@as(u8, 0), ui.remote_idle_ticks);
    try ui.pumpDisplay();
    try std.testing.expectEqual(@as(usize, 72), fake.buffered_index);
    try std.testing.expectEqual(@as(usize, 0), fake.empty_polls);
    try ui.complete();
    try std.testing.expectEqual(r.Status.success, ui.last_terminal.?.status);
    try std.testing.expect(!ui.busy);
    try std.testing.expectEqualStrings(&body, ui.records.items[ui.records.items.len - 1].body.items);
    // One empty tick makes just one adapter poll, not 64 synchronous RPCs.
    try ui.pumpDisplay();
    try std.testing.expectEqual(@as(usize, 1), fake.empty_polls);
}
test "remote deinit detaches and never cancels or clears the daemon task" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .busy = true, .control_epoch = 4 } };
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = remoteUi(&fake, &bridge, &cancel);
    try std.testing.expect(ui.busy);
    try std.testing.expectEqual(@as(u64, 4), ui.remote_epoch);
    ui.deinit();
    try std.testing.expectEqual(@as(usize, 1), fake.detaches);
    try std.testing.expectEqual(@as(usize, 0), fake.cancels);
    try std.testing.expectEqual(@as(usize, 0), fake.cancel_clears);
}
test "remote submit is sent once and a rejected submit keeps the draft and starts nothing" {
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    try typeDraft(&ui, "hello");
    fake.submit_failure = error.Transport;
    try ui.submit();
    try std.testing.expectEqual(@as(usize, 1), fake.submits);
    try std.testing.expect(!ui.busy and ui.future == null);
    try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);
    try std.testing.expectEqualStrings("hello", ui.editor.bytes.items);
    try std.testing.expectEqualStrings("Transport", ui.notice.text);

    fake.submit_failure = null;
    try ui.submit();
    // Exactly one accepted request: no implicit retry of the rejected one.
    try std.testing.expectEqual(@as(usize, 2), fake.submits);
    try std.testing.expectEqual(@as(u64, 1), fake.last_submit_epoch);
    try std.testing.expectEqual(session_client.TaskKind.prompt, fake.last_submit_kind);
    try std.testing.expectEqualStrings("hello", fake.text[0..fake.text_len]);
    try std.testing.expect(ui.busy and ui.remote_kind == .prompt);
    try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
    try std.testing.expectEqualStrings("hello", ui.records.items[0].body.items);
    try std.testing.expectEqual(@as(usize, 1), ui.input_history.entries.items.len);
    try std.testing.expectEqual(@as(usize, 0), ui.editor.bytes.items.len);
}
test "remote approval binds the epoch that displayed it and bypasses the local bridge" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .control_epoch = 6 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    fake.item = try session_client.ownEvent(std.testing.allocator, 6, .{ .permission = .{ .id = 11, .tool_name = "bash", .description = "rm -rf build" } });
    try ui.pumpRemote();
    try drainBridge(&ui);
    try std.testing.expect(ui.permission != null);
    try std.testing.expectEqual(@as(u64, 6), ui.permission.?.epoch);
    // Approvals are backend-owned: the local Bridge must not hold a pending id.
    try std.testing.expect(ui.bridge.pending == null);
    ui.decidePermission(.deny, false);
    try std.testing.expectEqual(@as(usize, 1), fake.approvals);
    try std.testing.expectEqual(@as(u64, 6), fake.last_approve_epoch);
    try std.testing.expectEqual(@as(u64, 11), fake.last_approve_id);
    try std.testing.expect(ui.permission == null);
}
test "configure success adopts current context and keeps later runtime updates" {
    try text.initLocale();
    const Case = struct { context: ?r.ContextSnapshot, named: bool };
    const cases = [_]Case{
        .{ .context = .{ .tokens = 77, .limit = 100 }, .named = false },
        .{ .context = .{ .tokens = 0, .limit = 100 }, .named = true },
        .{ .context = .{ .tokens = 0, .limit = 100, .known = false }, .named = false },
        .{ .context = null, .named = true },
    };
    const old: ?r.ContextSnapshot = .{ .tokens = 25, .limit = 100 };
    for ([_]bool{ false, true }) |asynchronous| {
        for (cases) |case| {
            var actions: FakeAsync = .{};
            defer actions.deinit();
            var cancel: p.Cancellation = .{};
            var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
            defer bridge.deinit();
            var fixture: AuthFixture = .{ .initial_context = old, .context_after_save = case.context, .available_after_save = true };
            var ui = fixtureUi(&bridge, &cancel);
            defer ui.deinit();
            ui.connection = fixture.connection();
            ui.connection.configure_provider_fn = AuthFixture.configureProvider;
            if (asynchronous) ui.connection.async_actions = actions.channel();
            var screen: @import("../tests/regular_screen.zig").Screen = .{};
            try expectConfigureContextDraw(&ui, &screen, old);

            const provider: ?core_config.providers.Id = if (case.named) .deepseek else null;
            ui.beginSecret(provider);
            const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
            try ui.parser.feed("\x1b[200~sk-fixture-secret\x1b[201~", sink);
            try ui.parser.feed("\rsecret-tail", sink);
            if (asynchronous) {
                try std.testing.expect(ui.secret_mode and ui.secret.len == 0 and ui.hasAsync(.configure));
                try std.testing.expectEqualDeep(old, ui.display.context);
                try std.testing.expectEqual(@as(usize, 1), actions.next);
                const request = actions.requests[0].?;
                try std.testing.expectEqual(provider, request.action.configure.provider);
                try std.testing.expectEqualStrings("sk-fixture-secret", request.action.configure.key);
                // The owner publishes before the receipt; neither admission nor a
                // pending draw may replace the old display prematurely.
                fixture.initial_context = case.context;
                fixture.configured = true;
                if (case.context == null) {
                    // A canceled pasted-secret modal can still receive success.
                    try ui.parser.feed("\x03", sink);
                    try std.testing.expect(!ui.secret_mode and ui.secret_quarantine);
                }
                try ui.draw();
                try screen.replay(ui.frame);
                try std.testing.expectEqualDeep(old, ui.display.context);
                testAcknowledgeFullFrame(&ui);
                actions.complete(.none, null, false);
                ui.pumpAsync();
            } else try std.testing.expectEqual(@as(usize, 1), fixture.saves);

            // This assertion precedes draw: only a successful save/receipt adopts
            // the freshly published owner snapshot, including null or unknown.
            try std.testing.expectEqualDeep(case.context, ui.display.context);
            try std.testing.expect(configured(ui.connection.current()));
            try std.testing.expect(!ui.secret_mode and !ui.secret_quarantine and !ui.parser.secret);
            try std.testing.expect(ui.parser.stop_feed and ui.secret_provider == null);
            try std.testing.expectEqualStrings("", ui.editor.bytes.items);
            for (ui.secret.bytes) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
            try std.testing.expect(publishedNotice(&ui, if (case.named) "Key saved locally" else "Saved locally. Send a message to connect."));
            try expectConfigureContextDraw(&ui, &screen, case.context);

            const host = bridge.host();
            const later = r.ContextSnapshot{ .tokens = 31, .limit = 200 };
            try host.emit_fn(host.context, .{ .context_snapshot = later }, &cancel);
            try drainBridge(&ui);
            try std.testing.expectEqualDeep(@as(?r.ContextSnapshot, later), ui.display.context);
            ui.display.seed(fixture.initial_context);
            try expectConfigureContextDraw(&ui, &screen, later);

            // A completed request makes the estimate equal to its report.
            const usage = r.ContextSnapshot{ .tokens = 86, .limit = 200, .estimated = 86 };
            try host.emit_fn(host.context, .{ .usage = .{ .purpose = .normal, .protocol = .chat, .value = .{ .total_tokens = 86 } } }, &cancel);
            try drainBridge(&ui);
            try std.testing.expectEqualDeep(@as(?r.ContextSnapshot, usage), ui.display.context);
            ui.display.seed(fixture.initial_context);
            try expectConfigureContextDraw(&ui, &screen, usage);
        }
    }
}
test "failed or obsolete configure leaves the seeded context unchanged" {
    try text.initLocale();
    const old: ?r.ContextSnapshot = .{ .tokens = 25, .limit = 100 };
    const changed: ?r.ContextSnapshot = .{ .tokens = 77, .limit = 100 };
    // Local failure, rejected receipt, and superseded receipt respectively.
    for (0..3) |mode| {
        var actions: FakeAsync = .{};
        defer actions.deinit();
        var cancel: p.Cancellation = .{};
        var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
        defer bridge.deinit();
        var fixture: AuthFixture = .{ .initial_context = old, .context_after_save = changed, .fail = true };
        var ui = fixtureUi(&bridge, &cancel);
        defer ui.deinit();
        ui.connection = fixture.connection();
        if (mode != 0) ui.connection.async_actions = actions.channel();
        var screen: @import("../tests/regular_screen.zig").Screen = .{};
        try expectConfigureContextDraw(&ui, &screen, old);
        ui.beginSecret(null);
        // Deliberately make current() differ, so even an accidental refresh on
        // a failure or an obsolete receipt is observable.
        fixture.initial_context = changed;
        const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
        try ui.parser.feed("sk-fixture-secret\r", sink);
        if (mode != 0) {
            try std.testing.expectEqualDeep(old, ui.display.context);
            actions.complete(.none, if (mode == 1) error.FixtureSaveFailed else null, mode == 2);
            ui.pumpAsync();
            try std.testing.expect(!ui.hasAsync(.configure));
        }
        try std.testing.expectEqualDeep(old, ui.display.context);
        try std.testing.expect(!publishedNotice(&ui, "Saved locally"));
        if (mode == 2) {
            try std.testing.expect(ui.secret_mode); // Obsolete receipts do not close the modal.
            ui.endSecret();
        } else {
            try std.testing.expect(!ui.secret_mode);
            try std.testing.expectEqualStrings("Save credential (~/.thin/config.json): FixtureSaveFailed", ui.notice.text);
        }
        try expectConfigureContextDraw(&ui, &screen, old);
    }
}
test "async effort completion flashes for five seconds" {
    var fixture: SelectionFixture = .{ .effort = .low };
    defer fixture.deinit();
    var actions: FakeAsync = .{};
    defer actions.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    ui.connection.async_actions = actions.channel();
    try std.testing.expect(ui.beginAsync(.cycle_effort, .effort) != null);
    ui.clock_ms = 100;
    actions.complete(.{ .effort = .high }, null, false);
    ui.pumpAsync();
    try std.testing.expectEqual(shared.ReasoningEffort.high, ui.effort_flash.?.level);
    try std.testing.expectEqual(@as(u64, 5100), ui.effort_flash.?.until_ms);
    ui.clock_ms = 5099;
    ui.expireEffortFlash();
    try std.testing.expect(ui.effort_flash != null);
    ui.clock_ms = 5100;
    ui.expireEffortFlash();
    try std.testing.expect(ui.effort_flash == null);
}
test "multiple reserved async records survive intervening display records" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .control_epoch = 6 } };
    var actions: FakeAsync = .{};
    defer actions.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initAsync(&fake, &actions);
    defer harness.deinit(&ui);
    for (0..4) |_| {
        try ui.reserveRecord();
        const ticket = try FakeAsync.start(&actions, 6, .{ .submit = .{ .kind = .prompt, .text = "reserved" } });
        var record = Record{ .kind = .user };
        try record.append(std.testing.allocator, "reserved");
        _ = ui.async_pending.append(.{
            .ticket = ticket,
            .purpose = .submit,
            .original_editor = try std.testing.allocator.dupe(u8, ""),
            .editor_revision = 0,
            .epoch = 6,
            .permission_id = null,
            .previous_effort = ui.connection.current().reasoning_effort,
            .settings_generation = 0,
            .stop_instance = 0,
            .record = record,
        });
        _ = try ui.add(.notice, "intervening event");
    }
    for (0..4) |_| {
        actions.complete(.none, null, false);
        ui.pumpAsync();
    }
    try std.testing.expectEqual(@as(usize, 8), ui.records.items.len);
    try std.testing.expectEqual(@as(usize, 8), ui.record_index.count());
    for (ui.records.items, 0..) |record, index| try std.testing.expectEqual(index, ui.record_index.get(record.id).?);
}
test "busy async effort preserves same batch draft through late completion" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .busy = true, .control_epoch = 6 } };
    var actions: FakeAsync = .{};
    defer actions.deinit();
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = remoteUi(&fake, &bridge, &cancel);
    defer ui.deinit();
    ui.connection.async_actions = actions.channel();
    ui.busy = true;
    ui.mode = .calling_model;
    ui.future = ui.io.async(struct {
        fn noop() void {}
    }.noop, .{});
    const body = try ui.add(.assistant, "streaming body");
    const tool = try ui.add(.tool, "tool body");
    ui.draft = body;
    const host = bridge.host();
    try host.emit_fn(host.context, .{ .context_snapshot = .{ .tokens = 12, .limit = 32768 } }, &cancel);
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("\x1b[Z/model rejected-busy\r", sink);
    try std.testing.expectEqualStrings("/model rejected-busy", ui.editor.bytes.items);
    try std.testing.expectEqualStrings("Only ordinary conversation text can be queued", ui.notice.text);
    try std.testing.expectEqual(@as(usize, 3), ui.records.items.len);
    try std.testing.expect(ui.records.items[2].kind == .notice);
    try std.testing.expectEqual(NoticeLevel.warning, ui.records.items[2].notice_level);
    try std.testing.expectEqualStrings("Only ordinary conversation text can be queued", ui.records.items[2].body.items);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(@as(usize, 1), screen.count("Only ordinary conversation text can be queued"));
    try std.testing.expectEqual(@as(?usize, body), ui.draft);
    try std.testing.expectEqual(@as(usize, 1), actions.next);
    try std.testing.expect(actions.requests[0].?.action == .cycle_effort);
    try std.testing.expect(ui.hasAsync(.effort));
    try std.testing.expectEqual(@as(usize, 0), fake.submits);
    try std.testing.expectEqual(@as(usize, 0), fake.enqueues);
    const revision = ui.editor_revision;
    // A second shortcut is not admitted while the first ticket is outstanding.
    ui.cycleEffort();
    try std.testing.expectEqual(@as(usize, 1), actions.next);
    actions.complete(.{ .effort = .high }, null, false);
    ui.pumpAsync();
    try std.testing.expect(!ui.hasAsync(.effort));
    try std.testing.expectEqual(@as(usize, 3), ui.records.items.len);
    try std.testing.expectEqualStrings("/model rejected-busy", ui.editor.bytes.items);
    try std.testing.expectEqual(revision, ui.editor_revision);
    try std.testing.expect(ui.busy and ui.future != null);
    try std.testing.expectEqual(@as(?r.State, .calling_model), ui.mode);
    try std.testing.expectEqual(@as(?usize, body), ui.draft);
    try std.testing.expectEqualStrings("streaming body", ui.records.items[body].body.items);
    try std.testing.expectEqualStrings("tool body", ui.records.items[tool].body.items);
    var item = bridge.pop().?;
    item.deinit();
    // Actual task completion joins the future; it must not consume the draft.
    fake.snapshot.busy = false;
    try ui.complete();
    try std.testing.expect(!ui.busy and ui.future == null);
    try std.testing.expectEqualStrings("/model rejected-busy", ui.editor.bytes.items);
    try std.testing.expectEqual(revision, ui.editor_revision);
    try ui.parser.feed("!", sink);
    try std.testing.expectEqualStrings("/model rejected-busy!", ui.editor.bytes.items);
}
test "async input barrier remains for submit and effort guards" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .control_epoch = 6 } };
    var actions: FakeAsync = .{};
    defer actions.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initAsync(&fake, &actions);
    defer harness.deinit(&ui);
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    ui.busy = true;
    try ui.parser.feed("\x1b[200~\x1b[Z", sink);
    try std.testing.expectEqual(@as(usize, 0), actions.next);
    try ui.parser.feed("\x1b[201~\x1b[Z", sink);
    try std.testing.expectEqual(@as(usize, 0), actions.next);
    ui.wipeEditor();
    ui.secret_mode = true;
    ui.cycleEffort();
    try std.testing.expectEqual(@as(usize, 0), actions.next);
    ui.secret_mode = false;
    ui.secret_quarantine = true;
    try ui.parser.feed("\x1b[Z", sink);
    try std.testing.expectEqual(@as(usize, 0), actions.next);
    ui.secret_quarantine = false;
    ui.busy = false;
    try ui.parser.feed("hello\rdiscarded", sink);
    try std.testing.expectEqual(@as(usize, 1), actions.next);
    try std.testing.expect(actions.requests[0].?.action == .submit);
    try std.testing.expectEqualStrings("hello", ui.editor.bytes.items);
    try std.testing.expect(ui.parser.stop_feed);
}
