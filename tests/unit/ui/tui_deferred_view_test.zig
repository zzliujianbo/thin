test "review after empty Enter is submitted immediately while the next draft owns paste framing" {
    for ([_]bool{ false, true }) |split| {
        var actions: FakeAsync = .{};
        defer actions.deinit();
        var fake: FakeRemote = .{};
        var harness: UiFixture = .{};
        var ui = harness.initAsync(&fake, &actions);
        defer harness.deinit(&ui);
        try ui.draw();
        try ui.feedInput("\r/review\r");
        try std.testing.expectEqual(@as(usize, 1), actions.next);
        try std.testing.expectEqualStrings(review_prompt, actions.requests[0].?.action.submit.text);
        testAcknowledgeFullFrame(&ui);
        actions.complete(.none, null, false);
        ui.pumpAsync();
        try std.testing.expectEqualStrings("", ui.editor.bytes.items);
        try ui.feedInput(if (split) "\x1b[200~next draft\x1b[20" else "\x1b[200~next draft\x1b[201~");
        try std.testing.expect(ui.parser.batch_paste and ui.editor_pasted);
        try std.testing.expectEqual(split, ui.parser.pasted);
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
        var harness: UiFixture = .{};
        var ui = harness.initAsync(&fake, &actions);
        defer harness.deinit(&ui);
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

test "view-bound manage keeps typed new and resume drafts when effort prevents admission" {
    for ([_][]const u8{ "/new", "/resume" }) |command| {
        var actions: FakeAsync = .{};
        defer actions.deinit();
        var fake: FakeRemote = .{};
        var harness: UiFixture = .{};
        var ui = harness.initAsync(&fake, &actions);
        defer harness.deinit(&ui);
        try ui.feedInput("\x1b[Z");
        try std.testing.expect(actions.requests[0].?.action == .cycle_effort);
        try ui.feedInput(command);
        try ui.feedInput("\r");
        try std.testing.expectEqualStrings("Action pending. Draft kept.", ui.notice.text);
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
