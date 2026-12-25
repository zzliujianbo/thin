test "async submit queues behind an effort probe without dropping Enter" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .control_epoch = 6 } };
    var actions: FakeAsync = .{};
    defer actions.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initAsync(&fake, &actions);
    defer harness.deinit(&ui);
    try std.testing.expect(ui.beginAsync(.cycle_effort, .effort) != null);
    try typeDraft(&ui, "after probe");
    try ui.submit();
    try std.testing.expectEqual(@as(usize, 2), actions.next);
    try std.testing.expectEqualStrings("after probe", actions.requests[1].?.action.submit.text);
    actions.complete(.none, error.ThinkingCapabilitiesUnknown, false);
    ui.pumpAsync();
    actions.complete(.none, null, false);
    ui.pumpAsync();
    try std.testing.expect(ui.busy);
    try std.testing.expectEqual(@as(usize, 2), ui.records.items.len);
    var users: usize = 0;
    var warnings: usize = 0;
    for (ui.records.items) |record| switch (record.kind) {
        .user => {
            users += 1;
            try std.testing.expectEqualStrings("after probe", record.body.items);
        },
        .notice => {
            warnings += 1;
            try std.testing.expectEqual(NoticeLevel.warning, record.notice_level);
            try std.testing.expect(std.mem.find(u8, record.body.items, "No known thinking levels for this selection.") != null);
        },
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 1), users);
    try std.testing.expectEqual(@as(usize, 1), warnings);
    try std.testing.expectEqual(@as(usize, 1), ui.input_history.entries.items.len);
    try std.testing.expectEqualStrings("after probe", ui.input_history.entries.items[0]);
}
test "late cancel acknowledgements do not overwrite the terminal result" {
    for ([_]bool{ false, true }) |clear| {
        var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .busy = true, .control_epoch = 6 } };
        var actions: FakeAsync = .{};
        defer actions.deinit();
        var harness: UiFixture = .{};
        var ui = harness.initAsync(&fake, &actions);
        defer harness.deinit(&ui);
        try std.testing.expect(ui.beginAsync(if (clear) .{ .cancel_clear = 1 } else .cancel, if (clear) .cancel_clear else .cancel) != null);
        ui.last_terminal = .{ .status = .canceled, .detail = error.Canceled };
        ui.busy = false;
        ui.setNotice(.quiet, "Task canceled");
        actions.complete(.none, null, false);
        ui.pumpAsync();
        try std.testing.expectEqualStrings("Task canceled", ui.notice.text);
    }
}
test "late cancel receipt cannot retire another ticket's identical waiting hint" {
    var fake = FakeRemote{};
    var actions: FakeAsync = .{};
    defer actions.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initAsync(&fake, &actions);
    defer harness.deinit(&ui);
    const first = ui.beginAsync(.cancel, .cancel).?.waiting_event.?;
    const next = ui.beginAsync(.{ .confirming = true }, .open_stop).?.waiting_event.?;
    try std.testing.expect(first != next);
    actions.complete(.none, null, false);
    ui.pumpAsync();
    try std.testing.expect(ui.notice.kind == .waiting and ui.notice.event == next);
    try std.testing.expectEqualStrings(pending_session_notice, ui.notice.text);
    try std.testing.expect(ui.hasAsync(.open_stop));
}

test "async metadata errors retain the actionable synchronous notice" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .control_epoch = 6 } };
    var actions: FakeAsync = .{};
    defer actions.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initAsync(&fake, &actions);
    defer harness.deinit(&ui);
    try std.testing.expect(ui.beginAsync(.refresh_models, .refresh) != null);
    actions.complete(.none, error.NoOfficialProvider, false);
    ui.pumpAsync();
    try std.testing.expectEqualStrings("NoOfficialProvider", ui.notice.text);
    try std.testing.expect(ui.beginAsync(.cycle_effort, .effort) != null);
    actions.complete(.none, error.ThinkingCapabilitiesLoading, false);
    ui.pumpAsync();
    try std.testing.expectEqualStrings("Loading thinking levels. Try again shortly.", ui.notice.text);
}
test "async submit commits once after receipt and preserves newer draft" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .control_epoch = 6 } };
    var actions: FakeAsync = .{};
    defer actions.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initAsync(&fake, &actions);
    defer harness.deinit(&ui);
    try typeDraft(&ui, "first prompt");
    try std.testing.expect(!try ui.remoteStart(fake.client(), .prompt, ui.editor.bytes.items));
    try std.testing.expectEqual(@as(usize, 0), fake.submits);
    try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);
    try std.testing.expectEqual(@as(usize, 0), ui.input_history.entries.items.len);
    try std.testing.expect(!ui.busy);
    try std.testing.expect(ui.presentationWaiting());
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const pending_composer = try ui.prepareComposer(arena.allocator(), ui.connection.current(), 79);
    try std.testing.expectEqualStrings("fixture@?:--% ⠋ ", pending_composer.decoration.plain);
    ui.wipeEditor();
    try typeDraft(&ui, "new draft");
    try std.testing.expectEqualStrings("first prompt", actions.requests[0].?.action.submit.text);
    actions.complete(.none, null, false);
    ui.pumpAsync();
    ui.pumpAsync();
    try std.testing.expect(!ui.presentationWaiting());
    try std.testing.expect(ui.busy);
    try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
    try std.testing.expectEqualStrings("first prompt", ui.records.items[0].body.items);
    try std.testing.expectEqual(@as(usize, 1), ui.input_history.entries.items.len);
    try std.testing.expectEqualStrings("new draft", ui.editor.bytes.items);
}
test "async refresh failure survives urgent approve success after notice OOM" {
    var fake = FakeRemote{};
    var actions: FakeAsync = .{};
    defer actions.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initAsync(&fake, &actions);
    defer harness.deinit(&ui);
    ui.inject_epoch = 1;
    try ui.applyEvent(.{ .permission = .{ .id = 42, .tool_name = "bash", .description = "preview" } }, false, true);
    try std.testing.expect(ui.beginAsync(.refresh_models, .refresh) != null);
    ui.decidePermission(.deny, false);
    try std.testing.expect(ui.hasAsync(.approve));
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    ui.allocator = failing.allocator();
    actions.complete(.none, error.NoOfficialProvider, false);
    ui.pumpAsync();
    try std.testing.expect(ui.notice.delivery == .retry);
    const failure_event = ui.notice.event;
    try std.testing.expectEqual(NoticeLevel.warning, ui.notice.kind.level());
    ui.allocator = std.testing.allocator;
    actions.complete(.none, null, false);
    ui.pumpAsync();
    try std.testing.expectEqual(failure_event, ui.notice.event);
    try std.testing.expectEqualStrings("NoOfficialProvider", ui.notice.text);
    try std.testing.expect(!ui.hasAsync(.refresh) and !ui.hasAsync(.approve));
    ui.observeAdvisories();
    try std.testing.expect(ui.notice.delivery == .published);
    try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
    try std.testing.expectEqual(NoticeLevel.warning, ui.records.items[0].notice_level);
    try std.testing.expectEqualStrings("NoOfficialProvider", ui.records.items[0].body.items);
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
}
test "async acceptance preserves identical text that was cleared and retyped" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .control_epoch = 6 } };
    var actions: FakeAsync = .{};
    defer actions.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initAsync(&fake, &actions);
    defer harness.deinit(&ui);
    try typeDraft(&ui, "repeat this");
    try std.testing.expect(!try ui.remoteStart(fake.client(), .prompt, ui.editor.bytes.items));
    try Ui.key(&ui, .clear);
    try Ui.key(&ui, .{ .text = .{ .value = "repeat this", .pasted = false } });
    actions.complete(.none, null, false);
    ui.pumpAsync();
    try std.testing.expectEqualStrings("repeat this", ui.editor.bytes.items);
    try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
}
test "async rejected and obsolete submissions keep draft without publishing history" {
    const Case = struct { obsolete: bool, failure: ?anyerror };
    for ([_]Case{
        .{ .obsolete = false, .failure = error.Rejected },
        .{ .obsolete = true, .failure = null },
        .{ .obsolete = true, .failure = error.Rejected },
    }) |case| {
        var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .control_epoch = 6 } };
        var actions: FakeAsync = .{};
        defer actions.deinit();
        var harness: UiFixture = .{};
        var ui = harness.initAsync(&fake, &actions);
        defer harness.deinit(&ui);
        try typeDraft(&ui, "keep this");
        try std.testing.expect(!try ui.remoteStart(fake.client(), .prompt, ui.editor.bytes.items));
        actions.complete(.none, case.failure, case.obsolete);
        ui.pumpAsync();
        try std.testing.expectEqualStrings("keep this", ui.editor.bytes.items);
        try std.testing.expectEqual(@as(usize, if (case.obsolete) 0 else 1), ui.records.items.len);
        if (!case.obsolete) {
            try std.testing.expectEqual(Kind.notice, ui.records.items[0].kind);
            try std.testing.expectEqual(NoticeLevel.failure, ui.records.items[0].notice_level);
            try std.testing.expect(std.mem.find(u8, ui.records.items[0].body.items, "keep this") == null);
        }
        try std.testing.expectEqual(@as(usize, 0), ui.input_history.entries.items.len);
        try std.testing.expectEqual(@as(usize, 0), fake.submits);
        try std.testing.expect(ui.last_terminal == null);
        try std.testing.expect(!ui.normalAsyncPending());
        try std.testing.expect(!ui.busy);
    }
}
test "authoritative baseline replaces accepted user echo without erasing a new draft" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .control_epoch = 6 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    _ = try ui.add(.notice, "startup banner");
    try std.testing.expect(try ui.remoteStart(fake.client(), .prompt, "accepted prompt"));
    try typeDraft(&ui, "next draft");
    var item = try session_client.ownEvent(std.testing.allocator, 6, .{ .user_committed = .{ .id = 1, .text = "accepted prompt" } });
    item.history_reset = true;
    item.history_display_reset = true;
    item.history_replay = true;
    fake.item = item;
    try ui.pumpDisplay();
    try std.testing.expectEqual(@as(usize, 2), ui.records.items.len);
    try std.testing.expectEqualStrings("startup banner", ui.records.items[0].body.items);
    try std.testing.expectEqualStrings("accepted prompt", ui.records.items[1].body.items);
    try std.testing.expectEqual(@as(usize, 1), ui.input_history.entries.items.len);
    try std.testing.expectEqualStrings("next draft", ui.editor.bytes.items);
}
test "async queue reply does not block body delivery or erase typeahead" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .busy = true, .control_epoch = 6 } };
    var actions: FakeAsync = .{};
    defer actions.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initAsync(&fake, &actions);
    defer harness.deinit(&ui);
    try typeDraft(&ui, "queued message");
    try ui.enqueueDraft(.steering);
    try std.testing.expectEqual(@as(usize, 0), fake.enqueues);
    ui.wipeEditor();
    try typeDraft(&ui, "typeahead");
    fake.item = try session_client.ownEvent(std.testing.allocator, 6, .{ .text = "live body" });
    try ui.pumpDisplay();
    try std.testing.expect(ui.draft != null);
    try std.testing.expectEqualStrings("live body", ui.records.items[ui.draft.?].body.items);
    actions.complete(.none, null, false);
    ui.pumpAsync();
    try std.testing.expectEqualStrings("typeahead", ui.editor.bytes.items);
    try std.testing.expectEqualStrings("Ready", ui.notice.text);
    try std.testing.expect(!publishedNotice(&ui, "Steering queued"));
}
test "jobs control regressions: async approval preserves foreground notice and cancellation progress stays out of the transcript" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .busy = true, .control_epoch = 6 } };
    var actions: FakeAsync = .{};
    defer actions.deinit();
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = remoteUi(&fake, &bridge, &cancel);
    defer ui.deinit();
    ui.connection.async_actions = actions.channel();
    fake.item = try session_client.ownEvent(std.testing.allocator, 6, .{ .permission = .{ .id = 11, .tool_name = "bash", .description = "preview" } });
    try ui.pumpDisplay();
    ui.setNotice(.quiet, "Running");
    ui.decidePermission(.allow_once, false);
    try std.testing.expect(ui.hasAsync(.approve) and ui.permission != null);
    try std.testing.expectEqualStrings("Running", ui.notice.text);
    actions.complete(.none, null, false);
    ui.pumpAsync();
    try std.testing.expect(ui.permission == null);
    try std.testing.expectEqualStrings("Running", ui.notice.text);
    const count = ui.records.items.len;
    try Ui.key(&ui, .escape);
    try Ui.key(&ui, .escape);
    try std.testing.expectEqual(@as(usize, 2), actions.next); // One approval and one cancel.
    try std.testing.expectEqualStrings(pending_session_notice, ui.notice.text);
    actions.complete(.none, null, false);
    ui.pumpAsync();
    ui.observeAdvisories();
    try std.testing.expectEqualStrings("Canceling...", ui.notice.text);
    try std.testing.expectEqual(count, ui.records.items.len);
}
test "late async approval cannot clear or relabel a newer permission" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .busy = true, .control_epoch = 6 } };
    var actions: FakeAsync = .{};
    defer actions.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initAsync(&fake, &actions);
    defer harness.deinit(&ui);
    fake.item = try session_client.ownEvent(std.testing.allocator, 6, .{ .permission = .{ .id = 11, .tool_name = "bash", .description = "old request" } });
    try ui.pumpDisplay();
    ui.decidePermission(.deny, false);
    try std.testing.expectEqual(@as(usize, 0), fake.approvals);
    try std.testing.expect(ui.permission != null);
    fake.item = try session_client.ownEvent(std.testing.allocator, 6, .{ .permission = .{ .id = 12, .tool_name = "bash", .description = "new request" } });
    try ui.pumpDisplay();
    ui.setNotice(.warning, "New request");
    actions.complete(.none, null, false);
    ui.pumpAsync();
    try std.testing.expectEqual(@as(u64, 12), ui.permission.?.id);
    try std.testing.expectEqualStrings("New request", ui.notice.text);
}
test "remote queue sends bind the current epoch and are never launched locally" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .busy = true, .control_epoch = 6 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.remote_kind = .prompt;
    try typeDraft(&ui, "please continue");
    try ui.enqueueDraft(.steering);
    try std.testing.expectEqual(@as(usize, 1), fake.enqueues);
    try std.testing.expectEqual(@as(u64, 6), fake.last_enqueue_epoch);
    try std.testing.expectEqual(session_client.QueueKind.steering, fake.last_enqueue_kind);
    try std.testing.expectEqualStrings("please continue", fake.text[0..fake.text_len]);
    try std.testing.expectEqualStrings("Ready", ui.notice.text);
    try std.testing.expect(!publishedNotice(&ui, "Steering queued"));
    try std.testing.expectEqual(@as(usize, 0), ui.inbox.snapshot().steering);

    const rows = ui.records.items.len;
    try typeDraft(&ui, "after this task");
    try ui.enqueueDraft(.follow_up);
    try std.testing.expectEqual(@as(usize, 2), fake.enqueues);
    try std.testing.expectEqual(session_client.QueueKind.follow_up, fake.last_enqueue_kind);
    try std.testing.expectEqual(rows, ui.records.items.len);
    try std.testing.expectEqualStrings("Ready", ui.notice.text);

    ui.busy = false;
    try ui.dispatchNext();
    try std.testing.expectEqual(@as(usize, 0), fake.submits);
}
test "new switches while busy without entering steering and clears old view state" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .busy = true, .control_epoch = 6 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.remote_kind = .prompt;
    fake.manage_switched = true;
    fake.snapshot.busy = true;
    fake.snapshot.mode = .awaiting_permission;
    fake.snapshot.task_kind = .prompt;
    fake.item = try session_client.ownEvent(std.testing.allocator, 6, .{ .text = "old session draft" });
    try ui.pumpRemote();
    try drainBridge(&ui);
    try std.testing.expect(ui.draft != null);
    fake.item = try session_client.ownEvent(std.testing.allocator, 6, .{ .permission = .{ .id = 3, .tool_name = "bash", .description = "old approval" } });
    try ui.pumpRemote();
    try std.testing.expect(ui.permission != null);

    try typeDraft(&ui, "/new");
    try ui.submit();
    try std.testing.expectEqual(@as(usize, 1), fake.manages);
    try std.testing.expectEqual(@as(?std.meta.Tag(session_client.Manage), .new_session), fake.last_manage);
    try std.testing.expectEqual(@as(usize, 0), fake.enqueues);
    try std.testing.expectEqual(@as(u64, 7), ui.remote_epoch);
    try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);
    try std.testing.expect(ui.draft == null);
    try std.testing.expect(ui.permission == null);
    try std.testing.expect(ui.busy);
    try std.testing.expectEqual(@as(?r.State, .awaiting_permission), ui.mode);
}
test "remote committed flags survive direct application without bridge payload" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .busy = true, .control_epoch = 6 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    for ([_]bool{ true, false }) |clipped| {
        try ui.appendDraft(.assistant, "remote-stream");
        const id = ui.records.items[ui.draft.?].id;
        fake.item = try session_client.ownEvent(std.testing.allocator, 6, .{ .assistant_committed = &.{} });
        fake.item.?.display_truncated = clipped;
        fake.item.?.canonical_complete = clipped;
        try ui.pumpRemote();
        try std.testing.expect(ui.bridgeEmpty());
        const index = ui.record_index.get(id).?;
        try std.testing.expectEqualStrings("remote-stream", ui.records.items[index].body.items);
        try std.testing.expect(ui.records.items[index].clipped);
    }
}
test "remote terminal completes without a local future and marks the task idle once" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .control_epoch = 6 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.busy = true;
    ui.remote_kind = .prompt;
    ui.mode = .calling_model;
    try std.testing.expect(ui.future == null);
    fake.item = try session_client.ownEvent(std.testing.allocator, 6, .{ .finished = (session_client.Terminal{ .status = .success }).toRuntime() });
    try ui.pumpRemote();
    try std.testing.expect(ui.bridge.terminal != null);
    try ui.complete();
    try std.testing.expect(!ui.busy);
    try std.testing.expectEqual(r.Status.success, ui.last_terminal.?.status);
    try std.testing.expect(ui.bridge.terminal == null);
    try std.testing.expectEqualStrings("Ready", ui.notice.text);
    // No second completion from a null future or an already consumed terminal.
    try std.testing.expect(ui.bridge.pop() == null);
}
test "remote lost terminal fallback settles only after two consecutive idle samples" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .busy = true, .control_epoch = 8 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    try std.testing.expect(ui.busy);
    const records_before = ui.records.items.len;
    // One idle sample is not enough, and it must leave the view busy.
    fake.snapshot.busy = false;
    try ui.pumpRemote();
    try std.testing.expect(ui.busy);
    try std.testing.expect(!ui.remote_terminal_wait);
    try std.testing.expectEqual(@as(u8, 1), ui.remote_idle_ticks);
    try std.testing.expect(ui.last_terminal == null);
    // The second consecutive idle sample settles the view without a success.
    try ui.pumpRemote();
    try std.testing.expect(!ui.busy);
    try std.testing.expect(!ui.remote_terminal_wait);
    try std.testing.expect(ui.mode == null);
    try std.testing.expectEqual(@as(u8, 0), ui.remote_idle_ticks);
    try std.testing.expect(ui.last_terminal == null);
    try std.testing.expectEqualStrings("Task ended. Reconnect to check the result.", ui.notice.text);
    try std.testing.expectEqual(records_before, ui.records.items.len);
}
test "remote idle fallback never settles without an observed busy sample" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .control_epoch = 9 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    try std.testing.expect(!ui.busy);
    try std.testing.expectEqualStrings("Ready", ui.notice.text);
    try ui.pumpRemote();
    try ui.pumpRemote();
    try std.testing.expectEqual(@as(u8, 0), ui.remote_idle_ticks);
    try std.testing.expectEqualStrings("Ready", ui.notice.text);
    // A local busy view alone is not evidence of remote activity either.
    ui.busy = true;
    ui.setNotice(.quiet, "Calling model");
    try ui.pumpRemote();
    try ui.pumpRemote();
    try std.testing.expect(ui.busy);
    try std.testing.expectEqualStrings("Calling model", ui.notice.text);
}
test "remote idle fallback count resets when the backend reports busy again" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .busy = true, .control_epoch = 10 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    fake.snapshot.busy = false;
    try ui.pumpRemote();
    try std.testing.expectEqual(@as(u8, 1), ui.remote_idle_ticks);
    try std.testing.expect(ui.busy);
    // Busy again: the count restarts, so a single later idle cannot settle.
    fake.snapshot.busy = true;
    try ui.pumpRemote();
    try std.testing.expectEqual(@as(u8, 0), ui.remote_idle_ticks);
    try std.testing.expect(ui.busy);
    fake.snapshot.busy = false;
    try ui.pumpRemote();
    try std.testing.expect(ui.busy);
    try std.testing.expect(ui.last_terminal == null);
    try std.testing.expectEqualStrings("Attached; task is running", ui.notice.text);
    try ui.pumpRemote();
    try std.testing.expect(!ui.busy);
    try std.testing.expect(ui.last_terminal == null);
    try std.testing.expectEqualStrings("Task ended. Reconnect to check the result.", ui.notice.text);
}
