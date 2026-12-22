test "regression paste-tail Escape timeout cannot withdraw queued FollowUp" {
    try pasteTailEscapeRegression(&.{"\x1b[200~\x1b[201~\x1b"}, false);
}
test "regression split paste terminator Escape cannot revive after feed resets taint" {
    try pasteTailEscapeRegression(&.{ "\x1b[200~\x1b[20", "1~\x1b" }, true);
}
test "regression delayed paste-tail Escape retains provenance across fresh empty reads" {
    try pasteTailEscapeRegression(&.{"\x1b[200~\x1b[201~\x1b"}, true);
}
test "regression idle Custom Ctrl-C cancels child before parent via parser" {
    var fixture: PreferenceFixture = .{};
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    ui.connection = fixture.connection();
    ui.openSettingsMenu();
    ui.settings_menu.selected = 1;
    ui.openSettingsValue(.command_timeout_ms, fixture.state);
    ui.settings_menu.selected = try customPreferenceOption(ui.settings_value_picker.?);
    ui.settings_value_picker.?.beginCustom();
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("123.456", sink);
    try std.testing.expect(ui.settings_value_picker.?.editing);
    try std.testing.expectEqualStrings("123.456", ui.settings_value_picker.?.input[0..ui.settings_value_picker.?.input_len]);
    try ui.parser.feed("\x03", sink);
    try std.testing.expect(!ui.settings_value_picker.?.editing);
    try std.testing.expect(ui.settings_open and !ui.stop_open);
    try std.testing.expectEqual(@as(usize, 0), ui.settings_value_picker.?.input_len);
    try ui.parser.feed("\x03", sink);
    try std.testing.expect(ui.settings_value_picker == null and ui.settings_open);
    try std.testing.expectEqual(@as(usize, 1), ui.settings_menu.selected);
    try ui.parser.feed("\x03", sink);
    try std.testing.expect(!ui.settings_open and !ui.stop_open and !cancel.isRequested());
    try std.testing.expectEqual(@as(usize, 0), fixture.calls);
}
test "regression idle selectors Ctrl-C reaches child modal via parser" {
    for (0..3) |kind| {
        var cancel: p.Cancellation = .{};
        var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
        defer bridge.deinit();
        var ui = fixtureUi(&bridge, &cancel);
        defer ui.deinit();
        switch (kind) {
            0 => {
                ui.openSettingsMenu();
                ui.openSettingsModel(.image, ui.connection.current());
            },
            1 => ui.openModelPicker(),
            2 => ui.openProviderPicker(),
            else => unreachable,
        }
        const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
        if (kind < 2) try ui.parser.feed("query", sink);
        try ui.parser.feed("\x03", sink);
        try std.testing.expect(!ui.settingsModelOpen() and ui.model_picker == null and !ui.provider_open);
        if (kind == 0) {
            try std.testing.expect(ui.settings_open);
            try std.testing.expectEqual(@as(usize, 3), ui.settings_menu.selected);
            try std.testing.expectEqualStrings("", ui.editor.bytes.items);
        }
        try std.testing.expect(!ui.stop_open and !cancel.isRequested());
    }
}
test "regression Ctrl-C still confirms busy or pending queue and keeps idle composer" {
    for (0..3) |kind| {
        var cancel: p.Cancellation = .{};
        var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
        defer bridge.deinit();
        var ui = fixtureUi(&bridge, &cancel);
        defer ui.deinit();
        ui.busy = kind == 0;
        if (kind == 1) {
            _ = try ui.inbox.enqueue(std.testing.allocator, .follow_up, "pending");
            ui.openSettingsMenu(); // Queue confirmation outranks the idle modal.
        }
        const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
        if (kind != 1) try ui.parser.feed("keep draft", sink);
        try ui.parser.feed("\x03", sink);
        try std.testing.expectEqual(kind != 2, ui.stop_open);
        try std.testing.expect(!ui.stop_danger and !cancel.isRequested());
        if (kind != 1) try std.testing.expectEqualStrings("keep draft", ui.editor.bytes.items);
        if (kind == 1) try std.testing.expectEqual(@as(usize, 1), ui.inbox.snapshot().follow_up);
    }
}
test "inline stop retains conversation queue and draft through selection and dismissal" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    ui.connection.current_fn = FixtureConnection.configuredCurrent;
    defer ui.deinit();
    ui.busy = true;
    _ = try ui.add(.user, "prior stop conversation");
    _ = try ui.inbox.enqueue(std.testing.allocator, .steering, "keep-steer");
    _ = try ui.inbox.enqueue(std.testing.allocator, .follow_up, "keep-follow");
    try std.testing.expect(try ui.editor.insert("same draft"));
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try replayToolFrame(&ui, &screen);
    ui.openStop();
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expect(screen.visible("prior stop conversation"));
    try std.testing.expect(screen.visible("keep-steer"));
    try std.testing.expect(screen.visible("keep-follow"));
    try std.testing.expect(std.mem.indexOf(u8, &screen.grid[screen.row], "Task running | Current task 1 Next turn 1: [> Continue / Stop and clear queue]") != null);
    try std.testing.expectEqualStrings("same draft", ui.editor.bytes.items);
    try std.testing.expect(ui.displayed_stop == null);
    testAcknowledgeFullFrame(&ui);
    try Ui.key(&ui, .right);
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expect(std.mem.indexOf(u8, &screen.grid[screen.row], "> Stop and clear") != null);
    testAcknowledgeFullFrame(&ui);
    try Ui.key(&ui, .left);
    try replayToolFrame(&ui, &screen);
    try Ui.key(&ui, .enter);
    try std.testing.expect(!ui.stop_open and !cancel.isRequested());
    try std.testing.expectEqual(@as(usize, 2), ui.inbox.snapshot().steering + ui.inbox.snapshot().follow_up);
    ui.openStop();
    try replayToolFrame(&ui, &screen);
    try Ui.key(&ui, .escape);
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(!ui.stop_open and !cancel.isRequested());
    try std.testing.expectEqualStrings("same draft", ui.editor.bytes.items);
    try std.testing.expect(screen.visible("same draft"));
    try std.testing.expectEqual(@as(usize, 2), ui.inbox.snapshot().steering + ui.inbox.snapshot().follow_up);
}
test "inline stop keeps unrelated persistent hint without repeating queue counts" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.busy = true;
    _ = try ui.inbox.enqueue(std.testing.allocator, .steering, "retained queue");
    ui.openStop();
    ui.setNotice(.operation_pending, "Action pending. Draft kept.");
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expect(screen.visible("Action pending. Draft kept."));
    try std.testing.expect(screen.visible("Current task 1 Next turn 0"));
    try std.testing.expect(ui.frame_stop != null);
}
test "higher priority input owners hide confirmations and frame authority" {
    for (0..4) |owner| {
        for (1..4) |combination| {
            var cancel: p.Cancellation = .{};
            var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
            defer bridge.deinit();
            var ui = fixtureUi(&bridge, &cancel);
            defer ui.deinit();
            defer {
                ui.secret_mode = false;
                ui.secret_quarantine = false;
                ui.codex_open = false;
                ui.codex_opening = false;
            }
            if (combination & 1 != 0) {
                try bridge.host().emit_fn(&bridge, .{ .permission = .{ .id = 12, .tool_name = "bash", .description = "preview" } }, &cancel);
                var item = bridge.pop().?;
                try ui.event(item);
                item.deinit();
            }
            if (combination & 2 != 0) {
                ui.busy = true;
                ui.openStop();
            }
            switch (owner) {
                0 => ui.secret_mode = true,
                1 => ui.secret_quarantine = true,
                2 => ui.codex_open = true,
                else => ui.codex_opening = true,
            }
            var screen: @import("../tests/regular_screen.zig").Screen = .{};
            try ui.draw();
            try screen.replay(ui.frame);
            try std.testing.expect(ui.frame_permission == null and ui.frame_stop == null);
            try std.testing.expect(!screen.visible("Allow once") and !screen.visible("Task running"));
            if (owner == 2) try std.testing.expect(screen.visible("Waiting for Codex login..."));
        }
    }
}
test "wrapped confirmation requires every row and narrow fallback never grants authority" {
    for ([_]bool{ false, true }) |approval| {
        var cancel: p.Cancellation = .{};
        var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
        defer bridge.deinit();
        var ui = fixtureUi(&bridge, &cancel);
        defer ui.deinit();
        ui.size = .{ .columns = if (approval) 17 else 26, .rows = 24 };
        if (approval) {
            try bridge.host().emit_fn(&bridge, .{ .permission = .{ .id = 12, .tool_name = "bash", .description = "preview" } }, &cancel);
            var item = bridge.pop().?;
            try ui.event(item);
            item.deinit();
        } else {
            ui.busy = true;
            ui.openStop();
        }
        var screen: @import("../tests/regular_screen.zig").Screen = .{ .columns = ui.size.columns };
        try ui.draw();
        try screen.replay(ui.frame);
        try std.testing.expect(ui.frame_composer_rows > 1 and ui.frame_composer_rows <= 3);
        var joined: std.ArrayList(u8) = .empty;
        defer joined.deinit(std.testing.allocator);
        for (screen.row + 1 - ui.frame_composer_rows..screen.row + 1) |row| {
            try joined.appendSlice(std.testing.allocator, std.mem.trimEnd(u8, screen.grid[row][0 .. screen.columns - 1], " "));
        }
        const expected = if (approval) " Allow once  Deny " else "Task running | Current task 0 Next turn 0: [> Continue / Stop task]";
        // Wrapping can split at spaces, so compare after removing spaces from both.
        var actual_compact: std.ArrayList(u8) = .empty;
        defer actual_compact.deinit(std.testing.allocator);
        for (joined.items) |byte| if (byte != ' ') {
            try actual_compact.append(std.testing.allocator, byte);
        };
        var expected_compact: std.ArrayList(u8) = .empty;
        defer expected_compact.deinit(std.testing.allocator);
        for (expected) |byte| if (byte != ' ') {
            try expected_compact.append(std.testing.allocator, byte);
        };
        try std.testing.expectEqualStrings(expected_compact.items, actual_compact.items);
        if (approval) try std.testing.expectEqual(@as(?u64, 12), ui.frame_permission) else try std.testing.expect(ui.frame_stop != null);
        testAcknowledgeFullFrame(&ui);
        ui.resize(.{ .columns = 12, .rows = 24 });
        try ui.draw();
        if (approval) try std.testing.expect(ui.frame_permission == null) else try std.testing.expect(ui.frame_stop == null);
        try std.testing.expect(!cancel.isRequested() and bridge.answer == null);
    }
}
test "stop clear requires fresh complete ACK and independent dangerous Enter with draft kept" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    ui.busy = true; // Undefined fixture Runtime must never be dereferenced.
    _ = try ui.inbox.enqueue(std.testing.allocator, .steering, "queued steer");
    _ = try ui.inbox.enqueue(std.testing.allocator, .follow_up, "queued followup");
    try std.testing.expect(try ui.editor.insert("keep my draft"));
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("\x03\x1b[C\r", sink);
    try std.testing.expect(ui.stop_open and !ui.stop_danger and !cancel.isRequested());
    try std.testing.expect(ui.inbox.snapshot().confirming);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "> Continue") != null);
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\x1b[C\r", sink);
    try std.testing.expect(ui.stop_danger and !cancel.isRequested());
    try ui.parser.feed("\r", sink); // No frame yet: no authorization.
    try std.testing.expect(!cancel.isRequested() and !ui.stop_danger);
    try ui.parser.feed("\x1b[C", sink); // Reselect after a pre-ACK/held Enter.
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "> Stop and clear") != null);
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r\x03", sink);
    try std.testing.expect(cancel.isRequested() and !ui.stop_open);
    try std.testing.expect(ui.inbox.snapshot().newest_id == null);
    try std.testing.expectEqual(@as(usize, 0), ui.inbox.snapshot().steering + ui.inbox.snapshot().follow_up);
    try std.testing.expectEqualStrings("keep my draft", ui.editor.bytes.items);
}
test "stop modal rejects queue revision resize paste and repeated CtrlC authority" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    ui.busy = true;
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("\x03", sink);
    try ui.parser.feed("\x1b[B", sink);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    _ = try ui.inbox.enqueue(std.testing.allocator, .follow_up, "raced message");
    try ui.parser.feed("\r", sink);
    try std.testing.expect(!cancel.isRequested() and !ui.stop_danger);
    try ui.parser.feed("\x1b[C", sink);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    ui.resize(.{ .columns = 18, .rows = 7 });
    try ui.parser.feed("\r", sink);
    try std.testing.expect(!cancel.isRequested());
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try std.testing.expect(ui.displayed_stop == null);
    try ui.parser.feed("\r", sink);
    try std.testing.expect(!cancel.isRequested());
    ui.resize(.{ .columns = 80, .rows = 24 });
    try ui.parser.feed("\x03\r", sink);
    try std.testing.expect(!ui.stop_danger and !cancel.isRequested());
    try ui.parser.feed("\x1b[C", sink);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\x1b[200~\r\x1b[201~\r", sink);
    try std.testing.expect(!cancel.isRequested());
    // The discarded paste tail cannot confirm; fresh Esc solely dismisses.
    ui.parser.pasted = false;
    ui.parser.batch_paste = false;
    try Ui.key(&ui, .escape);
    try std.testing.expect(!ui.stop_open and !ui.inbox.snapshot().confirming);
    try std.testing.expectEqual(@as(usize, 1), ui.inbox.snapshot().follow_up);
}
test "Escape withdraws exact newest plain text once and preserves existing draft" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    ui.busy = true;
    _ = try ui.inbox.enqueue(std.testing.allocator, .steering, "first");
    _ = try ui.inbox.enqueue(std.testing.allocator, .follow_up, "newest 中文");
    try Ui.key(&ui, .escape);
    try std.testing.expectEqualStrings("newest 中文", ui.editor.bytes.items);
    try std.testing.expectEqual(@as(usize, 1), ui.inbox.snapshot().steering);
    try Ui.key(&ui, .escape);
    try std.testing.expectEqualStrings("newest 中文", ui.editor.bytes.items);
    try std.testing.expect(!cancel.isRequested());
    ui.wipeEditor();
    try Ui.key(&ui, .escape);
    try std.testing.expectEqualStrings("first", ui.editor.bytes.items);
    try std.testing.expect(!cancel.isRequested());
    ui.wipeEditor();
    try Ui.key(&ui, .cancel); // No real worker, but busy confirmation still safe.
    try Ui.key(&ui, .escape);
    try std.testing.expect(!cancel.isRequested() and !ui.stop_open);
    ui.busy = false;
    try std.testing.expect(try ui.editor.insert("idle draft"));
    try Ui.key(&ui, .cancel);
    try std.testing.expectEqualStrings("idle draft", ui.editor.bytes.items);
}
test "user committed is owned display only and permission cleared matches exact id" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    try bridge.host().emit_fn(&bridge, .{ .user_committed = .{ .id = 9, .text = "injected actual text" } }, &cancel);
    var item = bridge.pop().?;
    try ui.event(item);
    item.deinit();
    try std.testing.expectEqualStrings("injected actual text", ui.records.items[0].body.items);
    try std.testing.expectEqual(@as(usize, 0), ui.input_history.entries.items.len);
    try bridge.host().emit_fn(&bridge, .{ .permission = .{ .id = 10, .tool_name = "bash", .description = "approval" } }, &cancel);
    item = bridge.pop().?;
    try ui.event(item);
    item.deinit();
    try bridge.host().emit_fn(&bridge, .{ .permission_cleared = 9 }, &cancel);
    item = bridge.pop().?;
    try ui.event(item);
    item.deinit();
    try std.testing.expect(ui.permission != null);
    try bridge.host().emit_fn(&bridge, .{ .permission_cleared = 10 }, &cancel);
    item = bridge.pop().?;
    try ui.event(item);
    item.deinit();
    try std.testing.expect(ui.permission == null);
}
test "ordinary submission preserves draft and pending queue after owner change" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var old_runtime: r.Runtime = undefined;
    var new_runtime: r.Runtime = undefined;
    var fixture = AuthFixture{ .configured = true, .runtime = &new_runtime };
    var ui = fixtureUi(&bridge, &cancel);
    ui.connection = fixture.connection();
    defer ui.deinit();
    ui.queue_owner = .{ .runtime = &old_runtime, .session = null };
    _ = try ui.inbox.enqueue(std.testing.allocator, .follow_up, "old session pending");
    try std.testing.expect(try ui.editor.insert("new draft"));
    try Ui.key(&ui, .enter);
    try std.testing.expectEqualStrings("new draft", ui.editor.bytes.items);
    try std.testing.expectEqual(@as(usize, 1), ui.inbox.snapshot().follow_up);
    try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);
    try std.testing.expectEqual(@as(usize, 0), ui.input_history.entries.items.len);
    try std.testing.expect(!ui.busy and ui.future == null and !ui.exitAuthorized());
    try std.testing.expect(std.mem.find(u8, ui.notice.text, "Ctrl+C") != null);
    ui.inbox.pauseClaims(true);
    try std.testing.expect(ui.inbox.cancelClear(ui.inbox.snapshot().revision, &cancel));
    try std.testing.expect(ui.queueOwnerMatches());
}
test "queued launch waits for joined success preserves draft and restores OOM without duplicate history" {
    const cfg = @import("../core/config.zig");
    var config = cfg.Config{ .provider = .{ .base_url = "http://localhost/fixture" }, .model = .{ .name = "fixture-model", .context_tokens = 32768, .protocol = .chat } };
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var fixture = AuthFixture{ .configured = true };
    var runtime = try r.Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &fixture, .call_fn = AuthFixture.call }, .{ .context = &fixture, .schemas = &.{}, .prepare_fn = AuthFixture.prepare, .execute_fn = AuthFixture.execute }, bridge.host(), "");
    defer runtime.deinit();
    fixture.runtime = &runtime;
    var ui = fixtureUi(&bridge, &cancel);
    ui.connection = fixture.connection();
    defer ui.deinit();
    try std.testing.expect(try ui.editor.insert("first prompt"));
    try ui.submit();
    try std.testing.expect(runtime.inbox == &ui.inbox);
    try std.testing.expect(try ui.editor.insert("followup prompt"));
    try Ui.key(&ui, .follow_up);
    try std.testing.expectEqual(@as(usize, 1), ui.inbox.snapshot().follow_up);
    try std.testing.expect(try ui.editor.insert("unfinished draft"));
    try ui.dispatchNext();
    try std.testing.expectEqual(@as(usize, 1), ui.input_history.entries.items.len);
    try ui.complete();
    try std.testing.expect(runtime.inbox == null and ui.attached_runtime == null);
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    ui.allocator = failing.allocator();
    try ui.dispatchNext();
    ui.allocator = std.testing.allocator;
    try std.testing.expect(!ui.busy and ui.future == null);
    try std.testing.expectEqual(@as(usize, 1), ui.inbox.snapshot().follow_up);
    try std.testing.expectEqual(@as(usize, 1), ui.input_history.entries.items.len);
    try std.testing.expectEqualStrings("unfinished draft", ui.editor.bytes.items);
}
test "configure enables same-process submit without sending secrets or commands" {
    const cfg = @import("../core/config.zig");
    var config = cfg.Config{ .provider = .{ .base_url = "http://localhost/fixture" }, .model = .{ .name = "fixture-model", .context_tokens = 32768, .protocol = .chat } };
    var cancel = p.Cancellation{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var fixture = AuthFixture{};
    var runtime = try r.Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &fixture, .call_fn = AuthFixture.call }, .{ .context = &fixture, .schemas = &.{}, .prepare_fn = AuthFixture.prepare, .execute_fn = AuthFixture.execute }, bridge.host(), "");
    defer runtime.deinit();
    fixture.runtime = &runtime;
    var ui = fixtureUi(&bridge, &cancel);
    ui.connection = fixture.connection();
    defer ui.deinit();
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("not-yet\r", sink);
    try std.testing.expectEqual(@as(usize, 0), fixture.calls);
    try std.testing.expectEqual(@as(usize, 0), runtime.messages().len);
    try std.testing.expectEqual(@as(usize, 0), ui.input_history.entries.items.len);
    try ui.parser.feed("/login\r", sink);
    try ui.parser.feed("\x1b[200~sk-fixture-secret\x1b[201~", sink);
    try ui.parser.feed("\rsecret-tail", sink);
    try std.testing.expectEqualStrings("Ready", ui.notice.text);
    try std.testing.expect(publishedNotice(&ui, "Saved locally. Send a message to connect."));
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "Saved locally. Send a message to connect.") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "Esc closes") == null);
    try std.testing.expect(!ui.secret_mode and !ui.secret_quarantine);
    try std.testing.expect(std.mem.find(u8, ui.frame, "sk-fixture-secret") == null);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(usize, 1), fixture.saves);
    try std.testing.expectEqual(@as(usize, 0), fixture.calls);
    try std.testing.expectEqual(@as(usize, 3), ui.records.items.len);
    try expectNoticeRow(&ui.records.items[0], .failure, "Use /login to sign in to the selected provider.");
    try expectCommandInput(&ui.records.items[1], "/login");
    try expectNoticeRow(&ui.records.items[2], .plain, "Saved locally. Send a message to connect.");
    for (ui.secret.bytes) |b| try std.testing.expectEqual(@as(u8, 0), b);
    try ui.parser.feed("/login\r", sink);
    try std.testing.expect(!ui.secret_mode);
    try std.testing.expectEqual(@as(usize, 1), fixture.saves);
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 5), ui.records.items.len);
    try expectCommandInput(&ui.records.items[3], "/login");
    try expectNoticeRow(&ui.records.items[4], .warning, "Already configured; /login does not replace this session");
    try ui.parser.feed("hello\r", sink);
    try std.testing.expect(ui.busy);
    try ui.complete();
    try std.testing.expectEqual(@as(usize, 1), fixture.calls);
    try std.testing.expectEqualStrings("hello", runtime.messages()[0].blocks[0].text);
    try std.testing.expectEqual(@as(usize, 1), ui.input_history.entries.items.len);
    try std.testing.expectEqualStrings("hello", ui.input_history.entries.items[0]);
    var user_count: usize = 0;
    for (ui.records.items) |record| {
        if (record.kind == .user) {
            user_count += 1;
            try std.testing.expectEqualStrings("hello", record.body.items);
        }
        try std.testing.expect(std.mem.find(u8, record.body.items, "sk-fixture-secret") == null);
    }
    try std.testing.expectEqual(@as(usize, 1), user_count);
}
test "subagent task rows sit above the actual composer without entering native history" {
    var fake: FakeRemote = .{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.natural_flow = true;
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try screen.replay("prior shell content");
    _ = try ui.editor.insert("first row\nsecond draft row");
    ui.editor.cursor = 2;
    try replayToolFrame(&ui, &screen);
    const original_height = ui.tail_height;
    const cursor_col = screen.col;
    const draft_row = screen.row;
    try std.testing.expectEqual(@as(usize, 2), ui.tail_composer_rows);
    try std.testing.expectEqual(@as(usize, 0), ui.tail_task_rows);
    const tasks = &fake.snapshot.tasks;
    var children = [_]subagent_status.Row{ .{ .id = 8, .name = .from("alpha"), .detail = .from("reading") }, .{ .id = 2, .name = .from("beta"), .phase = .completed, .unread = 2 }, .{ .id = 7, .name = .from("gamma"), .phase = .blocked }, .{ .id = 24, .name = .from("delta") }, .{ .id = 1, .name = .from("epsilon") }, .{ .id = 90, .name = .from("zeta") } };
    for ([_]usize{ 1, 2, 3, 6 }) |n| {
        tasks.rows = children[0..n];
        tasks.revision += 1;
        try replayToolFrame(&ui, &screen);
        const span = 1 + n + 1 + (n -| 3); // Heading plus tasks, with two lines per active task.
        try std.testing.expectEqual(span, ui.tail_task_rows);
        try std.testing.expectEqual(original_height + span + 2, ui.tail_height);
        try std.testing.expectEqual(draft_row + span + 2, screen.row);
        try std.testing.expectEqual(cursor_col, screen.col);
        const first = screen.row - span - 1;
        try std.testing.expect(std.mem.startsWith(u8, &screen.grid[first - 1], "Subagents ~ "));
        try std.testing.expectEqualStrings("", std.mem.trimEnd(u8, &screen.grid[screen.row - 2], " "));
        try std.testing.expectEqualStrings("Ready", std.mem.trimEnd(u8, &screen.grid[screen.row - 1], " "));
        try std.testing.expect(std.mem.startsWith(u8, &screen.grid[first], "  ~ #8 alpha"));
        try std.testing.expectEqualStrings("    ~ reading", std.mem.trimEnd(u8, &screen.grid[first + 1], " "));
        if (n >= 2) try std.testing.expect(std.mem.find(u8, &screen.grid[first + 2], "2 unread") != null);
        if (n >= 3) try std.testing.expect(std.mem.startsWith(u8, &screen.grid[first + 3], "  ! #7 gamma"));
        for (children[0..n]) |child| try std.testing.expect(screen.visible(child.name.slice()));
        try Ui.key(&ui, .page_down);
        try std.testing.expectEqual(@as(usize, 0), ui.task_top);
    }
    const history = screen.history_len;
    tasks.revision += 1; // Revision alone is not a visible change.
    ui.resize_waiting = true;
    ui.observeAdvisories();
    try std.testing.expect(ui.resize_waiting);
    children[0].phase = .stopping; // The UI cannot borrow last frame's backend storage.
    ui.observeAdvisories();
    try std.testing.expect(!ui.resize_waiting);
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(screen.visible("stopping"));
    tasks.* = .{};
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(original_height, ui.tail_height);
    try std.testing.expectEqual(draft_row, screen.row);
    try std.testing.expectEqual(cursor_col, screen.col);
    try std.testing.expect(!screen.visible("alpha") and screen.visible("prior shell content"));
    try std.testing.expectEqual(history, screen.history_len);
    try std.testing.expectEqualStrings("first row\nsecond draft row", ui.editor.bytes.items);
    try std.testing.expectEqual(@as(usize, 2), ui.editor.cursor);
}

test "quick input recall waits for acceptance and preserves a parked draft" {
    const a = std.testing.allocator;
    var fake: FakeRemote = .{};
    var actions: FakeAsync = .{};
    defer actions.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initAsync(&fake, &actions);
    defer harness.deinit(&ui);

    try std.testing.expect(try ui.editor.insert("/q rejected"));
    try ui.submit();
    actions.complete(.none, error.InvalidInput, false);
    ui.pumpAsync();
    try quick_ui.pump(&ui);
    try std.testing.expect(ui.input_history.target(false) == null);

    ui.input_history.commit(a, try ui.input_history.prepare(a, "main task"));
    try std.testing.expect(try ui.editor.insert("/q 现在进度如何？"));
    try ui.submit();
    try std.testing.expect(try ui.editor.insert("draft"));
    try Ui.key(&ui, .home);
    try Ui.key(&ui, .up);
    try std.testing.expectEqualStrings("main task", ui.editor.bytes.items);
    actions.complete(.{ .quick = .{ .status = .streaming, .text = "" } }, null, false);
    ui.pumpAsync();
    try Ui.key(&ui, .down);
    try std.testing.expectEqualStrings("/q 现在进度如何？", ui.editor.bytes.items);
    try Ui.key(&ui, .down);
    try std.testing.expectEqualStrings("draft", ui.editor.bytes.items);
}

test "quick recall survives a late history snapshot but not a session change" {
    const a = std.testing.allocator;
    var fake: FakeRemote = .{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);

    try ui.input_history.rememberQuick(a, "recent");
    var item = try session_client.ownEvent(a, 1, .{ .user_committed = .{ .id = 1, .text = "older" } });
    defer item.deinit();
    item.history_replay = true;
    item.history_reset = true;
    ui.adoptReplayHistory(&item);
    try std.testing.expectEqualStrings("/q recent", ui.input_history.target(false).?.text);
    try Ui.key(&ui, .up);
    try Ui.key(&ui, .up);
    try std.testing.expectEqualStrings("older", ui.editor.bytes.items);

    fake.snapshot.control_epoch += 1;
    try ui.resetSessionView(&fake.snapshot);
    try std.testing.expect(ui.input_history.target(false) == null);
}

test "quick context uses only bounded public text and never includes other questions" {
    const a = std.testing.allocator;
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    _ = try ui.add(.user, "initial goal");
    _ = try ui.add(.assistant, "public reply");
    const goal: [180]["继续检查".len]u8 = @splat("继续检查".*);
    _ = try ui.add(.user, std.mem.asBytes(&goal));
    _ = try ui.add(.command_input, "private command");
    _ = try ui.add(.notice, "private notice");
    _ = try ui.add(.reasoning, "private reasoning");
    _ = try ui.add(.quick, "private question\nprivate response");
    const context = try quick_ui.snapshot(&ui, a);
    defer a.free(context);
    try std.testing.expect(std.unicode.utf8ValidateSlice(context));
    try std.testing.expect(std.mem.startsWith(u8, context, "Current user goal: 继续检查"));
    try std.testing.expect(std.mem.find(u8, context, "public reply") != null);
    try std.testing.expect(std.mem.find(u8, context, "initial goal") != null);
    try std.testing.expect(std.mem.find(u8, context, "private") == null);
    try std.testing.expect(context.len <= @import("../core/quick.zig").max_context);
}

test "quick questions retain the task goal across long stretches of tool output" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    _ = try ui.add(.user, "original goal");
    for (0..300) |_| _ = try ui.add(.tool, "private tool output");
    _ = try ui.add(.assistant, "latest progress");
    const context = try quick_ui.snapshot(&ui, ui.allocator);
    defer ui.allocator.free(context);
    try std.testing.expectEqualStrings("Current user goal: original goal\nassistant: latest progress\n", context);
}

test "quick questions and answers wrap with a common indent and a single trailing gap" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    const index = try ui.add(.quick, "怎么做？\n试一下这个办法。");
    const record = &ui.records.items[index];
    for ([_]usize{ 40, 10, 8, 80 }) |cols| {
        try record.layout(ui.allocator, cols);
        const lines = record.lines;
        try std.testing.expect(lines.len >= 3);
        try std.testing.expectEqualStrings("", lines[lines.len - 1]);
        for (lines[0 .. lines.len - 1], 0..) |line, i| {
            const start = if (i == 0) theme.quick ++ "/q " else theme.quick ++ "   ";
            try std.testing.expect(std.mem.startsWith(u8, line, start));
            try std.testing.expect(std.mem.endsWith(u8, line, theme.reset));
            try std.testing.expect(@import("markdown_writer.zig").displayWidth(line) <= cols);
        }
    }
}
