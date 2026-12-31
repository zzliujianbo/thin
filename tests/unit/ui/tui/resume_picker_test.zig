test "async cd unchanged directory and obsolete receipts do not replace the old view" {
    for ([_]bool{ false, true }) |obsolete| {
        var actions: FakeAsync = .{};
        defer actions.deinit();
        var fake: FakeRemote = .{};
        var harness: UiFixture = .{};
        var ui = harness.initAsync(&fake, &actions);
        defer harness.deinit(&ui);
        _ = try ui.add(.assistant, "old answer");
        try typeDraft(&ui, "/cd .");
        try ui.submit();
        try std.testing.expectEqual(@as(usize, 2), ui.records.items.len);
        try expectCommandInput(&ui.records.items[1], "/cd");
        ui.wipeEditor();
        try typeDraft(&ui, "new unsent draft");
        actions.complete(.{ .managed = .{ .switched = obsolete, .notice = try ui.allocator.dupe(u8, "/original/path") } }, null, obsolete);
        ui.pumpAsync();
        try std.testing.expectEqual(@as(u64, 1), ui.remote_epoch);
        try std.testing.expectEqualStrings("old answer", ui.records.items[0].body.items);
        try std.testing.expectEqualStrings("new unsent draft", ui.editor.bytes.items);
        if (obsolete) {
            try std.testing.expectEqualStrings("Session changed; check /cd before switching", ui.notice.text);
            try std.testing.expectEqual(@as(usize, 2), ui.records.items.len);
        } else {
            try std.testing.expectEqual(@as(usize, 3), ui.records.items.len);
            try expectNoticeRow(&ui.records.items[2], .plain, "/original/path");
        }
    }
}

test "async cd switching receipt drains old paste framing payload shortcuts and submit" {
    const open = "\x1b[200~";
    const close = "\x1b[201~";
    // Receipt at each opening-marker boundary, mid-payload and mid-terminator.
    const old = open ++ "old\rtext" ++ close;
    for ([_]usize{ 1, 2, 3, 4, 5, open.len, open.len + 4, old.len - 1 }) |cut| {
        var actions: FakeAsync = .{};
        defer actions.deinit();
        var fake: FakeRemote = .{ .project_dir = "/old" };
        var harness: UiFixture = .{};
        var ui = harness.initAsync(&fake, &actions);
        defer harness.deinit(&ui);
        try ui.feedInput("/cd /new-dir\r");
        try std.testing.expect(actions.requests[0].?.action.manage == .change_directory);
        try ui.feedInput(old[0..cut]);
        fake.snapshot.control_epoch += 1;
        fake.project_dir = "/new-dir";
        fake.snapshot.launcher_dir = "/new-dir";
        actions.complete(.{ .managed = .{ .switched = true, .notice = try ui.allocator.dupe(u8, "/new-dir") } }, null, false);
        ui.pumpAsync();
        try std.testing.expectEqual(@as(u64, 2), ui.remote_epoch);
        const reasoning = ui.show_reasoning;
        try ui.parser.expireEscape(.{ .context = &ui, .emit_fn = Ui.key });
        for (old[cut .. old.len - 1]) |b| try ui.feedInput(&.{b});
        try ui.feedInput("~hidden\x12\r\x03");
        try std.testing.expectEqualStrings("", ui.editor.bytes.items);
        try std.testing.expect(ui.show_reasoning == reasoning and !ui.stop_open and ui.input_history.entries.items.len == 0);
        try std.testing.expect(actions.next == 1 and fake.submits == 0 and fake.enqueues == 0 and fake.cancels == 0);
        try ui.feedInput("new draft");
        try std.testing.expectEqualStrings("new draft", ui.editor.bytes.items);
    }
}

test "asynchronous bare new waits for a separate prompt after switching" {
    var actions: FakeAsync = .{};
    defer actions.deinit();
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .control_epoch = 6 } };
    var harness: UiFixture = .{};
    var ui = harness.initAsync(&fake, &actions);
    defer harness.deinit(&ui);
    try typeDraft(&ui, "/new");
    try ui.submit();
    try std.testing.expect(actions.requests[0].?.action.manage == .new_session);
    try std.testing.expectEqualStrings("", ui.editor.bytes.items);
    fake.snapshot.control_epoch += 1;
    actions.complete(.{ .managed = .{ .switched = true } }, null, false);
    ui.pumpAsync();
    try std.testing.expectEqual(@as(usize, 1), actions.next);
    try std.testing.expectEqualStrings("", ui.editor.bytes.items);
    try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);
    try typeDraft(&ui, "async prompt");
    try ui.submit();
    try std.testing.expectEqual(@as(usize, 2), actions.next);
    try std.testing.expectEqualStrings("async prompt", actions.requests[1].?.action.submit.text);
    actions.complete(.none, null, false);
    ui.pumpAsync();
    try std.testing.expectEqualStrings("", ui.editor.bytes.items);
    try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
    try std.testing.expectEqualStrings("async prompt", ui.records.items[0].body.items);
}
test "resume empty list and failed request preserve display and draft" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var fake: FakeRemote = .{ .saved_fixture = &.{} };
    fake.snapshot.launcher_dir = "/one";
    var ui = remoteUi(&fake, &bridge, &cancel);
    defer ui.deinit();
    _ = try ui.add(.assistant, "complete old conversation");
    try typeDraft(&ui, "unsent draft");
    ui.openResumeRequest(fake.client());
    try std.testing.expect(ui.resume_picker == null and ui.resume_pending == null);
    try std.testing.expectEqualStrings("No saved sessions", ui.notice.text);
    try std.testing.expectEqualStrings("complete old conversation", ui.records.items[0].body.items);
    try std.testing.expectEqualStrings("unsent draft", ui.editor.bytes.items);
    fake.manage_failure = error.TestSelectionFailure;
    ui.openResumeRequest(fake.client());
    try std.testing.expect(ui.resume_pending == null);
    try std.testing.expectEqualStrings("complete old conversation", ui.records.items[0].body.items);
    try std.testing.expectEqualStrings("unsent draft", ui.editor.bytes.items);
}
test "project resume request owns the selected row identity after the picker closes" {
    var actions: FakeAsync = .{};
    defer actions.deinit();
    var fake: FakeRemote = .{};
    var harness: UiFixture = .{};
    var ui = harness.initAsync(&fake, &actions);
    defer harness.deinit(&ui);
    ui.openResumeRequest(fake.client());
    const sessions = try std.testing.allocator.dupe(session_client.SavedSession, &resume_test_sessions);
    actions.complete(.{ .managed = .{ .saved_sessions = sessions } }, null, false);
    sessions[0].project = try std.testing.allocator.dupe(u8, "/daemon/project");
    ui.pumpAsync();
    ui.resumeKey(.enter);
    try std.testing.expectEqual(@as(usize, 1), actions.next);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    ui.resumeKey(.enter);
    try std.testing.expect(ui.resume_picker == null);
    const target = actions.requests[1].?.action.manage.@"resume";
    try std.testing.expectEqualStrings(&resume_test_sessions[0].id, &target.id);
    try std.testing.expectEqualStrings(resume_test_sessions[0].title.text(), target.title.text());
    try std.testing.expectEqualStrings("/daemon/project", target.project.?);
    actions.complete(.{ .managed = .{ .switched = true, .restored = true, .notice = try target.boundary(ui.allocator) } }, null, true);
    ui.pumpAsync();
    try std.testing.expect(!ui.history_notice_shown and ui.records.items.len == 0);
}
test "resume loading transfers the owned launcher and real sessions to the ready picker" {
    var actions: FakeAsync = .{};
    defer actions.deinit();
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var fake: FakeRemote = .{};
    fake.snapshot.launcher_dir = "/one";
    fake.snapshot.session_id = @as([32]u8, @splat(7));
    var ui = remoteUi(&fake, &bridge, &cancel);
    defer ui.deinit();
    ui.connection.async_actions = actions.channel();
    ui.resume_serial = 41;
    try typeDraft(&ui, "unsent draft");
    ui.openResumeRequest(fake.client());
    const pending = ui.resume_pending.?;
    try std.testing.expect(ui.resume_picker == null);
    try std.testing.expectEqual(fake.snapshot.control_epoch, pending.epoch);
    try std.testing.expectEqualDeep(fake.snapshot.session_id, pending.session_id);
    try std.testing.expectEqualStrings("/one", pending.launcher.?);
    try std.testing.expect(pending.launcher.?.ptr != fake.snapshot.launcher_dir.?.ptr);
    try std.testing.expect(actions.requests[0].?.action.manage == .saved_sessions);
    const sessions = try std.testing.allocator.dupe(session_client.SavedSession, &resume_test_sessions);
    actions.complete(.{ .managed = .{ .saved_sessions = sessions } }, null, false);
    ui.pumpAsync();
    try std.testing.expect(ui.resume_pending == null);
    const picker = ui.resume_picker.?;
    try std.testing.expectEqual(pending.epoch, picker.epoch);
    try std.testing.expectEqualDeep(pending.session_id, picker.session_id);
    try std.testing.expect(pending.launcher.?.ptr == picker.launcher.?.ptr);
    try std.testing.expect(sessions.ptr == picker.sessions.ptr);
    try std.testing.expectEqualStrings(&resume_test_sessions[0].id, &picker.sessions[0].id);
    try std.testing.expectEqual(@as(u64, 42), picker.generation);
    try std.testing.expectEqual(ui.resume_serial, picker.generation);
    try std.testing.expectEqualStrings("unsent draft", ui.editor.bytes.items);
    ui.closeResumePicker();
    try std.testing.expect(ui.resume_picker == null);
    // Teardown also owns the launcher of a load that never completed.
    ui.openResumeRequest(fake.client());
    try std.testing.expect(ui.resume_pending != null);
}
test "resume late list with changed epoch session or launcher remains outcome owned" {
    for (0..3) |change| {
        var cancel: p.Cancellation = .{};
        var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
        defer bridge.deinit();
        var fake: FakeRemote = .{};
        fake.snapshot.launcher_dir = "/one";
        var ui = remoteUi(&fake, &bridge, &cancel);
        defer ui.deinit();
        try typeDraft(&ui, "draft");
        ui.resume_pending = .{ .epoch = fake.snapshot.control_epoch, .session_id = fake.snapshot.session_id, .launcher = try std.testing.allocator.dupe(u8, "/one") };
        const sessions = try std.testing.allocator.dupe(session_client.SavedSession, &resume_test_sessions);
        var late: session_client.Outcome = .{ .saved_sessions = sessions };
        defer late.deinit(std.testing.allocator);
        switch (change) {
            0 => fake.snapshot.control_epoch += 1,
            1 => fake.snapshot.session_id = @as([32]u8, @splat(7)),
            else => fake.snapshot.launcher_dir = "/two",
        }
        ui.acceptManage(&late, true);
        try std.testing.expect(ui.resume_pending == null and ui.resume_picker == null);
        try std.testing.expect(sessions.ptr == late.saved_sessions.?.ptr);
        try std.testing.expectEqualStrings("draft", ui.editor.bytes.items);
        try std.testing.expectEqual(@as(usize, 0), fake.manages);
    }
}
test "resume fresh ACK partial clipped resize ABA navigation and paste cannot confirm" {
    var fake: FakeRemote = .{ .saved_fixture = &resume_test_sessions };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.openResumeRequest(fake.client());
    try ui.draw();
    ui.frame_offset = ui.frame.len / 2;
    ui.resumeKey(.enter);
    try std.testing.expectEqual(@as(usize, 1), fake.manages);
    testAcknowledgeFullFrame(&ui);
    const generation = ui.resume_picker.?.generation;
    try std.testing.expectEqual(@as(?u64, generation), ui.displayed_resume_generation);
    try ui.draw();
    try std.testing.expect(ui.frame.len != 0);
    try std.testing.expectEqual(@as(?u64, generation), ui.displayed_resume_generation);
    try std.testing.expectEqual(@as(?u64, generation), ui.frame_resume_generation);
    ui.frame_offset = ui.frame.len / 2;
    try ui.feedInput("\r");
    try std.testing.expect(ui.deferred_resume == null);
    try std.testing.expectEqual(@as(usize, 1), fake.manages);
    testAcknowledgeFullFrame(&ui);
    ui.flushDeferredResume();
    ui.resumeKey(.down);
    ui.resumeKey(.enter);
    try std.testing.expectEqual(@as(usize, 1), fake.manages);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    ui.resize(.{ .columns = 2, .rows = 24 });
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    ui.resumeKey(.enter);
    try std.testing.expectEqual(@as(usize, 1), fake.manages);
    ui.resize(.{ .columns = 80, .rows = 24 });
    ui.resize(.{ .columns = 2, .rows = 24 });
    ui.resize(.{ .columns = 80, .rows = 24 });
    ui.resumeKey(.enter);
    try std.testing.expectEqual(@as(usize, 1), fake.manages);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("\x1b[200~\r\x1b[201~\r", sink);
    try std.testing.expectEqual(@as(usize, 1), fake.manages);
    try std.testing.expectEqual(@as(usize, 0), fake.submits);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r", sink);
    try std.testing.expectEqualStrings("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", fake.text[0..fake.text_len]);
    try std.testing.expect(ui.parser.stop_feed);
}
test "resume list with a running session accepts one manual Enter after the same choice is delivered again" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var sessions = resume_test_sessions;
    sessions[1].activity = .running; // An unselected row can show a running session.
    var fake = FakeRemote{ .saved_fixture = &sessions };
    var ui = remoteUi(&fake, &bridge, &cancel);
    defer ui.deinit();
    ui.openResumeRequest(fake.client());
    ui.clock_ms = 0;
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, theme.running ++ "•" ++ theme.muted ++ " Running") != null);
    try ui.feedInput("\r"); // The first frame has not been acknowledged.
    try std.testing.expect(ui.deferred_resume == null);
    testAcknowledgeFullFrame(&ui);
    ui.dirty = false;
    ui.clock_ms += 1000;
    ui.animate();
    try std.testing.expect(!ui.dirty);
    try ui.draw();
    try std.testing.expect(ui.frame_resume_running);
    ui.didWriteFrame(ui.frame.len - 1);
    try ui.feedInput("\r\r"); // Not an isolated key.
    try std.testing.expect(ui.deferred_resume == null);
    try ui.feedInput("\r");
    try ui.feedInput("\r");
    try std.testing.expect(ui.deferred_resume != null);
    ui.flushDeferredResume();
    try std.testing.expectEqual(@as(usize, 1), fake.manages);
    ui.didWriteFrame(1);
    try std.testing.expectEqual(@as(usize, 1), fake.manages); // finishFrame never switches views.
    ui.flushDeferredResume();
    ui.flushDeferredResume();
    try std.testing.expectEqual(@as(usize, 2), fake.manages);
    try std.testing.expectEqualStrings(&sessions[0].id, fake.text[0..fake.text_len]);
}

test "resume deferred Enter never crosses input owners, target changes or frame invalidation" {
    const Change = enum { move, other_key, escape_prefix, paste, close, resize, stale_frame, session_change, approval, secret, id_change };
    for (std.meta.tags(Change)) |change| {
        var cancel: p.Cancellation = .{};
        var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
        defer bridge.deinit();
        var sessions = resume_test_sessions;
        sessions[0].activity = .running;
        var fake = FakeRemote{ .saved_fixture = &sessions };
        var ui = remoteUi(&fake, &bridge, &cancel);
        defer ui.deinit();
        ui.openResumeRequest(fake.client());
        try ui.draw();
        testAcknowledgeFullFrame(&ui);
        ui.clock_ms += activity.spinner_interval_ms;
        try ui.draw();
        ui.didWriteFrame(ui.frame.len - 1);
        try ui.feedInput("\r");
        try std.testing.expect(ui.deferred_resume != null);
        switch (change) {
            .move => try ui.feedInput("\x1b[B\x1b[A"),
            .other_key => try ui.feedInput("x"),
            .escape_prefix => try ui.feedInput("\x1b"),
            .paste => try ui.feedInput("\x1b[200~\r\x1b[201~\r"),
            .close => ui.closeResumePicker(),
            .resize => ui.resize(.{ .rows = 24, .columns = 79 }),
            .stale_frame => ui.frame_fresh = false,
            .session_change => fake.snapshot.control_epoch += 1,
            .approval => {
                fake.item = try session_client.ownEvent(std.testing.allocator, fake.snapshot.control_epoch, .{ .permission = .{ .id = 33, .tool_name = "bash", .description = "fixture" } });
                try ui.pumpRemote();
                try std.testing.expect(ui.permission != null);
                ui.clearPermission(); // Even a transient owner must disarm the old frame.
            },
            .secret => ui.beginSecret(null),
            .id_change => ui.resume_picker.?.sessions[0].id = sessions[1].id,
        }
        if (ui.frame.len != 0) testAcknowledgeFullFrame(&ui);
        ui.flushDeferredResume();
        try std.testing.expect(ui.deferred_resume == null);
        try std.testing.expectEqual(@as(usize, 1), fake.manages);
        try std.testing.expectEqual(@as(usize, 0), fake.approvals);
    }
}

test "resume narrow title confirms the selected stable id even for duplicate titles" {
    var fake: FakeRemote = .{ .saved_fixture = &resume_test_sessions };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.resize(.{ .columns = 20, .rows = 24 });
    ui.openResumeRequest(fake.client());
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    ui.resumeKey(.down);
    ui.resumeKey(.enter);
    try std.testing.expectEqual(@as(usize, 1), fake.manages);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    ui.resumeKey(.enter);
    try std.testing.expectEqual(@as(usize, 2), fake.manages);
    try std.testing.expectEqualStrings("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", fake.text[0..fake.text_len]);
}
test "resume cancellation discards batch and stale session epoch launcher cannot execute" {
    for (0..3) |change| {
        var cancel: p.Cancellation = .{};
        var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
        defer bridge.deinit();
        var fake: FakeRemote = .{ .saved_fixture = &resume_test_sessions };
        fake.snapshot.launcher_dir = "/one";
        var ui = remoteUi(&fake, &bridge, &cancel);
        defer ui.deinit();
        try typeDraft(&ui, "draft");
        ui.openResumeRequest(fake.client());
        try ui.draw();
        testAcknowledgeFullFrame(&ui);
        switch (change) {
            0 => fake.snapshot.control_epoch += 1,
            1 => fake.snapshot.session_id = @as([32]u8, @splat(7)),
            else => fake.snapshot.launcher_dir = "/two",
        }
        ui.resumeKey(.enter);
        try std.testing.expectEqual(@as(usize, 1), fake.manages);
        try std.testing.expectEqualStrings("draft", ui.editor.bytes.items);
    }
    var fake: FakeRemote = .{ .saved_fixture = &resume_test_sessions };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    try typeDraft(&ui, "draft");
    ui.openResumeRequest(fake.client());
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("\x1b[D\r", sink);
    try std.testing.expect(ui.resume_picker == null);
    try std.testing.expectEqualStrings("draft", ui.editor.bytes.items);
    try std.testing.expectEqual(@as(usize, 0), fake.submits);
}
test "resume picker keeps complete display ownership and blocks confirmation batch tail" {
    var fake: FakeRemote = .{ .saved_fixture = &resume_test_sessions };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    _ = try ui.add(.user, "full previous user message");
    _ = try ui.add(.assistant, "full previous assistant answer\nsecond line");
    try typeDraft(&ui, "draft stays intact");
    ui.openResumeRequest(fake.client());
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("\r\r", sink);
    try std.testing.expectEqual(@as(usize, 2), fake.manages);
    try std.testing.expectEqual(@as(usize, 0), fake.submits);
    try std.testing.expectEqual(@as(usize, 2), ui.records.items.len);
    try std.testing.expectEqualStrings("full previous user message", ui.records.items[0].body.items);
    try std.testing.expectEqualStrings("full previous assistant answer\nsecond line", ui.records.items[1].body.items);
    try std.testing.expectEqualStrings("draft stays intact", ui.editor.bytes.items);
}
test "resume failure keeps old display and success resets only on switched" {
    var fake: FakeRemote = .{ .saved_fixture = &resume_test_sessions };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    _ = try ui.add(.assistant, "entire old answer");
    try typeDraft(&ui, "unsent draft");
    ui.openResumeRequest(fake.client());
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    fake.manage_failure = error.TestSelectionFailure;
    ui.resumeKey(.enter);
    try std.testing.expectEqualStrings("entire old answer", ui.records.items[0].body.items);
    try std.testing.expectEqualStrings("unsent draft", ui.editor.bytes.items);
    fake.manage_failure = null;
    fake.manage_switched = true;
    ui.openResumeRequest(fake.client());
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    ui.resumeKey(.enter);
    try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);
    try std.testing.expectEqualStrings("unsent draft", ui.editor.bytes.items);
}
test "storage controls distinguish listing, archive loading and settings without echoing supplied values" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.manageFailure(.saved_sessions, error.AccessDenied);
    try std.testing.expectEqualStrings("List saved sessions: Permission denied", ui.notice.text);
    const target: session_client.ResumeTarget = .{ .id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".*, .project = "/private-project" };
    ui.manageFailure(.{ .@"resume" = target }, error.InvalidCheckpoint);
    try std.testing.expectEqualStrings("Load .thin/sessions/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.session: InvalidCheckpoint", ui.notice.text);
    ui.manageFailure(.{ .@"resume" = target }, error.ResumeNotFound);
    try std.testing.expectEqualStrings("Load .thin/sessions/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.session: ResumeNotFound", ui.notice.text);
    var invalid = target;
    invalid.id[0] = '\n';
    ui.manageFailure(.{ .@"resume" = invalid }, error.InvalidResumeMagic);
    try std.testing.expectEqualStrings("Load selected session archive: InvalidResumeMagic", ui.notice.text);
    ui.manageFailure(.{ .@"resume" = target }, error.UnsafeResumeFile);
    try std.testing.expectEqualStrings("Open storage for selected session aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa: UnsafeResumeFile", ui.notice.text);
    ui.manageFailure(.{ .@"resume" = target }, error.FileNotFound);
    try std.testing.expectEqualStrings("Resume selected session aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa: FileNotFound", ui.notice.text);
    ui.manageFailure(.{ .@"resume" = target }, error.ConfigurationUnavailable);
    try std.testing.expectEqualStrings(session_client.describe(error.ConfigurationUnavailable), ui.notice.text);
    ui.actionFailure(.{ .proxy_address = "private-address" }, .proxy_address, error.NoSpaceLeft);
    try std.testing.expectEqualStrings("Save settings (~/.thin/config.json): NoSpaceLeft", ui.notice.text);
}

test "welcome keeps repeated resume refusals in order until the terminal fills" {
    var fake: FakeRemote = .{ .saved_fixture = &resume_test_sessions };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.natural_flow = true;
    ui.welcome_enabled = true;
    ui.size = .{ .columns = 48, .rows = 12 };
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .columns = 48, .rows = 12 };
    try replayToolFrame(&ui, &screen);
    for (1..4) |attempt| {
        fake.manage_failure = null;
        try typeDraft(&ui, "/resume");
        try ui.submit();
        try replayToolFrame(&ui, &screen);
        try std.testing.expect(ui.resume_picker != null);
        fake.manage_failure = error.ControllerAttached;
        ui.resumeKey(.enter);
        try replayToolFrame(&ui, &screen);
        try replayToolFrame(&ui, &screen);
        try std.testing.expectEqual(attempt, screen.count("Session open in another terminal"));
        if (attempt == 1) {
            try std.testing.expect(screen.visible("Welcome back"));
            const command = for (&screen.grid, 0..) |row, i| {
                if (std.mem.eql(u8, std.mem.trim(u8, &row, " "), "/resume")) break i;
            } else return error.MissingCommand;
            try std.testing.expect(command > 0 and command + 2 < screen.rows);
            try std.testing.expectEqualStrings("", std.mem.trim(u8, &screen.grid[command - 1], " "));
            try std.testing.expectEqualStrings("", std.mem.trim(u8, &screen.grid[command + 1], " "));
            try std.testing.expect(std.mem.indexOf(u8, &screen.grid[command + 2], "Session open") != null);
        } else try std.testing.expect(!screen.visible("Welcome back"));
    }
    try std.testing.expectEqual(0, fake.submits);
}

test "resume refusal keeps the draft and history with one typed blank row" {
    const Case = struct { err: anyerror, caption: []const u8, async_action: bool };
    for ([_]Case{
        .{ .err = error.ControllerAttached, .caption = "Session open in another terminal. Use it there or disconnect it before /resume.", .async_action = true },
        .{ .err = error.CurrentSessionRunning, .caption = "Cannot switch sessions while the current task is running. Wait for it to finish, then retry /resume.", .async_action = true },
        .{ .err = error.SessionInUse, .caption = "Another writer has the selected session locked. Retry /resume after it releases the session.", .async_action = false },
        .{ .err = error.Busy, .caption = "Cannot switch sessions right now. Try /resume again later.", .async_action = false },
    }) |case| {
        var actions: FakeAsync = .{};
        defer actions.deinit();
        var fake: FakeRemote = .{ .saved_fixture = &resume_test_sessions };
        var harness: UiFixture = .{};
        var ui = harness.init(&fake);
        defer harness.deinit(&ui);
        _ = try ui.add(.assistant, "previous conversation");
        try typeDraft(&ui, "unsent draft");
        ui.openResumeRequest(fake.client());
        try ui.draw();
        testAcknowledgeFullFrame(&ui);
        if (case.async_action) ui.connection.async_actions = actions.channel() else fake.manage_failure = case.err;
        ui.resumeKey(.enter);
        if (case.async_action) {
            try std.testing.expect(actions.requests[0].?.action.manage == .@"resume");
            actions.complete(.none, case.err, false);
            ui.pumpAsync();
        }
        ui.publishCurrentNotice();
        ui.publishCurrentNotice();
        try std.testing.expectEqualStrings("unsent draft", ui.editor.bytes.items);
        try std.testing.expectEqualStrings("previous conversation", ui.records.items[0].body.items);
        try std.testing.expectEqual(@as(usize, 2), ui.records.items.len);
        const warning = &ui.records.items[1];
        try std.testing.expectEqualStrings(case.caption, warning.body.items);
        try std.testing.expectEqual(NoticeLevel.warning, warning.notice_level);
        // Count real terminal rows after the wrapped warning, not decoration
        // in isolation: the next message and the composer both own separators.
        ui.size.columns = 32;
        var screen: @import("../tests/regular_screen.zig").Screen = .{ .columns = 32 };
        try replayToolFrame(&ui, &screen);
        _ = try ui.add(.user, "AFTER");
        try replayToolFrame(&ui, &screen);
        const next = for (screen.grid, 0..) |line, i| {
            if (std.mem.startsWith(u8, &line, "AFTER")) break i;
        } else return error.MissingNextMessage;
        try std.testing.expect(next >= 2);
        try std.testing.expectEqualStrings("", std.mem.trim(u8, &screen.grid[next - 1], " "));
        const final_line = std.mem.trim(u8, &screen.grid[next - 2], " ");
        try std.testing.expect(final_line.len != 0 and std.mem.endsWith(u8, case.caption, final_line));
    }
}
test "resume refusal streaming preview does not split the quote and leaves one screen gap" {
    const Screen = @import("../tests/regular_screen.zig").Screen;
    const abi = @import("../platform/terminal_abi.zig");
    var size = std.mem.zeroes(std.c.winsize);
    size.col = 48;
    size.row = 10;
    var master: c_int = undefined;
    var slave: c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), abi.openpty(&master, &slave, null, null, &size));
    defer _ = std.c.close(slave);
    defer _ = std.c.close(master);
    var terminal = fixture_terminal;
    terminal.fd = slave;
    const Paint = struct {
        fn draw(ui: *Ui, screen: *Screen) !void {
            try ui.draw();
            try screen.replay(ui.frame);
            testAcknowledgeFullFrame(ui);
        }
        fn row(screen: *const Screen, i: usize) []const u8 {
            return if (i < screen.history_len) screen.history[i][0..screen.columns] else screen.grid[i - screen.history_len][0..screen.columns];
        }
        fn lineAt(screen: *const Screen, needle: []const u8) !usize {
            for (0..screen.history_len + screen.rows) |i| if (std.mem.indexOf(u8, row(screen, i), needle) != null) return i;
            return error.MissingLine;
        }
    };
    var fake: FakeRemote = .{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.size = .{ .columns = 48, .rows = 10 };
    ui.natural_flow = true;
    ui.terminal = &terminal;
    var screen: Screen = .{ .columns = 48, .rows = 10, .row = 9 };
    const fill: [960]u8 = @splat('x');
    const paragraph = "> START" ++ fill;
    try ui.appendDraft(.assistant, paragraph);
    try Paint.draw(&ui, &screen);
    try std.testing.expect(ui.records.items[ui.draft.?].stream_written > 0);
    ui.manageFailure(.{ .@"resume" = .{ .id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".* } }, error.CurrentSessionRunning);
    ui.publishCurrentNotice();
    try Paint.draw(&ui, &screen);
    try std.testing.expect(screen.visible("Cannot switch"));
    try std.testing.expect(!ui.records.items[1].output);
    try ui.appendDraft(.assistant, "END");
    try ui.replaceCommitted(&.{.{ .text = paragraph ++ "END" }}, false, true);
    try ui.applyEvent(.{ .finished = .{ .status = .success } }, false, true);
    try Paint.draw(&ui, &screen);
    const first = try Paint.lineAt(&screen, "START");
    const last = try Paint.lineAt(&screen, "END");
    var text_rows: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer text_rows.deinit();
    for (first..last + 1) |i| try text_rows.writer.writeAll(std.mem.trimEnd(u8, Paint.row(&screen, i), " "));
    try std.testing.expectEqualStrings("~ START" ++ fill ++ "END", text_rows.written());
    try std.testing.expectEqual(@as(usize, 1), screen.count("Cannot switch"));
    const end_warning = (try Paint.lineAt(&screen, "Cannot switch")) + ui.records.items[1].lines.len - 1;
    try std.testing.expect(end_warning > last);
    try std.testing.expectEqualStrings("", std.mem.trim(u8, Paint.row(&screen, end_warning + 1), " "));
    try std.testing.expect(std.mem.trim(u8, Paint.row(&screen, end_warning + 2), " ").len != 0);
    _ = try ui.add(.user, "NEXT");
    try Paint.draw(&ui, &screen);
    try std.testing.expectEqual(end_warning + 2, try Paint.lineAt(&screen, "NEXT"));
    try std.testing.expectEqual(@as(usize, 1), screen.count("Cannot switch"));
}

test "resume refusal preview stays visible when a background job exits" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.busy = true;
    ui.size = .{ .columns = 48, .rows = 10 };
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .columns = 48, .rows = 10 };
    const paragraph: [960]u8 = @splat('x');
    try ui.appendDraft(.assistant, &paragraph);
    try replayToolFrame(&ui, &screen);
    ui.manageFailure(.{ .@"resume" = .{ .id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".* } }, error.CurrentSessionRunning);
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(screen.visible("Cannot switch"));
    try ui.applyEvent(.{ .background_completed = .{ .id = .from("job-one"), .command = .from("true"), .result = .success, .duration_ms = 1 } }, false, true);
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(screen.visible("Cannot switch"));
    try std.testing.expectEqual(2, ui.records.items.len);
    try std.testing.expect(!ui.records.items[1].output and !ui.records.items[1].delivery_complete);
}

test "empty resume keeps the short identifier and explains the missing conversation after baseline reset" {
    var fake: FakeRemote = .{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.size = .{ .columns = 64, .rows = 10 };
    const target: session_client.ResumeTarget = .{ .id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".* };
    fake.snapshot.session_id = target.id;
    var outcome: session_client.Outcome = .{
        .switched = true,
        .restored = true,
        .empty_history = true,
        .notice = try target.boundary(ui.allocator),
    };
    defer outcome.deinit(ui.allocator);
    ui.acceptManage(&outcome, true);
    var item = try session_client.ownEvent(ui.allocator, fake.snapshot.control_epoch, .{ .text = "" });
    defer item.deinit();
    item.history_reset = true;
    item.history_display_reset = true;
    item.history_replay = true;
    ui.adoptReplayHistory(&item);
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .columns = 64, .rows = 10 };
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(screen.visible("Resumed session aaaaaaaa"));
    try std.testing.expect(screen.visible("No saved messages to display."));
}

test "resume refusal ownership on success replaces recall but preserves the actual unsent draft" {
    const a = std.testing.allocator;
    var fake: FakeRemote = .{};
    fake.snapshot.input_history = &.{"A previous"};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.withdrawn_draft = try a.dupe(u8, "A withdrawn");
    try typeDraft(&ui, "unsent");
    ui.editor.cursor = 0;
    try ui.navigateInput(false);
    try std.testing.expectEqualStrings("A previous", ui.editor.bytes.items);
    fake.snapshot.input_history = &.{ "B earliest", "B visible" };
    fake.snapshot.session_id = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb".*;
    var outcome = session_client.Outcome{ .switched = true, .restored = true };
    ui.acceptManage(&outcome, true);
    try std.testing.expect(ui.withdrawn_draft == null);
    try std.testing.expectEqualStrings("unsent", ui.editor.bytes.items);
    var item = try session_client.ownEvent(a, fake.snapshot.control_epoch, .{ .user_committed = .{ .id = 1, .text = "B visible" } });
    defer item.deinit();
    item.history_reset = true;
    item.history_replay = true;
    ui.adoptReplayHistory(&item);
    try std.testing.expectEqual(@as(usize, 2), ui.input_history.entries.items.len);
    try ui.navigateInput(false);
    try std.testing.expectEqualStrings("B visible", ui.editor.bytes.items);
    try ui.navigateInput(false);
    try std.testing.expectEqualStrings("B earliest", ui.editor.bytes.items);
}

test "resume refusal presentation does not change another management operation" {
    var actions: FakeAsync = .{};
    defer actions.deinit();
    var fake: FakeRemote = .{};
    var harness: UiFixture = .{};
    var ui = harness.initAsync(&fake, &actions);
    defer harness.deinit(&ui);
    // /new shares the switch_session async purpose, not the /resume cause.
    try std.testing.expect(ui.applyManage(fake.client(), .new_session));
    actions.complete(.none, error.Busy, false);
    ui.pumpAsync();
    try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
    try std.testing.expectEqualStrings("Busy", ui.records.items[0].body.items);
    try std.testing.expect(!ui.records.items[0].notice_blank_around);
}
test "new session explains a connection failure in the selected language" {
    for ([_]bool{ false, true }) |chinese| {
        var actions: FakeAsync = .{};
        defer actions.deinit();
        var fake: FakeRemote = .{};
        var harness: UiFixture = .{};
        var ui = harness.initAsync(&fake, &actions);
        defer harness.deinit(&ui);
        ui.connection.display.chinese = chinese;
        try std.testing.expect(ui.applyManage(fake.client(), .new_session));
        actions.complete(.none, error.Transport, false);
        ui.pumpAsync();
        try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
        try std.testing.expectEqualStrings(if (chinese) "连接异常，/new 未能切换到新会话" else "Connection error during /new. Could not switch to a new session.", ui.records.items[0].body.items);
    }
}
test "resume picker holds live draft stream rows until it closes" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var fake: FakeRemote = .{ .saved_fixture = &resume_test_sessions };
    fake.snapshot.busy = true;
    var ui = remoteUi(&fake, &bridge, &cancel);
    defer ui.deinit();
    try seedShiftDraft(&ui);
    const index = ui.draft.?;
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try std.testing.expect(ui.records.items[index].stream_written != 0);
    ui.openResumeRequest(fake.client());
    try ui.draw();
    try std.testing.expect(ui.frame_resume_generation != null);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(ui.resume_picker.?.generation, ui.displayed_resume_generation.?);
    const written = ui.records.items[index].stream_written;
    const base = ui.records.items[index].stream.?.base;
    const history = ui.menu_history.?.above.len + ui.menu_history.?.borrowed.len;
    try ui.appendDraft(.assistant, "stream-row-035 abcdefghijklmnopqrstuvwxyz abcdefghijklmnop\nstream-row-036 abcdefghijklmnopqrstuvwxyz abcdefghijklmnop\n");
    try ui.draw();
    try std.testing.expectEqual(@as(usize, 0), ui.records.items[index].pending_stream_rows);
    try std.testing.expectEqual(history, ui.frame_menu_history.?.above.len + ui.frame_menu_history.?.borrowed.len);
    for (ui.frame_records) |entry| if (entry.record_id == ui.records.items[index].id) {
        try std.testing.expectEqual(@as(usize, 0), entry.stream_rows);
        try std.testing.expect(!entry.metadata_staged);
    };
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(written, ui.records.items[index].stream_written);
    try std.testing.expectEqual(base, ui.records.items[index].stream.?.base);
    ui.closeResumePicker();
    try ui.draw();
    try std.testing.expect(ui.records.items[index].pending_stream_rows != 0);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expect(ui.records.items[index].stream_written > written);
    try std.testing.expect(ui.records.items[index].stream.?.base > base);
}
test "Escape and Ctrl+D on a ready resume picker only close the picker" {
    var fake: FakeRemote = .{ .saved_fixture = &resume_test_sessions };
    fake.snapshot.busy = true;
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    try typeDraft(&ui, "draft");
    for ([_][]const u8{ "\x1b", "\x04\r" }) |keys| {
        ui.openResumeRequest(fake.client());
        try std.testing.expect(ui.resume_picker != null);
        try ui.draw();
        testAcknowledgeFullFrame(&ui);
        try ui.feedInput(keys);
        try ui.parser.expireEscape(.{ .context = &ui, .emit_fn = Ui.key });
        try std.testing.expect(ui.resume_picker == null and !ui.stop_open and ui.busy and !ui.exitAuthorized());
        try std.testing.expectEqualStrings("draft", ui.editor.bytes.items);
    }
    try std.testing.expectEqual(@as(usize, 2), fake.manages);
    try std.testing.expectEqual(@as(usize, 0), fake.cancels);
    try std.testing.expectEqual(@as(usize, 0), fake.detaches);
    try std.testing.expectEqual(@as(usize, 0), fake.cancel_clears);
}
test "resume loading approval Escape denies without consuming list ownership" {
    var actions: FakeAsync = .{};
    defer actions.deinit();
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var fake: FakeRemote = .{};
    fake.snapshot.busy = true;
    fake.snapshot.launcher_dir = "/one";
    var ui = remoteUi(&fake, &bridge, &cancel);
    defer ui.deinit();
    ui.connection.async_actions = actions.channel();
    try typeDraft(&ui, "unsent draft");
    ui.openResumeRequest(fake.client());
    const launcher = ui.resume_pending.?.launcher.?;
    try std.testing.expect(launcher.ptr != fake.snapshot.launcher_dir.?.ptr);
    fake.item = try session_client.ownEvent(std.testing.allocator, fake.snapshot.control_epoch, .{ .permission = .{ .id = 33, .tool_name = "bash", .description = "dangerous operation" } });
    try ui.pumpRemote();
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(?u64, 33), ui.displayed_permission);
    ui.parser.stop_feed = false;
    try Ui.key(&ui, .escape);
    try std.testing.expect(ui.parser.stop_feed);
    try std.testing.expectEqual(@as(usize, 2), actions.next);
    try std.testing.expect(actions.requests[0].?.action.manage == .saved_sessions);
    const approval = actions.requests[1].?.action.approve;
    try std.testing.expectEqual(@as(u64, 33), approval.id);
    try std.testing.expectEqual(r.Decision.deny, approval.decision);
    try std.testing.expect(!std.mem.eql(u8, ui.notice.text, "Ready"));
    try std.testing.expect(ui.resume_pending.?.launcher.?.ptr == launcher.ptr);
    try std.testing.expectEqualStrings("unsent draft", ui.editor.bytes.items);
    try std.testing.expectEqual(@as(usize, 0), fake.submits);
    const sessions = try std.testing.allocator.dupe(session_client.SavedSession, &resume_test_sessions);
    actions.complete(.{ .managed = .{ .saved_sessions = sessions } }, null, false);
    ui.pumpAsync();
    try std.testing.expect(ui.resume_pending == null);
    try std.testing.expect(ui.resume_picker.?.launcher.?.ptr == launcher.ptr);
    try std.testing.expect(ui.resume_picker.?.sessions.ptr == sessions.ptr);
    actions.complete(.none, null, false);
    ui.pumpAsync();
    try std.testing.expect(ui.permission == null);
    try std.testing.expect(!publishedNotice(&ui, "Request denied"));
    try std.testing.expectEqualStrings("unsent draft", ui.editor.bytes.items);
    try std.testing.expectEqual(@as(usize, 0), fake.submits);
}
test "resume loading Ctrl+D ignores a late failed listing without losing the draft" {
    var actions: FakeAsync = .{};
    defer actions.deinit();
    var fake: FakeRemote = .{};
    var harness: UiFixture = .{};
    var ui = harness.initAsync(&fake, &actions);
    defer harness.deinit(&ui);
    try typeDraft(&ui, "keep draft");
    ui.openResumeRequest(fake.client());
    try std.testing.expect(ui.resume_pending != null);
    try ui.feedInput("\x04\r");
    try std.testing.expect(ui.resume_pending == null);
    const notice_event = ui.notice.event;
    actions.complete(.none, error.Transport, false);
    ui.pumpAsync();
    try std.testing.expect(ui.resume_picker == null and ui.notice.event == notice_event and !ui.exitAuthorized());
    try std.testing.expectEqualStrings("keep draft", ui.editor.bytes.items);
    try std.testing.expectEqual(@as(usize, 0), fake.submits);
}

test "resume loading Escape cancels intent and ignores late list without cancelling task" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var fake: FakeRemote = .{};
    fake.snapshot.busy = true;
    fake.snapshot.launcher_dir = "/one";
    var ui = remoteUi(&fake, &bridge, &cancel);
    defer ui.deinit();
    ui.busy = true;
    try typeDraft(&ui, "pending draft");
    ui.resume_pending = .{ .epoch = fake.snapshot.control_epoch, .session_id = fake.snapshot.session_id, .launcher = try std.testing.allocator.dupe(u8, "/one") };
    try Ui.key(&ui, .escape);
    try std.testing.expect(ui.resume_pending == null and ui.parser.stop_feed);
    try std.testing.expectEqual(@as(usize, 0), fake.cancels);
    const sessions = try std.testing.allocator.dupe(session_client.SavedSession, &resume_test_sessions);
    var late: session_client.Outcome = .{ .saved_sessions = sessions };
    defer late.deinit(std.testing.allocator);
    ui.acceptManage(&late, true);
    try std.testing.expect(ui.resume_picker == null);
    try std.testing.expect(sessions.ptr == late.saved_sessions.?.ptr);
    try std.testing.expectEqualStrings("pending draft", ui.editor.bytes.items);
}
test "remote delivery requires a complete fresh frame and retries failed admission" {
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    try pumpStageEvent(&ui, &fake, 1, .{ .state = .calling_model });
    try ui.draw();
    ui.finishFrame(); // Partial frame must not be proof.
    try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
    ui.frame_offset = ui.frame.len;
    ui.frame_fresh = false;
    ui.finishFrame();
    try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
    try ui.draw();
    ui.frame_offset = ui.frame.len;
    fake.ack_failure = true;
    ui.finishFrame();
    try std.testing.expectEqual(@as(u64, 1), ui.delivery_proven);
    try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
    fake.ack_failure = false;
    ui.retryDeliveryAck();
    try std.testing.expectEqual(@as(u64, 9), fake.ack_epoch);
    try std.testing.expectEqual(@as(u64, 1), fake.ack_sequence);
    try std.testing.expectEqual(@as(usize, 1), fake.ack_count);
}

test "terminal features resume filters duplicate titles by ID and rejects stale Enter" {
    try text.initLocale();
    var actions: FakeAsync = .{};
    defer actions.deinit();
    var fake: FakeRemote = .{ .project_dir = "/work/本地项目" };
    var harness: UiFixture = .{};
    var ui = harness.initAsync(&fake, &actions);
    defer harness.deinit(&ui);
    ui.openResumeRequest(fake.client());
    const sessions = try std.testing.allocator.dupe(session_client.SavedSession, &resume_test_sessions);
    actions.complete(.{ .managed = .{ .saved_sessions = sessions } }, null, false);
    ui.pumpAsync();
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("无");
    try std.testing.expectEqual(@as(usize, 0), ui.resume_picker.?.itemCount());
    try ui.feedInput("\x7f");
    try std.testing.expectEqual(@as(usize, 2), ui.resume_picker.?.itemCount());
    try ui.feedInput("\x1b[200~同一\x01BBB\x1b[201~\r");
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\r");
    try std.testing.expect(ui.resume_picker.?.paste_lossy and actions.next == 1);
    try ui.feedInput("\x15");
    try ui.feedInput("本地项目 同一 BBB\r");
    try std.testing.expectEqual(@as(usize, 1), ui.resume_picker.?.itemCount());
    try std.testing.expectEqual(@as(usize, 1), actions.next);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "bbbbbbbb") != null);
    testAcknowledgeFullFrame(&ui);
    ui.resumeKey(.enter);
    const target = actions.requests[1].?.action.manage.@"resume";
    try std.testing.expectEqualStrings(&resume_test_sessions[1].id, &target.id);
    actions.complete(.{ .managed = .{ .switched = true, .restored = true, .notice = try target.boundary(ui.allocator) } }, null, true);
    ui.pumpAsync();
}
