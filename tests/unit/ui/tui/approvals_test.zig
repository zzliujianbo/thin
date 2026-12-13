test "inline approval preserves conversation and pages its plain preview" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    ui.connection.current_fn = FixtureConnection.configuredCurrent;
    defer ui.deinit();
    _ = try ui.add(.user, "visible prior conversation");
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try replayToolFrame(&ui, &screen);
    try bridge.host().emit_fn(&bridge, .{ .permission = .{ .id = 12, .tool_name = "bash", .description = "PREVIEW-1\nPREVIEW-2\nPREVIEW-3\nPREVIEW-4" } }, &cancel);
    var item = bridge.pop().?;
    try ui.event(item);
    item.deinit();
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(screen.visible("visible prior conversation"));
    try std.testing.expect(std.mem.indexOf(u8, &screen.grid[screen.row], "Allow once") != null);
    try std.testing.expect(std.mem.indexOf(u8, &screen.grid[screen.row], "Deny") != null);
    try std.testing.expect(screen.row >= 3);
    try std.testing.expect(std.mem.indexOf(u8, &screen.grid[screen.row - 3], "PREVIEW-1") != null);
    try std.testing.expect(screen.visible("PREVIEW-1"));
    try std.testing.expect(!screen.visible("PREVIEW-4"));
    try Ui.key(&ui, .end);
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(screen.visible("PREVIEW-4"));
    try std.testing.expect(!screen.visible("PREVIEW-1"));
    try std.testing.expectEqual(@as(?ApprovalChoice, .allow_once), ui.displayed_permission_choice);
}
test "large approval pages retain the first and last rows with fresh ACK" {
    const a = std.testing.allocator;
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(a);
    try source.appendSlice(a, "HEAD-PREVIEW\n");
    for (0..8200) |_| try source.appendSlice(a, "preview line\n");
    try source.appendSlice(a, "TAIL-PREVIEW");
    ui.permission = .{ .id = 12, .description = try a.dupe(u8, source.items), .clipped = false };
    try ui.draw();
    try std.testing.expect(std.mem.indexOf(u8, ui.frame, "HEAD-PREVIEW") != null);
    testAcknowledgeFullFrame(&ui);
    try Ui.key(&ui, .end);
    try std.testing.expect(ui.displayed_permission == null);
    try ui.draw();
    try std.testing.expect(std.mem.indexOf(u8, ui.frame, "TAIL-PREVIEW") != null);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(?u64, 12), ui.displayed_permission);
}
test "inline approval page keys cover every preview line" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    ui.connection.current_fn = FixtureConnection.configuredCurrent;
    defer ui.deinit();
    const markers = [_][]const u8{ "PAGING-00", "PAGING-01", "PAGING-02", "PAGING-03", "PAGING-04", "PAGING-05", "PAGING-06", "PAGING-07", "PAGING-08", "PAGING-09" };
    try bridge.host().emit_fn(&bridge, .{ .permission = .{ .id = 12, .tool_name = "bash", .description = "PAGING-00\nPAGING-01\nPAGING-02\nPAGING-03\nPAGING-04\nPAGING-05\nPAGING-06\nPAGING-07\nPAGING-08\nPAGING-09" } }, &cancel);
    var item = bridge.pop().?;
    try ui.event(item);
    item.deinit();
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    var seen = [_]bool{ false, false, false, false, false, false, false, false, false, false };
    try replayToolFrame(&ui, &screen);
    for (markers, 0..) |marker, i| seen[i] = screen.visible(marker);
    while (ui.permission_scroll <= markers.len) {
        try Ui.key(&ui, .page_down);
        try std.testing.expect(ui.displayed_permission == null);
        try replayToolFrame(&ui, &screen);
        for (markers, 0..) |marker, i| seen[i] = seen[i] or screen.visible(marker);
    }
    for (seen) |visible| try std.testing.expect(visible);
    while (ui.permission_scroll != 0) {
        try Ui.key(&ui, .page_up);
        try std.testing.expect(ui.displayed_permission == null);
        try replayToolFrame(&ui, &screen);
    }
    try std.testing.expect(screen.visible(markers[0]));
}
test "inline approval is deny-only when clipped but remains selectable after paste" {
    for ([_]bool{ false, true }) |pasted| {
        var cancel: p.Cancellation = .{};
        var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
        defer bridge.deinit();
        var ui = fixtureUi(&bridge, &cancel);
        defer ui.deinit();
        try bridge.host().emit_fn(&bridge, .{ .permission = .{ .id = 12, .tool_name = "bash", .description = "plain preview" } }, &cancel);
        var item = bridge.pop().?;
        try ui.event(item);
        item.deinit();
        if (pasted) {
            try Ui.key(&ui, .paste_start);
        } else {
            ui.permission.?.clipped = true;
            ui.permission.?.choice = .allow_once;
        }
        var screen: @import("../tests/regular_screen.zig").Screen = .{};
        try ui.draw();
        try screen.replay(ui.frame);
        try std.testing.expect(screen.visible("plain preview"));
        try std.testing.expectEqual(!pasted, screen.visible("Preview cut off. Deny only (Esc)."));
        try std.testing.expect(screen.visible("Deny"));
        try std.testing.expectEqual(pasted, screen.visible("Allow once"));
        try std.testing.expectEqual(@as(?ApprovalChoice, .deny), ui.frame_permission_choice);
        testAcknowledgeFullFrame(&ui);
        try Ui.key(&ui, .left);
        try std.testing.expectEqual(if (pasted) ApprovalChoice.allow_once else ApprovalChoice.deny, ui.permission.?.choice);
        try std.testing.expect(bridge.answer == null);
    }
}
test "approval popup offers only one-shot allow or deny and text grants no authority" {
    var cancel = p.Cancellation{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    const host = bridge.host();
    for ([_]u64{ 1, 2 }) |id| {
        try host.emit_fn(host.context, .{ .permission = .{ .id = id, .tool_name = "bash", .description = "explicit approval required" } }, &cancel);
        var item = bridge.pop().?;
        try ui.event(item);
        item.deinit();
        try ui.draw();
        try std.testing.expect(std.mem.find(u8, ui.frame, "Allow once") != null);
        try std.testing.expect(std.mem.find(u8, ui.frame, "Deny") != null);
        // Allow once is the default, so its fixed-width segment owns the block.
        try std.testing.expect(std.mem.find(u8, ui.frame, "\x1b[30;48;5;208m Allow once \x1b[0m") != null);
        try std.testing.expect(std.mem.find(u8, ui.frame, "TRUST") == null);
        ui.displayed_permission = ui.frame_permission;
        ui.displayed_permission_choice = ui.frame_permission_choice;
        try Ui.key(&ui, .{ .text = .{ .value = "t", .pasted = false } });
        try std.testing.expect(bridge.answer == null);
        try std.testing.expectEqual(id, ui.permission.?.id);
        try std.testing.expectEqualStrings("", ui.editor.bytes.items);
        if (id == 1) try Ui.key(&ui, .left);
        ui.displayed_permission = id;
        ui.displayed_permission_choice = ui.permission.?.choice;
        try Ui.key(&ui, .enter);
        try std.testing.expectEqual(@as(?r.Decision, if (id == 1) .allow_once else .deny), bridge.answer);
        try std.testing.expect(ui.permission == null);
        try std.testing.expectEqual(if (id == 1) r.Decision.allow_once else .deny, try host.authorize_fn(host.context, .{ .id = id, .tool_name = "bash", .description = "explicit approval required" }, &cancel));
        discardFixtureFrame(&ui);
    }
}
test "approval allow requires the complete selected authority row" {
    var cancel = p.Cancellation{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    ui.size = .{ .columns = 12, .rows = 7 }; // drawable cols = 11
    const host = bridge.host();
    try host.emit_fn(host.context, .{ .permission = .{ .id = 1, .tool_name = "bash", .description = "op" } }, &cancel);
    var item = bridge.pop().?;
    try ui.event(item);
    item.deinit();
    try Ui.key(&ui, .left);
    try std.testing.expectEqual(ApprovalChoice.allow_once, ui.permission.?.choice);
    try std.testing.expect(!ui.approvalFits());
    try ui.draw();
    try std.testing.expect(ui.frame_permission == null);
    ui.displayed_permission = null;
    ui.displayed_permission_choice = null;
    try Ui.key(&ui, .enter);
    try std.testing.expect(bridge.answer == null);
    discardFixtureFrame(&ui);

    ui.size.columns = 17; // The complete choices now fit within three rows.
    try ui.draw();
    try std.testing.expectEqual(@as(?u64, 1), ui.frame_permission);
    try std.testing.expectEqual(@as(?ApprovalChoice, .allow_once), ui.frame_permission_choice);
    ui.displayed_permission = ui.frame_permission;
    ui.displayed_permission_choice = ui.frame_permission_choice;
    try Ui.key(&ui, .enter);
    try std.testing.expectEqual(@as(?r.Decision, .allow_once), bridge.answer);
}
test "approval popup Escape denies without steering or an armed text byte" {
    var cancel = p.Cancellation{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    const host = bridge.host();
    try host.emit_fn(host.context, .{ .permission = .{ .id = 33, .tool_name = "bash", .description = "dangerous operation" } }, &cancel);
    var item = bridge.pop().?;
    try ui.event(item);
    item.deinit();
    try ui.draw();
    ui.displayed_permission = ui.frame_permission;
    ui.displayed_permission_choice = ui.frame_permission_choice;
    try Ui.key(&ui, .escape);
    try std.testing.expectEqual(@as(?r.Decision, .deny), bridge.answer);
    try std.testing.expect(ui.permission == null);
    try std.testing.expectEqualStrings("", ui.editor.bytes.items);
}
test "busy paste preserves the draft and allows fresh manual approvals in the same task" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    ui.busy = true;
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("\x1b[200~x\x1b[201~", sink);
    try std.testing.expectEqualStrings("x", ui.editor.bytes.items);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    const host = bridge.host();
    for ([_]u64{ 1, 2 }) |id| {
        const request: r.Permission = .{ .id = id, .tool_name = "bash", .description = "fixture preview" };
        try host.emit_fn(host.context, .{ .permission = request }, &cancel);
        var item = bridge.pop().?;
        try ui.event(item);
        item.deinit();
        try ui.parser.feed("\x1b[D\r", sink); // Fresh batch but no ACK for this request.
        try std.testing.expect(bridge.answer == null);
        try ui.draw();
        try screen.replay(ui.frame);
        try std.testing.expect(screen.visible("Deny") and screen.visible("Allow once"));
        testAcknowledgeFullFrame(&ui);
        try ui.parser.feed("\r", sink);
        try std.testing.expectEqual(r.Decision.allow_once, try host.authorize_fn(host.context, request, &cancel));
    }
}
test "approval interrupting a paste invalidates only an owned command prefix" {
    for ([_]bool{ false, true }) |composer| {
        var fake: FakeRemote = .{};
        var harness: UiFixture = .{};
        var ui = harness.init(&fake);
        defer harness.deinit(&ui);
        if (composer) {
            try ui.feedInput("\x1b[200~/settings");
        } else {
            try ui.feedInput("/settings");
            ui.openModelPicker();
            try ui.feedInput("\x1b[200~query");
        }
        try ui.applyEvent(.{ .permission = .{ .id = 5, .tool_name = "bash", .description = "fixture" } }, false, true);
        try std.testing.expectEqual(ApprovalChoice.deny, ui.permission.?.choice);
        // Revoke before the next read: the interrupted paste still cannot resume.
        try ui.applyEvent(.{ .permission_cleared = 5 }, false, true);
        try ui.feedInput(" more text\x1b[201~\x15\r");
        try std.testing.expectEqualStrings("/settings", ui.editor.bytes.items);
        try std.testing.expectEqual(composer, ui.editor.paste_lossy);
        try ui.feedInput("\r");
        try std.testing.expectEqual(!composer, ui.settings_open);
    }
}

test "revoked approval paste cannot edit a prior fold or dispatch its terminator batch" {
    for ([_]bool{ false, true }) |split_start| {
        var fake: FakeRemote = .{};
        var cancel: p.Cancellation = .{};
        var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
        defer bridge.deinit();
        var ui = remoteUi(&fake, &bridge, &cancel);
        defer ui.deinit();
        try ui.feedInput("\x1b[200~keep\nline\x1b[201~");
        try std.testing.expect(ui.editor.paste == null);
        const host = bridge.host();
        try host.emit_fn(host.context, .{ .permission = .{ .id = 9, .tool_name = "bash", .description = "fixture" } }, &cancel);
        try drainBridge(&ui);
        try std.testing.expect(ui.permission != null);
        try ui.feedInput(if (split_start) "\x1b[20" else "\x1b[200~approval");
        try host.emit_fn(host.context, .{ .permission_cleared = 9 }, &cancel);
        try drainBridge(&ui);
        try std.testing.expect(ui.permission == null);
        if (split_start) try ui.feedInput("0~approval");
        try ui.feedInput("\rhidden\x1b[20");
        const reasoning = ui.show_reasoning;
        try ui.feedInput("1~tail\x12\x15\r");
        try std.testing.expectEqualStrings("keep\nline", ui.editor.bytes.items);
        try std.testing.expect(ui.show_reasoning == reasoning and fake.approvals == 0 and fake.submits == 0 and fake.enqueues == 0);
        try std.testing.expect(ui.input_history.entries.items.len == 0 and ui.idle_breaks == 0);
        try ui.feedInput("\x1b[200~one\x1b[201~\x1b[200~two\nthree\x1b[201~!");
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        try std.testing.expectEqualStrings("[paste #1 +2 lines]one[paste #2 +2 lines]!", try ui.editor.displayText(arena.allocator()));
    }
}

test "split paste-tail scalar follows its composer but the following key is independent" {
    for ([_]bool{ false, true }) |replace| {
        var fake: FakeRemote = .{};
        var harness: UiFixture = .{};
        var ui = harness.init(&fake);
        defer harness.deinit(&ui);
        try ui.feedInput("\x1b[200~draft\x1b[201~\xe4");
        if (replace) ui.adoptEditorOwned(try ui.allocator.dupe(u8, "next"));
        try ui.feedInput("\xb8");
        try ui.feedInput("\xad\x01x"); // Complete 中, then Home and ordinary text.
        try std.testing.expectEqualStrings(if (replace) "xnext" else "xdraft中", ui.editor.bytes.items);
        try std.testing.expect(ui.editor.terminal_paste_id == null and !ui.editor.paste_lossy);

        // An interrupted scalar, too, marks only its original draft lossy.
        try ui.feedInput("\x1b[200~a\x1b[201~\xe4");
        if (replace) ui.adoptEditorOwned(try ui.allocator.dupe(u8, "new"));
        try ui.feedInput("!");
        try std.testing.expectEqual(!replace, ui.editor.paste_lossy);
        if (replace) try std.testing.expectEqualStrings("new!", ui.editor.bytes.items);
    }
}

test "replaced composer does not inherit another draft's paste or same-read shortcuts" {
    var fake: FakeRemote = .{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    try ui.feedInput("\x1b[200~old");
    ui.adoptEditorOwned(try ui.allocator.dupe(u8, "fresh"));
    try ui.feedInput("hidden\r\x1b[201~tail\x15\r");
    try std.testing.expectEqualStrings("fresh", ui.editor.bytes.items);
    try std.testing.expect(fake.submits == 0 and fake.enqueues == 0 and ui.input_history.entries.items.len == 0);
}

test "paste terminator injection cannot authorize the visible permission" {
    var cancel = p.Cancellation{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    const host = bridge.host();
    try host.emit_fn(host.context, .{ .permission = .{ .id = 1, .tool_name = "bash", .description = "fixed fixture" } }, &cancel);
    var item = bridge.pop().?;
    try ui.event(item);
    item.deinit();
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(?ApprovalChoice, .allow_once), ui.displayed_permission_choice);
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("\x1b[200~yes\r\x1b[20", sink);
    try ui.parser.feed("1~\t\x1b[D\r", sink); // Same-read suffix cannot select or confirm.
    try std.testing.expect(bridge.answer == null);
    try std.testing.expectEqual(ApprovalChoice.deny, ui.permission.?.choice);
    try std.testing.expectEqualStrings("", ui.editor.bytes.items);
    try ui.parser.feed("\x1b[D\r", sink); // Real key, but not yet a fresh frame.
    try std.testing.expect(bridge.answer == null);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r", sink);
    try std.testing.expectEqual(@as(?r.Decision, .allow_once), bridge.answer);
}
test "canonical reasoning is discarded even when clipped and body remains canonical" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);

    try ui.appendDraft(.reasoning, "old reasoning");
    try ui.replaceCommitted(&.{ .{ .reasoning = "bounded canonical reasoning" }, .{ .text = "canonical body" } }, true, true);
    try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
    try std.testing.expectEqual(Kind.assistant, ui.records.items[0].kind);
    try std.testing.expect(ui.records.items[0].clipped);
    try std.testing.expectEqualStrings("canonical body", ui.records.items[0].body.items);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "reasoning") == null);
    testAcknowledgeFullFrame(&ui);
}
test "six-row approval cannot authorize and recovers after a complete visible frame" {
    try text.initLocale();
    for ([_]usize{ 7, 24 }) |restored_rows| {
        for ([_]r.Decision{ .allow_once, .deny }) |decision| {
            var cancel = p.Cancellation{};
            var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
            defer bridge.deinit();
            var ui = fixtureUi(&bridge, &cancel);
            defer ui.deinit();
            ui.size = .{ .columns = 80, .rows = 6 };
            const host = bridge.host();
            try host.emit_fn(host.context, .{ .permission = .{ .id = 1, .tool_name = "bash", .description = "VISIBLE OPERATION" } }, &cancel);
            var item = bridge.pop().?;
            try ui.event(item);
            item.deinit();
            const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };

            try ui.draw();
            try std.testing.expect(std.mem.find(u8, ui.frame, "Resize terminal") != null);
            try std.testing.expect(std.mem.find(u8, ui.frame, "VISIBLE OPERATION") == null);
            try std.testing.expect(ui.frame_permission == null);
            ui.displayed_permission = ui.frame_permission; // 模拟整帧写完，不使用真实终端。
            ui.displayed_permission_choice = ui.frame_permission_choice;
            try ui.parser.feed("yt", sink);
            try std.testing.expect(bridge.answer == null);
            try std.testing.expect(!ui.permission.?.clipped);
            discardFixtureFrame(&ui);

            ui.size.rows = restored_rows;
            try ui.draw();
            try std.testing.expect(std.mem.find(u8, ui.frame, "VISIBLE OPERATION") != null);
            try std.testing.expectEqual(@as(?u64, 1), ui.frame_permission);
            try Ui.key(&ui, .enter); // 构建帧不等于整帧已显示。
            try std.testing.expect(bridge.answer == null);
            if (decision == .allow_once) try Ui.key(&ui, .left);
            ui.displayed_permission = ui.frame_permission;
            ui.displayed_permission_choice = ui.permission.?.choice;
            try Ui.key(&ui, .enter);
            try std.testing.expectEqual(@as(?r.Decision, decision), bridge.answer);
        }
    }
}
test "approval choices must fit in full before narrow windows can authorize" {
    try text.initLocale();
    const allow_width: usize = " Allow once ".len;
    var cancel = p.Cancellation{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    const id: u64 = 1;
    ui.size = .{ .columns = allow_width, .rows = 7 }; // drawable cols = allow_width - 1
    const host = bridge.host();
    try host.emit_fn(host.context, .{ .permission = .{ .id = id, .tool_name = "bash", .description = "OPERATION" } }, &cancel);
    var item = bridge.pop().?;
    try ui.event(item);
    item.deinit();
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.draw();
    try std.testing.expect(ui.frame_permission == null);
    try std.testing.expect(!ui.permission.?.clipped);
    // 即使还残留较宽窗口的旧帧确认，也不得在选项放不下时批准。
    ui.displayed_permission = id;
    ui.displayed_permission_choice = .allow_once;
    try ui.parser.feed("\r", sink); // Even a stale allow ACK cannot authorize a clipped choice.
    try std.testing.expect(bridge.answer == null);
    try ui.parser.feed("yt", sink);
    try std.testing.expect(bridge.answer == null);
    ui.displayed_permission = null;
    discardFixtureFrame(&ui);

    // The drawable width must contain the complete Allow once block; the last
    // physical column remains unused.
    ui.size.columns = allow_width + 1;
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "Allow once") != null);
    try std.testing.expectEqual(@as(?u64, id), ui.frame_permission);
    try Ui.key(&ui, .left);
    try Ui.key(&ui, .enter);
    try std.testing.expect(bridge.answer == null);
    ui.displayed_permission = ui.frame_permission;
    ui.displayed_permission_choice = .allow_once;
    try Ui.key(&ui, .enter);
    try std.testing.expectEqual(@as(?r.Decision, .allow_once), bridge.answer);
}
test "editor tabs expand before clipping and cursor placement but submit unchanged" {
    try text.initLocale();
    const cfg = @import("../core/config.zig");
    var config = cfg.Config{ .provider = .{ .base_url = "http://localhost/fixture" }, .model = .{ .name = "fixture-model", .context_tokens = 32768, .protocol = .chat } };
    var cancel = p.Cancellation{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var fixture = AuthFixture{ .configured = true };
    var runtime = try r.Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &fixture, .call_fn = AuthFixture.call }, .{ .context = &fixture, .schemas = &.{}, .prepare_fn = AuthFixture.prepare, .execute_fn = AuthFixture.execute }, bridge.host(), "");
    defer runtime.deinit();
    fixture.runtime = &runtime;
    var ui = fixtureUi(&bridge, &cancel);
    ui.connection = fixture.connection();
    defer ui.deinit();
    ui.size = .{ .columns = 12, .rows = 7 };
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    const raw = "A\t\tB\t\tC";
    try ui.parser.feed("\x1b[200~" ++ raw ++ "\x1b[201~", sink);

    const cases = [_]usize{ raw.len, 3, 1 };
    for (cases) |cursor| {
        ui.editor.cursor = cursor;
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const prepared = try ui.prepareComposer(arena.allocator(), ui.connection.current(), ui.size.columns -| 1);
        try ui.draw();
        try std.testing.expect(std.mem.findScalar(u8, ui.frame, '\t') == null);
        var screen: @import("../tests/regular_screen.zig").Screen = .{ .columns = 12, .rows = 7 };
        try screen.replay(ui.frame);
        // The configured fixture has no notice, so the composer is the whole tail.
        try std.testing.expectEqual(prepared.layout.lines.len, ui.frame_height);
        try std.testing.expectEqual(screen.rows - prepared.layout.lines.len + prepared.layout.cursor_row, screen.row);
        const absolute_row = prepared.layout.first_row + prepared.layout.cursor_row;
        try std.testing.expectEqual((if (absolute_row == 0) text.width(prepared.decoration.plain) else 0) + prepared.layout.cursor_column, screen.col);
        try std.testing.expectEqualStrings(raw, ui.editor.bytes.items);
        discardFixtureFrame(&ui);
    }

    try ui.parser.feed("\r", sink);
    try std.testing.expectEqualStrings(raw, ui.prompt.?);
    try ui.complete();
    try std.testing.expectEqual(@as(usize, 1), fixture.calls);
    try std.testing.expectEqualStrings(raw, runtime.messages()[0].blocks[0].text);
    try std.testing.expectEqualStrings(raw, ui.records.items[0].body.items);
}
