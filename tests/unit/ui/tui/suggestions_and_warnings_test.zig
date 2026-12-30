test "suggestion placeholder clips one muted row at the real cursor and never becomes history" {
    const value = "Inspect the next change without starting another task";
    var fake: FakeRemote = .{ .suggestion = .{ .generation = 7, .status = .generating } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.size.columns = 35;
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .columns = ui.size.columns };
    const sink: input.Sink = .{ .context = &ui, .emit_fn = Ui.key };
    try seedPriorBottom(&screen);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "Suggestion " ++ theme.command_pulse[0] ++ "⠋" ++ theme.muted) != null);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(usize, 1), screen.count("Suggestion ~"));
    ui.dirty = false;
    const row = screen.row;
    ui.clock_ms += activity.spinner_interval_ms - 1;
    ui.animate();
    try std.testing.expect(!ui.dirty);
    ui.clock_ms += 1;
    ui.animate();
    try std.testing.expect(ui.dirty);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, activity.spinner(ui.clock_ms)) != null);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(row, screen.row);
    try std.testing.expect(!ui.workingOnTask());
    const start = screen.col;
    try std.testing.expectEqualStrings("fixture@?> ", screen.grid[screen.row][0..start]);
    ui.effort_flash = .{ .level = .high, .until_ms = ui.clock_ms + 5000 };
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(screen.visible("Thinking: high") and !screen.visible("Suggestion ~"));
    try std.testing.expectEqual(start, screen.col);
    ui.setNotice(.operation_pending, "Action pending. Draft kept.");
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(@as(usize, 0), screen.count("Suggestion ~"));
    try std.testing.expectEqual(@as(usize, 1), screen.count(ui.notice.text));
    try std.testing.expect(!screen.visible("Thinking:"));
    ui.observeAdvisories();
    ui.resize_waiting = true;
    ui.clock_ms += 5000;
    ui.expireEffortFlash();
    fake.suggestion.status = .idle;
    ui.observeAdvisories();
    try std.testing.expect(ui.resize_waiting); // Nothing visible changed behind the notice.
    ui.resize_waiting = false;
    ui.setNotice(.quiet, "Ready");

    try ui.parser.feed(" ", sink);
    fake.suggestion.status = .ready;
    fake.suggestion.text = .from(value);
    ui.observeAdvisories();
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqualStrings(" ", ui.editor.bytes.items);
    try std.testing.expectEqual(@as(usize, 0), screen.count("Inspect"));
    try ui.parser.feed("\x7f", sink);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, theme.muted ++ "Inspect") != null);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    const shown = ui.size.columns - 1 - start;
    try std.testing.expectEqualStrings(value[0..shown], screen.grid[screen.row][start..][0..shown]);
    try std.testing.expectEqual(start, screen.col);
    try std.testing.expectEqual(@as(usize, 1), ui.tail_composer_rows);
    try std.testing.expectEqualStrings("", ui.editor.bytes.items);
    try ui.parser.feed("\t", sink);
    try std.testing.expectEqualStrings(value, ui.editor.bytes.items);
    try std.testing.expectEqual(value.len, ui.editor.cursor);
    try ui.parser.feed("\x15", sink);
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(@as(usize, 1), screen.count("Inspect"));
    try ui.parser.feed("\r", sink);
    try replayToolFrame(&ui, &screen);
    try replayToolFrame(&ui, &screen);
    // Only the live editor, not the line released by Enter, contains the ghost.
    try std.testing.expectEqual(@as(usize, 1), screen.count("Inspect"));
    try std.testing.expectEqualStrings("", ui.editor.bytes.items);
    try std.testing.expectEqual(@as(usize, 0), fake.submits);
    try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);
    try std.testing.expectEqual(@as(usize, 0), ui.input_history.entries.items.len);
}

test "hidden or static suggestion indicators do not schedule frames" {
    var fake: FakeRemote = .{ .suggestion = .{ .generation = 7, .status = .generating } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.connection.display.animations = false;
    ui.clock_ms = 120;
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, activity.spinner(0)) != null);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expect(ui.activityClockWaitMs() == null);
    ui.connection.display.animations = true;
    ui.resize(.{ .rows = 12, .columns = 11 });
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, activity.spinner(ui.clock_ms)) == null);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expect(ui.activityClockWaitMs() == null);
}

test "suggestion warnings are typed local notices once per live generation and never replay on attach" {
    const channel = "Suggestion skipped: selected channel credentials changed, are unavailable, or access was denied.";
    const model = "Suggestion skipped: selected model is unavailable.";
    var fake: FakeRemote = .{ .suggestion = .{ .generation = 7, .status = .model_unavailable } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.observeAdvisories(); // Pre-existing failure at attach is not an event.
    try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);
    _ = try ui.editor.insert("keep my draft");
    _ = try ui.add(.assistant, "primary answer");
    fake.suggestion = .{ .generation = 8, .status = .channel_unavailable, .text = .from("private transport detail") };
    ui.busy = true;
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
    ui.busy = false;
    ui.observeAdvisories();
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 2), ui.records.items.len);
    try expectNoticeRow(&ui.records.items[1], .warning, channel);
    try std.testing.expectEqualStrings("primary answer", ui.records.items[0].body.items);
    try std.testing.expectEqualStrings("keep my draft", ui.editor.bytes.items);
    try std.testing.expectEqual(@as(usize, 0), fake.submits);
    try std.testing.expectEqual(@as(usize, 0), ui.input_history.entries.items.len);
    fake.suggestion = .{ .generation = 10, .status = .idle };
    ui.observeAdvisories();
    fake.suggestion = .{ .generation = 9, .status = .model_unavailable };
    ui.observeAdvisories(); // Older than the observed task watermark.
    try std.testing.expectEqual(@as(usize, 2), ui.records.items.len);
    fake.suggestion.generation = 10;
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 3), ui.records.items.len);
    try expectNoticeRow(&ui.records.items[2], .warning, model);
    fake.snapshot.session_id = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb".*;
    fake.snapshot.control_epoch += 1;
    fake.suggestion = .{ .generation = 21, .status = .channel_unavailable };
    ui.observeAdvisories(); // Even before the actual reset no new owner writes into the old display.
    try std.testing.expectEqual(@as(usize, 3), ui.records.items.len);
    try ui.resetSessionView(fake.client().snapshot());
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);
    try std.testing.expect(ui.suggestionFrame(ui.connection.current()) == null);
    fake.suggestion.generation += 1;
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
    try expectNoticeRow(&ui.records.items[0], .warning, channel);

    // A switch can withhold its actual baseline until retained events drain.
    fake.suggestion = .{};
    fake.snapshot.control_epoch += 1;
    try ui.resetSessionView(fake.client().snapshot());
    ui.replayed_terminal = true;
    ui.bridge.terminal = .{ .status = .success };
    try ui.complete();
    fake.suggestion = .{ .generation = 99, .status = .model_unavailable };
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);

    // Conversely the first real success may fail selection without a generating sample.
    fake.suggestion = .{};
    fake.snapshot.control_epoch += 1;
    try ui.resetSessionView(fake.client().snapshot());
    ui.bridge.terminal = .{ .status = .success };
    try ui.complete();
    fake.suggestion = .{ .generation = 1, .status = .model_unavailable };
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
    try expectNoticeRow(&ui.records.items[0], .warning, model);
}

test "suggestion placeholder Tab requires a fresh delivered proposal from this session and generation" {
    var fake: FakeRemote = .{ .suggestion = .{ .generation = 9, .status = .ready, .text = .from("previous proposal") } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    const sink: input.Sink = .{ .context = &ui, .emit_fn = Ui.key };
    try ui.draw();
    ui.frame_offset = ui.frame.len - 1;
    ui.finishFrame();
    try ui.parser.feed("\t", sink);
    try std.testing.expectEqualStrings("    ", ui.editor.bytes.items);
    try ui.parser.feed("\x15", sink);
    testAcknowledgeFullFrame(&ui); // Late ACK of the pre-edit frame is not enough.
    try ui.parser.feed("\t", sink);
    try std.testing.expectEqualStrings("    ", ui.editor.bytes.items);
    try ui.parser.feed("\x15", sink);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    fake.suggestion.generation += 1;
    fake.suggestion.text = .from("new proposal");
    try ui.parser.feed("\t", sink);
    try std.testing.expectEqualStrings("    ", ui.editor.bytes.items);
    try ui.parser.feed("\x15", sink);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    fake.snapshot.control_epoch += 1;
    fake.snapshot.session_id = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb".*;
    try ui.parser.feed("\t", sink);
    try std.testing.expectEqualStrings("    ", ui.editor.bytes.items);
    try ui.parser.feed("\x15", sink);
    fake.suggestion = .{};
    try ui.pumpRemote();
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "proposal") == null and ui.frame_suggestion == null);
    try std.testing.expectEqual(@as(usize, 0), fake.submits);
}

test "suggestion placeholder clipped to wide spaces grants no Tab until text is visible" {
    const proposal = "　　　　　　　　　　　　下一步"; // Twelve ideographic spaces before the first letter.
    var fake: FakeRemote = .{ .suggestion = .{ .generation = 4, .status = .ready, .text = .from(proposal) } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    const sink: input.Sink = .{ .context = &ui, .emit_fn = Ui.key };
    ui.size.columns = 24;
    try ui.draw();
    try std.testing.expect(ui.frame_suggestion == null);
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\t", sink);
    try std.testing.expectEqualStrings("    ", ui.editor.bytes.items);
    try ui.parser.feed("\x15", sink);
    ui.size.columns = 90;
    try ui.draw();
    try std.testing.expect(ui.frame_suggestion != null);
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\t", sink);
    try std.testing.expectEqualStrings(proposal, ui.editor.bytes.items);
    try std.testing.expectEqual(@as(usize, 0), fake.submits);
}

test "suggestion placeholder yields to task queue reconnect paste menus and approval" {
    var fake: FakeRemote = .{ .suggestion = .{ .generation = 1, .status = .ready, .text = .from("try another change") } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    const sink: input.Sink = .{ .context = &ui, .emit_fn = Ui.key };
    try ui.draw();
    // An already staged but unstarted frame may not paint the old ghost after a task starts.
    fake.snapshot.busy = true;
    try ui.writeFrame();
    try std.testing.expect(ui.frame.len == 0 and ui.displayed_suggestion == null);
    for (0..3) |i| {
        fake.snapshot.busy = i == 0;
        fake.snapshot.follow_up = @intFromBool(i == 1);
        fake.snapshot.available = i != 2;
        try ui.draw();
        try std.testing.expect(ui.frame_suggestion == null and std.mem.find(u8, ui.frame, "try another change") == null);
        testAcknowledgeFullFrame(&ui);
    }
    fake.snapshot.available = true;
    try ui.parser.feed("\x1b[200~", sink);
    try ui.draw();
    try std.testing.expect(ui.frame_suggestion == null);
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\x1b[201~\t", sink);
    try std.testing.expectEqualStrings("", ui.editor.bytes.items); // Paste-read Tab neither adopts nor indents.
    try ui.parser.feed("\x15/mod", sink);
    try ui.draw();
    try std.testing.expect(ui.frame_suggestion == null);
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\t", sink);
    try std.testing.expectEqualStrings("/model", ui.editor.bytes.items);
    try ui.parser.feed("\x15", sink);
    ui.permission = .{ .id = 8, .description = try std.testing.allocator.dupe(u8, "approval pending"), .clipped = false };
    fake.suggestion.status = .generating;
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "Suggestion ") == null and ui.frame_suggestion == null);
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\t", sink);
    try std.testing.expectEqualStrings("", ui.editor.bytes.items);
    try std.testing.expect(ui.permission != null and fake.approvals == 0 and fake.submits == 0);
}

test "Codex render keeps a margin-ending public URL contiguous and never paints callback input" {
    const abi = @import("../platform/terminal_abi.zig");
    var size = std.mem.zeroes(std.c.winsize);
    size.col = 80;
    size.row = 24;
    var master: c_int = undefined;
    var slave: c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), abi.openpty(&master, &slave, null, null, &size));
    defer _ = std.c.close(slave);
    defer _ = std.c.close(master);
    var terminal = fixture_terminal;
    terminal.fd = slave; // Only the geometry probe uses this disposable PTY.
    var fake: FakeRemote = .{};
    fake.codex = .{ .generation = 31, .status = .pending };
    const prefix = "https://auth.openai.com/oauth/authorize?response_type=code&state=";
    @memcpy(fake.codex.url[0..prefix.len], prefix);
    @memset(fake.codex.url[prefix.len..800], 's');
    fake.codex.url_len = 800;
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.terminal = &terminal;
    ui.natural_flow = true;
    ui.connection = .{ .context = &fake, .current_fn = FakeRemote.current, .configure_fn = FixtureConnection.configure };
    ui.codex_open = true;
    ui.codex_generation = 31;
    _ = try ui.editor.insert("ordinary draft not in login panel");
    try ui.draw();
    const url = fake.codex.authorizationUrl();
    const at = std.mem.find(u8, ui.frame, url) orelse return error.MissingFullLink;
    // Exactly ten physical rows: no hard breaks inside, no EL erasing the last cell.
    try std.testing.expect(std.mem.startsWith(u8, ui.frame[at + url.len ..], theme.reset ++ "\r\n"));
    try std.testing.expect(std.mem.find(u8, ui.frame, presentation.CodexLink.callback_hint) != null);
    try std.testing.expectEqual(@as(?u64, 31), ui.pending_codex_generation);
    try std.testing.expect(ui.frame_height >= 12 and !ui.frame_sparse);
    try std.testing.expect(std.mem.find(u8, ui.frame, ui.editor.bytes.items) == null);
    const empty = try std.testing.allocator.dupe(u8, ui.frame);
    defer std.testing.allocator.free(empty);
    discardFixtureFrame(&ui);
    ui.codex_callback.insert("http://localhost:1455/auth/callback?code=SYNTHETIC-PRIVATE");
    try ui.draw();
    try std.testing.expectEqualSlices(u8, empty, ui.frame); // No echo, mask, or length side channel.
    discardFixtureFrame(&ui);

    ui.size.rows = 8;
    try ui.draw();
    try std.testing.expect(ui.pending_codex_generation == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, prefix) == null);
    discardFixtureFrame(&ui);
    ui.size.rows = 24;
    ui.terminal = &fixture_terminal; // Unknown physical margin: don't invent native wraps.
    try ui.draw();
    try std.testing.expect(ui.pending_codex_generation == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, prefix) == null);
}

test "Codex render stages only current input and shows the quarantine return key on a short terminal" {
    var fake: FakeRemote = .{};
    fake.codex = .{ .generation = 7, .status = .pending };
    const url = "https://auth.openai.com/oauth/authorize?state=synthetic";
    @memcpy(fake.codex.url[0..url.len], url);
    fake.codex.url_len = url.len;
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.connection = .{ .context = &fake, .current_fn = FakeRemote.current, .configure_fn = FixtureConnection.configure };
    ui.codex_opening = true;
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "Opening Codex login") != null and ui.pending_codex_generation == null);
    discardFixtureFrame(&ui);
    ui.codex_opening = false;
    ui.codex_open = true;
    ui.codex_generation = 7;
    try ui.draw();
    try std.testing.expectEqual(@as(?u64, 7), ui.pending_codex_generation);
    discardFixtureFrame(&ui);
    ui.size.columns = url.len + 1; // URL fits the narrower terminal with the compact hint.
    try ui.draw();
    try std.testing.expectEqual(@as(?u64, 7), ui.pending_codex_generation);
    try std.testing.expect(std.mem.find(u8, ui.frame, url) != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "Paste callback URL. Enter") != null);
    discardFixtureFrame(&ui);
    ui.size.columns = 80;
    ui.codex_generation = 6;
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, url) == null and ui.pending_codex_generation == null);
    discardFixtureFrame(&ui);
    ui.codex_generation = 7;
    ui.codex_submitted = true;
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "Waiting for Codex login") != null and ui.pending_codex_generation == null);
    discardFixtureFrame(&ui);
    fake.codex.status = .failed;
    fake.codex.failure = .denied;
    ui.observeCodexLogin();
    try ui.draw();
    try std.testing.expect(ui.frame_codex_return and ui.pending_codex_generation == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "OpenAI Codex login denied") != null);
    discardFixtureFrame(&ui);
    ui.size = .{ .rows = 2, .columns = 8 };
    try ui.draw();
    try std.testing.expect(ui.frame_codex_return and ui.pending_codex_generation == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "Esc") != null);
}

test "restored assistant keeps a bounded canonical mirror for a large static source" {
    const a = std.testing.allocator;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(a);
    try source.appendSlice(a, "HEADMARK\\n");
    for (0..9000) |_| try source.appendSlice(a, "0123456789abcdefghijklmnopqrstuv\\n");
    try source.appendSlice(a, "TAILMARK\\x1b[2J中文");
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    try replayMessages(&ui, std.testing.allocator, &.{.{ .role = .assistant, .blocks = &.{.{ .text = source.items }} }});
    var found = false;
    for (ui.records.items) |*record| {
        if (record.kind != .assistant) continue;
        found = true;
        // The transcript keeps a bounded mirror, never an unbounded copy.
        try std.testing.expect(record.mirror_full and !record.clipped);
        try std.testing.expectEqual(@as(usize, canonical_mirror_limit), record.body.items.len);
        try std.testing.expect(std.mem.startsWith(u8, record.body.items, source.items[0..canonical_mirror_limit]));
        try record.layout(a, 80);
        try std.testing.expect(record.lines.len != 0);
        try std.testing.expect(std.mem.indexOf(u8, record.lines[0], "HEADMARK") != null);
        for (record.lines) |line| try std.testing.expect(std.mem.indexOf(u8, line, "\\x1b[2J") == null);
    }
    try std.testing.expect(found);
}

fn staticMarkdownAllocationScenario(a: std.mem.Allocator) !void {
    const rendered = try markdown.render(a, "head **bold** 中文\x1b[2J\ntail", .{ .columns = 12, .max_lines = null });
    defer markdown.release(a, rendered);
    try std.testing.expect(!rendered.truncated);
}

test "static markdown allocation failures are transactional" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, staticMarkdownAllocationScenario, .{});
}

test "static plaintext preserves all rows beyond former limits" {
    const a = std.testing.allocator;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(a);
    try source.appendSlice(a, "HEADMARK\n");
    for (0..9000) |_| try source.appendSlice(a, "0123456789abcdefghijklmnopqrstuv\n");
    try source.appendSlice(a, "TAILMARK\x1b[2J中文");
    const rendered = try markdown.render(a, source.items, .{ .columns = 80, .max_lines = null, .markdown = false, .ansi = false });
    defer markdown.release(a, rendered);
    try std.testing.expect(!rendered.truncated);
    try std.testing.expect(rendered.lines.len > 8192);
    try std.testing.expect(std.mem.indexOf(u8, rendered.lines[0], "HEADMARK") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered.lines[rendered.lines.len - 1], "TAILMARK") != null);
    for (rendered.lines) |line| try std.testing.expect(std.mem.indexOf(u8, line, "\x1b") == null);
}

test "composer pulses preserve queued text, native history and tail" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try seedPriorBottom(&screen);
    try replayToolFrame(&ui, &screen);
    ui.busy = true;
    _ = try ui.inbox.enqueue(std.testing.allocator, .steering, "hold pending");
    try replayToolFrame(&ui, &screen);
    const history = screen.history_len;
    const height = ui.tail_height;
    ui.dirty = false;
    for (1..25) |i| {
        ui.clock_ms = @intCast(i * 80);
        ui.animate();
        try std.testing.expect(ui.dirty);
        try ui.draw();
        try std.testing.expect(std.mem.find(u8, ui.frame, activity.spinner(ui.clock_ms)) != null);
        try std.testing.expect(std.mem.find(u8, ui.frame, "hold pending") == null);
        try screen.replay(ui.frame);
        testAcknowledgeFullFrame(&ui);
        try std.testing.expectEqual(@as(usize, 1), screen.count("hold pending"));
        try std.testing.expectEqual(history, screen.history_len);
        try std.testing.expectEqual(height, ui.tail_height);
        try std.testing.expectEqual(screen.rows - 1, screen.row + ui.tail_cursor_rows_up);
    }
}
test "long combined warning stays adjacent across acknowledged command menu cycles and wrapped input" {
    for ([_]usize{ 80, 120 }) |columns| {
        var fixture = SelectionFixture{ .settings_notice = .init(.capability_pending, "Thinking setting not applied. Supported levels unknown.") };
        defer fixture.deinit();
        var harness: UiFixture = .{};
        var ui = harness.initConnected(fixture.connection());
        defer harness.deinit(&ui);
        ui.size.columns = columns;
        ui.setNotice(.warning, "Could not save thinking option; previous option kept");
        var screen: @import("../tests/regular_screen.zig").Screen = .{ .columns = columns };
        try seedPriorBottom(&screen);
        const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
        ui.observeAdvisories();
        try ui.draw();
        try screen.replay(ui.frame);
        try expectLongWarningAdjacent(&screen, ui.frame_composer_rows, columns);
        try std.testing.expectEqual(screen.rows - 1, screen.row);
        testAcknowledgeFullFrame(&ui);
        var open_history: usize = 0;
        var closed_history: usize = 0;
        var open_height: usize = 0;
        var closed_height: usize = 0;
        for (0..2) |cycle| {
            try ui.parser.feed("/", sink);
            try ui.draw();
            try screen.replay(ui.frame);
            try std.testing.expect(ui.commandMenuVisible());
            try std.testing.expectEqual(@as(usize, 0), screen.count("Could not save thinking option"));
            try std.testing.expectEqual(@as(usize, 0), screen.count("Thinking setting not applied"));
            try std.testing.expectEqual(screen.rows - ui.frame_composer_rows, try rowStartingWith(&screen, "fixture-old@"));
            try std.testing.expectEqual(@as(usize, 1), screen.count("fixture-old@"));
            try std.testing.expectEqual(screen.rows - 1, screen.row + ui.frame_cursor_rows_up);
            testAcknowledgeFullFrame(&ui);
            if (cycle == 0) {
                open_history = screen.history_len;
                open_height = ui.tail_height;
            } else {
                try std.testing.expectEqual(open_history, screen.history_len);
                try std.testing.expectEqual(open_height, ui.tail_height);
            }
            try ui.parser.feed("\x7f", sink);
            try ui.draw();
            try screen.replay(ui.frame);
            try expectLongWarningAdjacent(&screen, ui.frame_composer_rows, columns);
            try std.testing.expectEqual(screen.rows - 1, screen.row + ui.frame_cursor_rows_up);
            testAcknowledgeFullFrame(&ui);
            if (cycle == 0) {
                closed_history = screen.history_len;
                closed_height = ui.tail_height;
            } else {
                try std.testing.expectEqual(closed_history, screen.history_len);
                try std.testing.expectEqual(closed_height, ui.tail_height);
            }
        }
        const draft = "abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";
        try ui.parser.feed(draft, sink);
        try ui.draw();
        try std.testing.expect(ui.frame_composer_rows >= 2);
        try screen.replay(ui.frame);
        try expectLongWarningAdjacent(&screen, ui.frame_composer_rows, columns);
        try std.testing.expectEqual(screen.rows - 1, screen.row);
        testAcknowledgeFullFrame(&ui);
        const wrapped_history = screen.history_len;
        const wrapped_height = ui.tail_height;
        try ui.draw();
        try screen.replay(ui.frame);
        try expectLongWarningAdjacent(&screen, ui.frame_composer_rows, columns);
        try std.testing.expectEqual(screen.rows - 1, screen.row);
        testAcknowledgeFullFrame(&ui);
        try std.testing.expectEqual(wrapped_history, screen.history_len);
        try std.testing.expectEqual(wrapped_height, ui.tail_height);
    }
}
test "bottom composer stays anchored across draft and menu frames" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.draw();
    try std.testing.expect(ui.menu_history == null and !ui.tail_bottom);
    try std.testing.expectEqual(screen.rows - ui.frame_height, ui.frame_menu_history.?.above.len);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(screen.rows - ui.tail_height, ui.menu_history.?.above.len);
    try std.testing.expectEqual(screen.rows - 1, screen.row + ui.tail_cursor_rows_up);
    const history_before_menu = screen.history_len;
    try ui.parser.feed("/", sink);
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(screen.rows - 1, screen.row + ui.tail_cursor_rows_up);
    try std.testing.expectEqual(history_before_menu, screen.history_len);
    try Ui.key(&ui, .escape);
    try Ui.key(&ui, .clear);
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(screen.rows - 1, screen.row + ui.tail_cursor_rows_up);
    try ui.parser.feed("a long draft that wraps across the composer and stays fixed on the bottom row of the terminal", sink);
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(screen.rows - 1, screen.row + ui.tail_cursor_rows_up);
    try Ui.key(&ui, .clear);
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(screen.rows - 1, screen.row + ui.tail_cursor_rows_up);
}
test "idle Enter releases exactly one native row and redraw keeps the live draft" {
    for ([_]usize{ 80, 14, 13 }) |columns| {
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        ui.size.columns = columns;
        var screen: @import("../tests/regular_screen.zig").Screen = .{ .columns = columns };
        try seedPriorBottom(&screen);
        try replayToolFrame(&ui, &screen);
        const history_start = screen.history_len;
        const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
        // A read batch can contain several blank lines and then a new draft.
        try ui.parser.feed(" \t\r\r\rtyped", sink);
        try std.testing.expectEqual(@as(u16, 3), ui.idle_breaks);
        try std.testing.expectEqualStrings("typed", ui.editor.bytes.items);
        try ui.draw();
        try std.testing.expectEqual(@as(u16, 3), ui.frame_idle_breaks);
        try std.testing.expectEqual(@as(usize, 1), ui.frame_height);
        try screen.replay(ui.frame);
        try std.testing.expectEqual(history_start + 3, screen.history_len);
        var prompt_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer prompt_arena.deinit();
        const prompt_layout = try ui.prepareComposer(prompt_arena.allocator(), ui.connection.current(), ui.size.columns -| 1);
        const expected_prompts: usize = 3 + @as(usize, @intFromBool(prompt_layout.layout.first_row == 0));
        const prompt_marker = switch (columns) {
            13 => "f...@?> ", // Budget eight: four label cells.
            14 => "fi...@?> ", // Budget nine: five label cells.
            else => "fixture@?:--%> ",
        };
        try std.testing.expectEqual(expected_prompts, screen.count(prompt_marker));
        testAcknowledgeFullFrame(&ui);
        try std.testing.expectEqual(@as(u16, 0), ui.idle_breaks);
        try std.testing.expect(ui.future == null and !ui.busy and ui.prompt == null);
        try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);
        try std.testing.expectEqual(@as(usize, 0), ui.input_history.entries.items.len);
        try std.testing.expect(ui.menu_history != null and ui.menu_history.?.above.len != 0);
        var expected_history = history_start + 3;
        for (0..3) |_| {
            const old_height = ui.tail_height;
            try ui.draw();
            // At the clipped-label boundary the five-cell draft wraps. A redraw
            // can expand the footer but must not release another LF.
            try std.testing.expectEqual(@as(u16, 0), ui.frame_idle_breaks);
            expected_history += ui.frame_height -| old_height;
            try screen.replay(ui.frame);
            testAcknowledgeFullFrame(&ui);
            try std.testing.expectEqual(expected_history, screen.history_len);
            try std.testing.expectEqual(@as(usize, 4), screen.count(prompt_marker));
        }
        try std.testing.expectEqualStrings("typed", ui.editor.bytes.items);
        // A subsequent ordinary nonempty Enter still follows submit, not the
        // display-only path (this intentionally unconfigured fixture has no API).
        try Ui.key(&ui, .enter);
        try std.testing.expectEqualStrings("Use /login to sign in to the selected provider.", ui.notice.text);
        try std.testing.expectEqualStrings("", ui.editor.bytes.items);
        try std.testing.expectEqual(@as(u16, 0), ui.idle_breaks);
    }
}
test "idle Enter bounded stages retain more than one frame of line requests" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try seedPriorBottom(&screen);
    try replayToolFrame(&ui, &screen);
    const old_history = screen.history_len;
    for (0..300) |_| try Ui.key(&ui, .enter);
    try ui.draw();
    try std.testing.expectEqual(@as(u16, 256), ui.frame_idle_breaks);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(u16, 44), ui.idle_breaks);
    try ui.draw();
    try std.testing.expectEqual(@as(u16, 44), ui.frame_idle_breaks);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(u16, 0), ui.idle_breaks);
    try std.testing.expectEqual(old_history + 300, screen.history_len);
    try std.testing.expectEqual(@as(usize, 301), screen.count("fixture@?:--%> "));
}
test "idle Enter rejects paste queue permission and undrained bridge provenance" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("\x1b[200~ \r\x1b[201~\r", sink);
    try std.testing.expectEqual(@as(u16, 0), ui.idle_breaks);
    ui.wipeEditor();
    bridge.outstanding = 1;
    try std.testing.expect(!ui.idleEnter());
    bridge.outstanding = 0;
    bridge.active = 1;
    try std.testing.expect(!ui.idleEnter());
    bridge.active = 0;
    bridge.pending = 1;
    try std.testing.expect(!ui.idleEnter());
    bridge.pending = null;
    const host = bridge.host();
    try host.emit_fn(host.context, .{ .text = "not yet drained" }, &cancel);
    try Ui.key(&ui, .enter);
    try std.testing.expectEqual(@as(u16, 0), ui.idle_breaks);
    var item = bridge.pop().?;
    try std.testing.expect(!ui.idleEnter());
    item.deinit();
    ui.parser.batch_paste = false;
    ui.parser.pasted = false;
    ui.editor_pasted = false;
    try std.testing.expect(ui.idleEnter());
    ui.busy = true;
    try Ui.key(&ui, .enter);
    try std.testing.expectEqual(@as(u16, 0), ui.idle_breaks);
    ui.busy = false;
    ui.stop_open = true;
    try std.testing.expect(!ui.idleEnter());
    ui.stop_open = false;
    ui.future = @as(Io.Future(void), undefined);
    try std.testing.expect(!ui.idleEnter());
    ui.future = null;
    ui.settings_open = true;
    try std.testing.expect(!ui.idleEnter());
    ui.settings_open = false;
    ui.size.columns = 8;
    try std.testing.expect(!ui.idleEnter());
    ui.size.columns = 80;
    ui.size.rows = 6;
    try std.testing.expect(!ui.idleEnter());
    ui.size.rows = 24;
    _ = try ui.inbox.enqueue(std.testing.allocator, .steering, "pending");
    try std.testing.expect(!ui.idleEnter());
}
test "idle Enter precedes rapid nonempty submit and preserves following draft" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("\r\rquestion\rnext draft", sink);
    try std.testing.expect(ui.deferred_submit != null);
    try std.testing.expectEqualStrings("question", ui.deferred_submit.?.editor.bytes.items);
    try std.testing.expectEqualStrings("next draft", ui.editor.bytes.items);
    try std.testing.expect(ui.future == null and !ui.busy and ui.prompt == null);
    try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);
    try std.testing.expectEqual(@as(usize, 0), ui.input_history.entries.items.len);
    try ui.draw();
    try std.testing.expectEqual(@as(u16, 2), ui.frame_idle_breaks);
    try ui.flushDeferredSubmit();
    try std.testing.expect(ui.deferred_submit != null and ui.future == null and !ui.busy and ui.prompt == null);
    try std.testing.expectEqualStrings("question", ui.deferred_submit.?.editor.bytes.items);
    try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);
    try std.testing.expectEqual(@as(usize, 0), ui.input_history.entries.items.len);
    testAcknowledgeFullFrame(&ui);
    try ui.flushDeferredSubmit();
    try std.testing.expect(ui.deferred_submit == null and ui.future == null and !ui.busy and ui.prompt == null);
    try std.testing.expectEqualStrings("Use /login to sign in to the selected provider.", ui.notice.text);
    try std.testing.expectEqualStrings("next draft", ui.editor.bytes.items);
    try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
    try std.testing.expectEqual(NoticeLevel.failure, ui.records.items[0].notice_level);
}
test "idle Enter does not release an acknowledged draft erased in the same read batch" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("deleted-draft", sink);
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(@as(usize, 1), screen.count("deleted-draft"));
    try ui.parser.feed("\x15\r", sink);
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(@as(usize, 0), screen.count("deleted-draft"));
    try std.testing.expectEqual(@as(usize, 2), screen.count("fixture@?:--%> "));
    try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);
    try ui.parser.feed("/", sink);
    try replayToolFrame(&ui, &screen);
    try Ui.key(&ui, .escape);
    try Ui.key(&ui, .clear);
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(@as(usize, 0), screen.count("deleted-draft"));
}
test "rendered unacknowledged body window applies admission pressure" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    const index = try ui.add(.assistant, "");
    ui.draft = index;
    const bytes = try std.testing.allocator.alloc(u8, 128 * 1024);
    defer std.testing.allocator.free(bytes);
    @memset(bytes, 'x');
    try ui.records.items[index].append(std.testing.allocator, bytes);
    const body = ui.records.items[index].stream.?;
    try body.build();
    // Parsing is sliced: the first window is bounded and the remainder is still
    // queued, which is exactly the admission-pressure signal.
    try std.testing.expect(body.pendingBytes() != 0);
    try std.testing.expect(body.stats.max_window_bytes <= 4 * 1024 + 64 * 1024 + 2048);
    try std.testing.expectEqual(@as(usize, 128 * 1024), body.windowBytes());
    try std.testing.expect(ui.displayBackpressured());
    body.abort();
}
test "body ACK releases admission pressure even with a retained prefix" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    const index = try ui.add(.assistant, "");
    ui.draft = index;
    const bytes = try std.testing.allocator.alloc(u8, 64 * 1024);
    defer std.testing.allocator.free(bytes);
    @memset(bytes, 'x');
    bytes[1] = '\n';
    try ui.records.items[index].append(std.testing.allocator, bytes);
    const body = ui.records.items[index].stream.?;
    try std.testing.expect(ui.displayBackpressured());
    try body.build();
    try std.testing.expectEqual(@as(usize, 1), try body.commit(1));
    try std.testing.expectEqual(bytes.len - 2, body.pendingBytes());
    try std.testing.expect(!ui.displayBackpressured());
    try body.append("xx");
    try std.testing.expect(ui.displayBackpressured());
}

test "suggestion diagnostics are opt-in, local and emitted once per live generation" {
    var fake: FakeRemote = .{ .suggestion = .{ .generation = 7, .diagnostic = .request_failed } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    fake.suggestion = .{ .generation = 8, .diagnostic = .invalid_format };
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);
    ui.connection.suggestion_debug = true;
    fake.suggestion = .{ .generation = 9, .diagnostic = .no_follow_up };
    ui.observeAdvisories();
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
    try expectNoticeRow(&ui.records.items[0], .plain, "Suggestion skipped: no clear follow-up.");
    fake.suggestion = .{ .generation = 10, .diagnostic = .timeout };
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 2), ui.records.items.len);
    try expectNoticeRow(&ui.records.items[1], .plain, "Suggestion skipped: request timed out.");
    try std.testing.expect(ui.suggestionFrame(ui.connection.current()) == null);
    try std.testing.expectEqual(@as(usize, 0), ui.input_history.entries.items.len);
}
