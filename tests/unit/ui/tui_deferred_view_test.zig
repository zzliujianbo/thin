fn stageViewBoundSubmit(ui: *Ui, value: []const u8) !void {
    try ui.draw();
    testAcknowledgeFullFrame(ui);
    try ui.feedInput("\r");
    try ui.feedInput(value);
    try ui.feedInput("\r");
    try std.testing.expect(ui.deferred_submit != null);
    try ui.draw();
    try std.testing.expectEqual(@as(u16, 1), ui.frame_idle_breaks);
    ui.frame_offset = ui.frame.len - 1;
    ui.finishFrame();
    try ui.flushDeferredSubmit();
    try std.testing.expect(ui.deferred_submit != null and ui.frame.len != 0);
}

test "deferred review keeps its Enter while the next draft owns paste framing" {
    for ([_]bool{ false, true }) |split| {
        var actions: FakeAsync = .{};
        defer actions.deinit();
        var fake: FakeRemote = .{};
        var cancel: p.Cancellation = .{};
        var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
        defer bridge.deinit();
        var ui = remoteUi(&fake, &bridge, &cancel);
        defer ui.deinit();
        ui.connection.async_actions = actions.channel();
        try stageViewBoundSubmit(&ui, "/review");
        try ui.feedInput(if (split) "\x1b[200~next draft\x1b[20" else "\x1b[200~next draft\x1b[201~");
        testAcknowledgeFullFrame(&ui);
        try ui.flushDeferredSubmit();
        try std.testing.expect(ui.deferred_submit == null and actions.next == 1);
        try std.testing.expectEqualStrings(review_prompt, actions.requests[0].?.action.submit.text);
        try std.testing.expect(ui.parser.batch_paste and ui.editor_pasted);
        try std.testing.expectEqual(split, ui.parser.pasted);
        actions.complete(.none, null, false);
        ui.pumpAsync();
        if (split) try ui.feedInput("1~\r"); // The paste-tail Enter cannot submit the new draft.
        try std.testing.expect(!ui.parser.pasted and ui.parser.drain == null and actions.next == 1);
        try std.testing.expectEqualStrings("next draft", ui.editor.bytes.items);
    }
}

test "idle completed Alt Enter submits a typed command but not a partial or paste-origin key" {
    for ([_][]const u8{ "\x1b\r", "\x1b\n", "\x1b[13;3u" }) |key_bytes| {
        var actions: FakeAsync = .{};
        defer actions.deinit();
        var fake: FakeRemote = .{};
        var cancel: p.Cancellation = .{};
        var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
        defer bridge.deinit();
        var ui = remoteUi(&fake, &bridge, &cancel);
        defer ui.deinit();
        ui.connection.async_actions = actions.channel();
        try ui.feedInput("/new");
        try ui.feedInput(key_bytes[0 .. key_bytes.len - 1]);
        try ui.submit();
        try std.testing.expect(actions.next == 0);
        try std.testing.expectEqualStrings("/new", ui.editor.bytes.items);
        try ui.feedInput(key_bytes[key_bytes.len - 1 ..]);
        try std.testing.expect(actions.next == 1 and actions.requests[0].?.action.manage == .new_session);
        actions.complete(.{ .managed = .{} }, null, false);
        ui.pumpAsync();
        try ui.feedInput("\x1b[200~/new\x1b[201~\x1b");
        try ui.feedInput(key_bytes[1..]);
        try std.testing.expect(actions.next == 1);
    }
}

test "view-bound deferred submit never follows new even when both workers reuse an epoch" {
    for ([_][]const u8{ "/review", "old prompt", "!old command" }, 0..) |value, i| {
        var actions: FakeAsync = .{};
        defer actions.deinit();
        var fake: FakeRemote = .{};
        fake.snapshot.session_id = resume_test_sessions[0].id;
        var cancel: p.Cancellation = .{};
        var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
        defer bridge.deinit();
        var ui = remoteUi(&fake, &bridge, &cancel);
        defer ui.deinit();
        ui.connection.async_actions = actions.channel();
        try stageViewBoundSubmit(&ui, value);
        try ui.feedInput("/new\r");
        try std.testing.expect(actions.requests[0].?.action.manage == .new_session);
        try ui.feedInput("!fresh command");
        testAcknowledgeFullFrame(&ui);
        try ui.flushDeferredSubmit();
        try std.testing.expect(ui.deferred_submit != null and actions.next == 1);
        if (i != 0) fake.snapshot.session_id = resume_test_sessions[1].id;
        if (i == 2) fake.snapshot.control_epoch += 1;
        // A newer projection may already be visible. Don't reset the editor
        // ahead of the matching switch receipt, even with a different epoch.
        try ui.pumpRemote();
        try ui.flushDeferredSubmit();
        try std.testing.expect(ui.deferred_submit != null and actions.next == 1);
        try std.testing.expectEqualStrings("fresh command", ui.editor.bytes.items);
        actions.complete(.{ .managed = .{ .switched = true } }, null, false);
        ui.pumpAsync();
        try ui.flushDeferredSubmit();
        try std.testing.expect(ui.deferred_submit == null and actions.next == 1);
        try std.testing.expect(ui.command_mode and ui.input_history.entries.items.len == 0);
        try std.testing.expectEqualStrings("fresh command", ui.editor.bytes.items);
    }
}

test "view-bound deferred review waits for the resume selection and stays on same-session or failed switch" {
    for ([_]bool{ false, true }) |failed| {
        var actions: FakeAsync = .{};
        defer actions.deinit();
        var fake: FakeRemote = .{};
        fake.snapshot.session_id = resume_test_sessions[0].id;
        var cancel: p.Cancellation = .{};
        var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
        defer bridge.deinit();
        var ui = remoteUi(&fake, &bridge, &cancel);
        defer ui.deinit();
        ui.connection.async_actions = actions.channel();
        try stageViewBoundSubmit(&ui, "/review");
        try ui.feedInput("/resume\r");
        try std.testing.expect(actions.requests[0].?.action.manage == .saved_sessions);
        testAcknowledgeFullFrame(&ui);
        try ui.flushDeferredSubmit();
        try std.testing.expect(ui.deferred_submit != null and actions.next == 1);
        try ui.feedInput("next draft");
        const rows = try ui.allocator.dupe(session_client.SavedSession, &resume_test_sessions);
        actions.complete(.{ .managed = .{ .saved_sessions = rows } }, null, false);
        ui.pumpAsync();
        try ui.flushDeferredSubmit();
        try ui.feedInput("\r"); // Never confirm a picker that hasn't been displayed.
        try std.testing.expect(ui.deferred_submit != null and actions.next == 1);
        try ui.draw();
        testAcknowledgeFullFrame(&ui);
        try ui.feedInput("\r");
        try std.testing.expectEqualDeep(resume_test_sessions[0].id, actions.requests[1].?.action.manage.@"resume".id);
        try ui.flushDeferredSubmit();
        try std.testing.expect(ui.deferred_submit != null and actions.next == 2);
        actions.complete(.{ .managed = .{} }, if (failed) error.Busy else null, false);
        ui.pumpAsync();
        try ui.flushDeferredSubmit();
        try std.testing.expect(ui.deferred_submit == null and actions.next == 3);
        try std.testing.expectEqual(session_client.TaskKind.review, actions.requests[2].?.action.submit.kind);
        try std.testing.expectEqualStrings(review_prompt, actions.requests[2].?.action.submit.text);
        actions.complete(.none, null, false);
        ui.pumpAsync();
        try std.testing.expectEqualStrings("next draft", ui.editor.bytes.items);
        try std.testing.expectEqual(@as(usize, 0), ui.input_history.entries.items.len);
        try expectCommandInput(&ui.records.items[ui.records.items.len - 1], "/review");
    }
}

test "view-bound deferred input is discarded if snapshot identity changes before reset" {
    for ([_]bool{ false, true }) |epoch_changed| {
        var fake: FakeRemote = .{};
        fake.snapshot.session_id = resume_test_sessions[0].id;
        var cancel: p.Cancellation = .{};
        var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
        defer bridge.deinit();
        var ui = remoteUi(&fake, &bridge, &cancel);
        defer ui.deinit();
        try stageViewBoundSubmit(&ui, "old prompt");
        try ui.feedInput("newer text");
        testAcknowledgeFullFrame(&ui);
        if (epoch_changed) fake.snapshot.control_epoch += 1 else fake.snapshot.session_id = resume_test_sessions[1].id;
        try ui.flushDeferredSubmit();
        try std.testing.expect(ui.deferred_submit == null and fake.submits == 0 and ui.input_history.entries.items.len == 0);
        try std.testing.expectEqualStrings("newer text", ui.editor.bytes.items);
    }
}

test "view-bound manage keeps typed new and resume drafts when effort prevents admission" {
    for ([_][]const u8{ "/new", "/resume" }) |command| {
        var actions: FakeAsync = .{};
        defer actions.deinit();
        var fake: FakeRemote = .{};
        var cancel: p.Cancellation = .{};
        var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
        defer bridge.deinit();
        var ui = remoteUi(&fake, &bridge, &cancel);
        defer ui.deinit();
        ui.connection.async_actions = actions.channel();
        try ui.feedInput("\x1b[Z");
        try std.testing.expect(actions.requests[0].?.action == .cycle_effort);
        try ui.feedInput(command);
        try ui.feedInput("\r");
        try std.testing.expectEqualStrings("Operation pending; input kept", ui.notice.text);
        try std.testing.expectEqualStrings(command, ui.editor.bytes.items);
        try std.testing.expect(ui.resume_pending == null and actions.next == 1);
        actions.complete(.{ .effort = .high }, null, false);
        ui.pumpAsync();
        try std.testing.expectEqualStrings(command, ui.editor.bytes.items);
        try ui.feedInput("\r");
        try std.testing.expectEqual(@as(usize, 2), actions.next);
        try std.testing.expect(if (std.mem.eql(u8, command, "/new")) actions.requests[1].?.action.manage == .new_session else actions.requests[1].?.action.manage == .saved_sessions);
        try std.testing.expectEqualStrings("", ui.editor.bytes.items);
    }
}
