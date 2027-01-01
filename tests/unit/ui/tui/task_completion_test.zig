test "completion bell only follows live successful tasks in the current session" {
    var fake: FakeRemote = .{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    const Case = enum { history, before_watch, muted, canceled, paused, failed, live };
    for (std.meta.tags(Case)) |case| {
        const status: r.Status = switch (case) {
            .canceled => .canceled,
            .paused => .paused,
            .failed => .failed,
            else => .success,
        };
        ui.connection.completion_bell = case != .muted;
        fake.item = try session_client.ownEvent(std.testing.allocator, ui.remote_epoch, .{ .finished = .{ .status = status } });
        fake.item.?.history_replay = case == .history;
        fake.item.?.terminal_predates_watch = case == .before_watch;
        try ui.pumpRemote();
        try ui.finishReadyTask();
        try std.testing.expectEqual(@as(usize, @intFromBool(case == .live)), ui.pending_bells);
    }
    fake.snapshot.control_epoch += 1;
    try ui.pumpRemote();
    try std.testing.expectEqual(@as(usize, 0), ui.pending_bells);
}

test "completion bell waits for a partial title and survives an unstarted frame discard" {
    var pty = try StartupTestPty.init(24);
    defer pty.deinit();
    var fake: FakeRemote = .{ .project_dir = "/work/project" };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.terminal = &pty.term;
    try ui.draw();
    const cut = (std.mem.find(u8, ui.frame, "\x1b]2;") orelse return error.MissingTitle) + 5;
    ui.didWriteFrame(try ui.terminal.write(ui.frame[0..cut]));
    try std.testing.expectEqual(cut, ui.frame_offset);
    fake.item = try session_client.ownEvent(std.testing.allocator, ui.remote_epoch, .{ .finished = .{ .status = .success } });
    try ui.pumpRemote();
    try ui.finishReadyTask();
    try ui.writeFrame();
    try std.testing.expectEqual(@as(usize, 1), ui.pending_bells);
    try ui.draw();
    ui.discardResizedFrame();
    try ui.draw();
    try ui.writeFrame();
    try ui.draw();
    try ui.writeFrame();
    var buf: [4096]u8 = undefined;
    const bytes = buf[0..try captureExitBytes(pty.master, &buf)];
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, bytes, "\x1b]2;project\x07"));
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, bytes, "\x07"));
    try std.testing.expectEqual(@as(usize, 0), ui.pending_bells);
}

test "task summary leaves one blank row below the answer live and after restore" {
    for ([_]bool{ false, true }) |archived| for ([_][]const u8{ "reply-end", "reply-end\n\n" }) |reply| {
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        var screen: @import("../tests/regular_screen.zig").Screen = .{};
        try ui.toolCompleted(null, .{ .kind = .read, .label = "result.txt" }, .{ .text = "" }, false);
        try ui.applyEvent(.{ .assistant_committed = &.{.{ .text = reply }} }, false, true);
        if (!archived) try replayToolFrame(&ui, &screen);
        const result: r.Terminal = .{ .status = .success, .archived_summary = archived, .tool_calls = 10, .duration_ms = 143000 };
        try ui.applyEvent(.{ .finished = result }, false, true);
        if (!archived) ui.queueTerminalNotice(result);
        try replayToolFrame(&ui, &screen);
        try expectBlankBetween(&screen, "reply-end", "10 tool calls");
        try std.testing.expectEqual(@as(usize, 1), screen.count("10 tool calls"));
    };
}

test "cancellation leaves one blank row on each side live and after restore" {
    for ([_]bool{ false, true }) |archived| {
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        var screen: @import("../tests/regular_screen.zig").Screen = .{};
        _ = try ui.add(.user, "inspect");
        try ui.toolCompleted(4, .{ .kind = .bash, .label = "first-command" }, .{ .text = "" }, false);
        try ui.toolCompleted(5, .{ .kind = .bash, .label = "last-command" }, .{ .text = "", .canceled = true }, false);
        const result: r.Terminal = .{ .status = .canceled, .archived_summary = archived, .tool_calls = 5, .duration_ms = 123 };
        try ui.applyEvent(.{ .finished = result }, false, true);
        if (!archived) ui.queueTerminalNotice(result);
        try replayToolFrame(&ui, &screen);
        const label = if (archived) "Canceled" else canceled_notice;
        try std.testing.expect(!screen.visible("first-command"));
        try expectBlankBetween(&screen, "last-command", label);
        try expectBlankBetween(&screen, label, "5 tool calls");
    }
}

test "canceling before the first tool reuses the gap below the prompt" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    _ = try ui.add(.user, "inspect");
    try replayToolFrame(&ui, &screen);
    ui.queueTerminalNotice(.{ .status = .canceled, .duration_ms = 123 });
    try replayToolFrame(&ui, &screen);
    try expectBlankBetween(&screen, "inspect", canceled_notice);
}

fn expectTimedSummary(record: *const Record, comptime body: []const u8, comptime elapsed: []const u8) !void {
    const stamp = record.notice_completed_at orelse return error.MissingCompletionTime;
    for (stamp, "YYYY-MM-DD HH:mm") |byte, pattern| switch (pattern) {
        '-', ' ', ':' => try std.testing.expectEqual(pattern, byte),
        else => try std.testing.expect(std.ascii.isDigit(byte)),
    };
    try std.testing.expectEqualStrings(theme.muted ++ body ++ " · " ++ &stamp ++ " · " ++ elapsed ++ theme.reset, record.lines[record.lines.len - 1]);
}

test "completed tasks append one muted task summary row" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.setNotice(.quiet, "Ready");
    const success: r.Terminal = .{ .status = .success, .duration_ms = 1234, .tool_calls = 5, .files_edited = 2 };
    ui.last_terminal = success;
    ui.setNotice(.quiet, Ui.terminalNotice(success));
    ui.queueTerminalNotice(success);
    try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
    const record = ui.records.items[0];
    try std.testing.expectEqual(NoticeLevel.plain, record.notice_level);
    try std.testing.expectEqual(@as(?u64, 1234), record.notice_duration_ms);
    try std.testing.expectEqual(@as(u32, 5), record.notice_tool_calls);
    try std.testing.expectEqual(@as(?u32, 2), record.notice_files_edited);
    try std.testing.expect(record.body.items.len == 0);
    var failed: r.Terminal = .{ .status = .failed, .detail = error.ModelRequestFailed, .duration_ms = 42, .tool_calls = 1, .files_edited = 1 };
    failed.setFailureText("boom");
    ui.last_terminal = failed;
    ui.setNotice(.quiet, Ui.terminalNotice(failed));
    ui.queueTerminalNotice(failed);
    const second_index = ui.records.items.len - 1;
    const second = ui.records.items[second_index];
    try std.testing.expectEqual(NoticeLevel.failure, second.notice_level);
    try std.testing.expect(std.mem.find(u8, second.body.items, "boom") != null);
    try std.testing.expect(std.mem.findScalar(u8, second.body.items, '\x1b') == null);
    try std.testing.expectEqual(@as(?u64, 42), second.notice_duration_ms);
    try std.testing.expectEqual(@as(u32, 1), second.notice_tool_calls);
    try std.testing.expectEqual(@as(?u32, 1), second.notice_files_edited);
    // The outcome text and the muted summary render as separate transcript
    // rows; no display SGR bytes enter the sanitized notice body.
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    const drawn_success = ui.records.items[0];
    try std.testing.expectEqual(@as(usize, 1), drawn_success.lines.len);
    try expectTimedSummary(&drawn_success, "2 files via file tools · 5 tool calls", "1.23s");
    const drawn = ui.records.items[second_index];
    try std.testing.expect(drawn.lines.len >= 3);
    try std.testing.expectEqualStrings("", drawn.lines[drawn.lines.len - 2]);
    try expectTimedSummary(&drawn, "1 file via file tools · 1 tool call", "42ms");
    try std.testing.expect(std.mem.indexOf(u8, drawn.lines[drawn.lines.len - 1], "\u{fffd}") == null);
    // A round-limit pause keeps its concise wording and still shows the time.
    const paused: r.Terminal = .{ .status = .paused, .detail = error.RoundLimit, .duration_ms = 5, .files_edited = 0 };
    ui.queueTerminalNotice(paused);
    const third = ui.records.items[ui.records.items.len - 1];
    try std.testing.expect(std.mem.find(u8, third.body.items, "Paused at round limit; send a message to continue") != null);
    try std.testing.expectEqual(@as(?u64, 5), third.notice_duration_ms);
    try std.testing.expect(std.mem.findScalar(u8, third.body.items, '\x1b') == null);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    const drawn_third = ui.records.items[ui.records.items.len - 1];
    try std.testing.expectEqualStrings("", drawn_third.lines[drawn_third.lines.len - 2]);
    try expectTimedSummary(&drawn_third, "0 tool calls", "5ms");
    // A synthetic success without a measurement stays silent.
    const legacy: r.Terminal = .{ .status = .success };
    const before = ui.records.items.len;
    ui.queueTerminalNotice(legacy);
    try std.testing.expectEqual(before, ui.records.items.len);
}
test "terminal summaries freeze known quota once, omit unknown, and reflow as one row" {
    const quota = @import("../core/quota.zig");
    const Source = struct {
        view: quota.View,
        reads: usize = 0,

        fn current(raw: *anyopaque) Connection.State {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.reads += 1;
            return .{ .runtime = null, .model = "fixture", .base_url = "", .quota = self.view };
        }
    };
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var source: Source = .{ .view = .{ .provider = .deepseek, .status = .ready, .cny = try quota.Amount.parse("19.0400") } };
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    ui.connection.context = &source;
    ui.connection.current_fn = Source.current;

    var vtable = ui.io.vtable.*;
    vtable.now = struct {
        fn fixed(_: ?*anyopaque, _: Io.Clock) Io.Timestamp {
            return .fromNanoseconds(1_700_000_000 * std.time.ns_per_s);
        }
    }.fixed;
    ui.io.vtable = &vtable;
    const measured: r.Terminal = .{ .status = .success, .tool_calls = 1, .duration_ms = 44_200, .files_edited = 0 };
    ui.queueTerminalNotice(measured);
    const now = ui.wallSeconds();
    source.view = .{
        .provider = .openai_codex,
        .status = .ready,
        .stale = true,
        .primary = .{ .used_percent = 100, .reset_unix = now + 90 * 60 },
        .secondary = .{ .used_percent = 100, .reset_unix = now + 150 * 60 },
    };
    ui.queueTerminalNotice(.{ .status = .canceled, .detail = error.Canceled, .duration_ms = 42, .files_edited = 0 });
    // An exhausted window with an unknown reset must not use a different
    // window's reset, even when the snapshot has a stale reading.
    source.view.secondary.?.reset_unix = null;
    ui.queueTerminalNotice(.{ .status = .failed, .detail = error.ModelRequestFailed, .duration_ms = 42, .files_edited = 0 });
    source.view = .{ .provider = .opencode_go, .status = .ready, .primary = .{ .used_percent = 33, .reset_unix = now - 1 } };
    ui.queueTerminalNotice(measured);
    ui.io = std.testing.io;
    try std.testing.expectEqual(@as(usize, 4), source.reads);
    const base = "1 tool call";
    const first = &ui.records.items[0];
    var buffer: [17]u8 = undefined;
    const stamp = @import("../platform/local_time.zig").minute(&buffer, now).?;
    try std.testing.expectEqualStrings(stamp, &first.notice_completed_at.?);
    const with_quota = base ++ " · ¥19.0400";
    const prefix = theme.muted ++ with_quota ++ " · ";
    const suffix = " · 44.2s" ++ theme.reset;
    const full_width = text.styledWidth(prefix) + stamp.len + text.styledWidth(suffix);
    for ([_]usize{ 80, 23, full_width - 12, full_width - 11, full_width - 6, full_width - 5, full_width - 1, full_width, 80 }) |width| {
        try first.layout(ui.allocator, width);
        try std.testing.expectEqual(@as(usize, 1), first.lines.len);
        try std.testing.expect(text.styledWidth(first.lines[0]) <= width);
        if (width >= full_width) {
            try expectTimedSummary(first, with_quota, "44.2s");
        } else if (width >= full_width - 5) {
            try std.testing.expectEqualStrings(prefix ++ stamp[5..16] ++ suffix, first.lines[0]);
        } else if (width >= full_width - 11) {
            try std.testing.expectEqualStrings(prefix ++ stamp[11..16] ++ suffix, first.lines[0]);
        } else {
            try std.testing.expectEqualStrings(if (width == 23) theme.muted ++ base ++ suffix else theme.muted ++ with_quota ++ suffix, first.lines[0]);
        }
    }
    const stopped = &ui.records.items[1];
    try stopped.layout(ui.allocator, 80);
    try expectTimedSummary(stopped, "0 tool calls · resets in 2h stale", "42ms");
    const failed = &ui.records.items[2];
    try failed.layout(ui.allocator, 80);
    try expectTimedSummary(failed, "0 tool calls", "42ms");
    const elapsed = &ui.records.items[3];
    try elapsed.layout(ui.allocator, 80);
    try expectTimedSummary(elapsed, base, "44.2s");
    try std.testing.expectEqual(@as(usize, 4), ui.records.items.len);
    try std.testing.expectEqual(@as(usize, 4), source.reads);
}
test "input policy pauses stay red in conversation and out of the footer" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    ui.setNotice(.quiet, "Ready");
    for ([_]anyerror{ error.InvalidSummary, error.InsufficientCompaction }) |detail| {
        try std.testing.expect(r.compactionPause(detail));
        const result: r.Terminal = .{ .status = .paused, .detail = detail };
        ui.last_terminal = result;
        ui.setNotice(.quiet, Ui.terminalNotice(result));
        ui.queueTerminalNotice(result);
        const record = ui.records.items[ui.records.items.len - 1];
        try std.testing.expectEqual(NoticeLevel.failure, record.notice_level);
        try std.testing.expect(std.mem.find(u8, record.body.items, @errorName(detail)) != null);
        const hint = try ui.hint(arena.allocator(), ui.connection.current());
        try std.testing.expect(std.mem.find(u8, hint, "round limit") == null);
        try std.testing.expect(std.mem.find(u8, hint, "HTTP") == null);
        ui.removeRecord(ui.records.items.len - 1);
    }
}
test "neutral footer keeps capability pending but not queue counts or storage faults" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var state = ui.connection.current();
    state.settings_notice = .init(.capability_pending, "Thinking setting not applied. Supported levels unknown.");
    state.pending_default_effort = .medium;
    ui.setNotice(.quiet, "Ready");
    // The deliberate policy pause is conversation detail only.
    var result: r.Terminal = .{ .status = .paused, .detail = error.InsufficientCompaction };
    ui.last_terminal = result;
    ui.setNotice(.quiet, Ui.terminalNotice(result));
    ui.queueTerminalNotice(result);
    const expected = "Thinking setting not applied. Supported levels unknown.";
    try std.testing.expectEqualStrings(expected, try ui.hint(arena.allocator(), state));
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "Paused: InsufficientCompaction") != null);
    testAcknowledgeFullFrame(&ui);
    _ = try ui.inbox.enqueue(std.testing.allocator, .follow_up, "retained queued input");
    try std.testing.expect(ui.remote() == null);
    try std.testing.expectEqual(@as(usize, 1), ui.queueSnapshot().follow_up);
    states: {
        var queued_state = state;
        queued_state.settings_notice = null;
        queued_state.pending_default_effort = null;
        const queued = try ui.hint(arena.allocator(), queued_state);
        try std.testing.expect(std.mem.find(u8, queued, "Current task") == null);
        try std.testing.expect(std.mem.find(u8, queued, "Next turn") == null);
        break :states;
    }
    // Storage faults are migrated by observeAdvisories, not aggregated here.
    state.settings_error = error.TestSettingsFailure;
    state.log_error = error.TestLogFailure;
    const storage = try ui.hint(arena.allocator(), state);
    try std.testing.expect(std.mem.find(u8, storage, "Save settings") == null);
    try std.testing.expect(std.mem.find(u8, storage, "Record session journal") == null);
    // Cancellation is a warning with one blank row even without task timing.
    result = .{ .status = .canceled, .detail = error.Canceled };
    ui.last_terminal = result;
    ui.setNotice(.quiet, Ui.terminalNotice(result));
    ui.queueTerminalNotice(result);
    const canceled = &ui.records.items[ui.records.items.len - 1];
    try canceled.layout(std.testing.allocator, 80);
    try std.testing.expectEqual(NoticeLevel.warning, canceled.notice_level);
    try std.testing.expectEqual(@as(usize, 2), canceled.lines.len);
    try std.testing.expect(std.mem.find(u8, canceled.lines[0], theme.warning ++ canceled_notice) != null);
    try std.testing.expectEqualStrings("", canceled.lines[1]);
    try std.testing.expectEqualStrings("Task canceled", canceled.body.items);
    try std.testing.expect(std.mem.find(u8, try ui.hint(arena.allocator(), state), "Task canceled") == null);
}
test "capability pending hint deduplicates only the matching saved warning" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var state = ui.connection.current();
    state.settings_notice = .init(.capability_pending, "Thinking setting not applied. Supported levels unknown.");
    for ([_][]const u8{
        "Thinking capabilities are loading; try Shift+Tab again shortly",
        "Thinking capabilities unknown: refresh /model or declare reasoning levels in configuration",
    }) |notice| {
        ui.setNotice(.capability_pending, notice);
        try std.testing.expectEqualStrings(notice, try ui.hint(arena.allocator(), state));
        // Storage faults are no longer aggregated into the same footer line.
        state.settings_error = error.TestSettingsFailure;
        try std.testing.expectEqualStrings(notice, try ui.hint(arena.allocator(), state));
        state.settings_error = null;
    }
    ui.setNotice(.warning, "Could not save thinking option; previous option kept");
    const unrelated = try ui.hint(arena.allocator(), state);
    try std.testing.expect(std.mem.find(u8, unrelated, ui.notice.text) == null);
    try std.testing.expect(std.mem.find(u8, unrelated, state.settings_notice.?.text) != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, unrelated, '\x1b') == null);
}
test "menu restore outcome and owner snapshot share one transcript receipt" {
    try text.initLocale();
    var fixture = SelectionFixture{ .settings_notice = .init(.restored, session_client.restored_notice) };
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    // The outcome and settings snapshot describe a single view transition.
    try std.testing.expect(!ui.history_notice_shown);
    ui.setNotice(.restored, session_client.restored_notice);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("", try ui.hint(arena.allocator(), ui.connection.current()));
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
    try std.testing.expectEqual(NoticeLevel.plain, ui.records.items[0].notice_level);
    try ui.draw();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, ui.frame, session_client.restored_notice));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, ui.frame, "prior tools are NOT rerun"));
    testAcknowledgeFullFrame(&ui);
}
test "restored banner survives a terminal delivered before advisory observation" {
    try text.initLocale();
    const Owner = struct {
        const warning = "Thinking setting not applied. Supported levels unknown.";
        fn current(raw: *anyopaque) Connection.State {
            var state = FakeRemote.current(raw);
            state.settings_notice = .init(.capability_pending, warning);
            return state;
        }
    };
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.connection.current_fn = Owner.current;
    fake.snapshot.control_epoch = 2;
    const target: session_client.ResumeTarget = .{ .id = "0123456789abcdef0123456789abcdef".*, .title = .fromText("Title\n\u{202e} example") };
    fake.snapshot.session_id = target.id;
    ui.size = .{ .columns = 70, .rows = 7 };
    var outcome: session_client.Outcome = .{ .switched = true, .restored = true, .notice = try target.boundary(std.testing.allocator) };
    defer outcome.deinit(std.testing.allocator);
    ui.acceptManage(&outcome, true);
    fake.item = try session_client.ownEvent(std.testing.allocator, 2, .{ .user_committed = .{ .id = 1, .text = "first historical prompt" } });
    fake.item.?.history_replay = true;
    fake.item.?.history_display_reset = true;
    try ui.pumpDisplay();
    try std.testing.expectEqual(@as(usize, 2), ui.records.items.len);
    try std.testing.expectEqual(.notice, ui.records.items[0].kind);
    try std.testing.expectEqual(.user, ui.records.items[1].kind);
    try std.testing.expectEqualStrings("first historical prompt", ui.records.items[1].body.items);
    fake.item = try session_client.ownEvent(std.testing.allocator, 2, .{ .finished = .{ .status = .success } });
    try ui.pumpDisplay();
    try ui.finishReadyTask();
    try std.testing.expectEqualStrings("Ready", ui.notice.text);
    ui.observeAdvisories();
    try ui.draw();
    try std.testing.expect(std.mem.indexOf(u8, ui.frame, "\u{202e}") == null);
    // The unsafe title codepoint may be displayed as a replacement glyph.
    const boundary_at = std.mem.indexOf(u8, ui.frame, "Resumed: Title") orelse return error.MissingBoundary;
    try std.testing.expect(std.mem.indexOf(u8, ui.frame[boundary_at..], "example") != null);
    try std.testing.expect(boundary_at < std.mem.indexOf(u8, ui.frame, "first historical prompt").?);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, ui.frame, "Resumed:"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, ui.frame, Owner.warning));
    testAcknowledgeFullFrame(&ui);
}
test "restored banner keeps unrelated action and storage failures visible" {
    var fixture = SelectionFixture{ .settings_notice = .init(.restored, session_client.restored_notice) };
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    try replayMessages(&ui, std.testing.allocator, &.{.{ .role = .user, .blocks = &.{.{ .text = "retained question" }} }});
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var state = ui.connection.current();
    // An unrelated action success keeps its own notice; only the canonical
    // restored twin is dropped.
    ui.setNotice(.warning, "Could not save thinking option; previous option kept");
    const action = try ui.hint(arena.allocator(), state);
    try std.testing.expectEqualStrings("", action);
    try std.testing.expect(std.mem.find(u8, action, session_client.restored_notice) == null);
    // Unrelated capability warnings still appear next to the banner.
    state.settings_notice = .init(.capability_pending, "Thinking setting not applied. Supported levels unknown.");
    ui.setNotice(.quiet, "Ready");
    const capability = try ui.hint(arena.allocator(), state);
    try std.testing.expectEqualStrings(state.settings_notice.?.text, capability);
    // Real storage failures are never hidden by the restored state.
    state.settings_error = error.TestSettingsFailure;
    state.log_error = error.TestLogFailure;
    const storage = try ui.hint(arena.allocator(), state);
    try std.testing.expect(std.mem.find(u8, storage, "TestSettingsFailure") == null);
    try std.testing.expect(std.mem.find(u8, storage, "TestLogFailure") == null);
    try std.testing.expect(std.mem.find(u8, storage, session_client.restored_notice) == null);
}
test "selection restore success is plain and published once" {
    const message = "New chat. Model selection restored. No history loaded.";
    const Fake = struct {
        fn current(_: *anyopaque) Connection.State {
            return .{ .runtime = null, .available = true, .model = "fixture", .base_url = "", .settings_notice = .init(.plain, message) };
        }
    };
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.connection.current_fn = Fake.current;
    ui.observeAdvisories();
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
    try std.testing.expectEqual(NoticeLevel.plain, ui.records.items[0].notice_level);
    try std.testing.expectEqualStrings(message, ui.records.items[0].body.items);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expect(std.mem.find(u8, try ui.hint(arena.allocator(), ui.connection.current()), message) == null);
    try std.testing.expect(!ui.history_notice_shown);
}
test "per-view reset releases restored ownership for the next view" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .control_epoch = 1 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    try replayMessages(&ui, std.testing.allocator, &.{.{ .role = .user, .blocks = &.{.{ .text = "retained question" }} }});
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var state = ui.connection.current();
    state.settings_notice = .init(.restored, session_client.restored_notice);
    ui.setNotice(.restored, session_client.restored_notice);
    try std.testing.expectEqualStrings("", try ui.hint(arena.allocator(), state));
    ui.observeAdvisories();
    try std.testing.expect(ui.history_notice_shown);
    // A different view may publish its own restore.
    fake.snapshot.control_epoch = 2;
    try ui.resetSessionView(&fake.snapshot);
    try std.testing.expect(!ui.history_notice_shown);
    try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);
    ui.setNotice(.restored, session_client.restored_notice);
    try std.testing.expectEqualStrings("", try ui.hint(arena.allocator(), state));
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
    try std.testing.expectEqual(NoticeLevel.plain, ui.records.items[0].notice_level);
    try std.testing.expectEqual(@as(u64, 2), ui.remote_epoch);
}
test "evicted restored banner never resurrects a stale footer success" {
    try text.initLocale();
    var fixture = SelectionFixture{ .settings_notice = .init(.restored, session_client.restored_notice) };
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    try replayMessages(&ui, std.testing.allocator, &.{.{ .role = .user, .blocks = &.{.{ .text = "retained question" }} }});
    ui.setNotice(.restored, session_client.restored_notice);
    ui.observeAdvisories();
    try std.testing.expect(ui.history_notice_shown);
    const banner_id = ui.records.items[ui.records.items.len - 1].id;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("", try ui.hint(arena.allocator(), ui.connection.current()));
    // Unrelated updates keep working without turning the suppressed success
    // into a lingering or reappearing footer notice.
    ui.setNotice(.warning, "Could not save thinking option; previous option kept");
    try std.testing.expectEqualStrings("", try ui.hint(arena.allocator(), ui.connection.current()));
    ui.setNotice(.restored, session_client.restored_notice);
    try std.testing.expectEqualStrings("", try ui.hint(arena.allocator(), ui.connection.current()));
    // Drop the banner row itself: suppression is owned by the view, never
    // re-derived by scanning records, so no stale success is fabricated.
    ui.removeRecord(ui.record_index.get(banner_id).?);
    ui.observeAdvisories();
    try std.testing.expectEqualStrings("", try ui.hint(arena.allocator(), ui.connection.current()));
    try ui.draw();
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, ui.frame, session_client.restored_notice));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, ui.frame, "prior tools are NOT rerun"));
    testAcknowledgeFullFrame(&ui);
}
test "read command errors include a safe reason after error and never display raw results" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    const call = try shared.tools.Call.init(std.testing.allocator, "read_file", "{\"path\":\"README.md\"}");
    defer call.deinit(std.testing.allocator);
    const caption = try presentation.fromCall(std.testing.allocator, call);
    defer caption.deinit(std.testing.allocator);
    const reason = "FileNotFound: open README.md";
    try ui.toolCompleted(null, caption, .{ .text = "{\"operation\":\"open\",\"error\":\"FileNotFound\",\"path\":\"README.md\"}", .is_error = true, .duration_ms = 3 }, false);
    try std.testing.expectEqualStrings("✗ read_file README.md", ui.records.items[0].body.items);
    try std.testing.expectEqualStrings(reason, ui.records.items[0].failure_reason.?);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, reason) != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "3ms") != null);
    testAcknowledgeFullFrame(&ui);
    try ui.toolCompleted(null, caption, .{ .text = "{\"private-result\":\"secret\"}\n\x1b[2J", .is_error = true }, false);
    // Unknown result bodies are never used as stage failure captions.
    try std.testing.expectEqualStrings("file operation failed", ui.records.items[1].failure_reason.?);
    try std.testing.expect(std.mem.findScalar(u8, ui.records.items[1].failure_reason.?, 0x1b) == null);
    const filtered = &ui.records.items[1];
    try filtered.layout(std.testing.allocator, 200);
    try std.testing.expectEqual(@as(usize, 2), filtered.lines.len);
    try std.testing.expectEqualStrings(theme.failure ++ "  ↳ file operation failed" ++ theme.reset, filtered.lines[1]);
    try std.testing.expect(std.mem.indexOf(u8, filtered.lines[0], "secret") == null);
    try std.testing.expect(std.mem.indexOf(u8, filtered.lines[0], "\x1b[2J") == null);
    try ui.toolCompleted(null, caption, .{ .text = "FileNotFound", .is_error = true, .canceled = true }, false);
    try std.testing.expectEqualStrings("– read_file README.md", ui.records.items[2].body.items);
    try ui.toolCompleted(null, caption, .{ .text = "", .is_error = true }, false);
    const empty = &ui.records.items[ui.records.items.len - 1];
    try empty.layout(std.testing.allocator, 80);
    try std.testing.expect(empty.command_spans.items[0].outcome == .failed and empty.failure_reason == null and empty.lines.len == 1);
    // Sharing the file formatter must not expose the process streams in a normal bash row.
    try ui.toolCompleted(null, .{ .kind = .bash, .label = "false" }, .{ .text = "{\"exit_code\":7,\"stderr\":\"private error\",\"stdout\":\"private output\"}", .is_error = true }, false);
    try std.testing.expectEqualStrings("exit 7", ui.records.items[ui.records.items.len - 1].failure_reason.?);
    try ui.toolCompleted(null, .{ .kind = .bash, .label = "fixture" }, .{ .text = "{\"operation\":\"bash_execute\",\"error\":\"PipeReadFailed\"}", .is_error = true }, false);
    try std.testing.expectEqualStrings("Running command: PipeReadFailed", ui.records.items[ui.records.items.len - 1].failure_reason.?);
    // A local failure has no automatic reason; there must be no dangling separator.
    try ui.toolCompleted(null, .{ .kind = .bash, .label = "false" }, .{ .text = "{}", .is_error = true }, true);
    const local = &ui.records.items[ui.records.items.len - 1];
    try std.testing.expect(local.failure_reason == null);
    try local.layout(std.testing.allocator, 200);
    try std.testing.expectEqual(@as(usize, 1), local.lines.len);
    try std.testing.expect(std.mem.indexOf(u8, local.lines[0], "✗") != null);
    try std.testing.expect(std.mem.indexOf(u8, local.lines[0], " · ") == null);
}
test "background exits preserve the tool stage until an explicit local command" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    try ui.toolCompleted(null, .{ .kind = .read, .label = "before-bg" }, .{ .text = "" }, false);
    try ui.applyEvent(.{ .background_completed = .{ .id = background_status.Id.from("job"), .command = background_status.Command.from("sleep"), .result = .success, .duration_ms = 10 } }, false, true);
    try std.testing.expectEqual(@as(usize, 1), ui.stageCount());
    try ui.toolCompleted(null, .{ .kind = .read, .label = "after-bg" }, .{ .text = "" }, false);
    try ui.applyEvent(.{ .tool_result = .{ .id = 9, .local = true, .name = "bash", .result = .{ .text = "{\"stdout\":\"local-only\",\"stderr\":\"\",\"exit_code\":0}" } } }, false, true);
    try std.testing.expectEqual(@as(usize, 0), ui.stageCount());
    try ui.toolCompleted(null, .{ .kind = .read, .label = "after-local" }, .{ .text = "" }, false);
    try ui.applyEvent(.{ .user_committed = .{ .id = 10, .text = "next-user" } }, false, true);
    try std.testing.expectEqual(@as(usize, 0), ui.stageCount());
    const rows = ui.records.items;
    try std.testing.expectEqual(@as(usize, 3), rows.len);
    for ([_][]const u8{ "bash", "local-only", "next-user" }, rows) |marker, row| {
        try std.testing.expect(std.mem.find(u8, row.body.items, marker) != null);
    }
}

test "terminal features completion summary stays on one row in both languages" {
    try text.initLocale();
    const stats = @import("../util/line_stats.zig");
    var metrics = stats.Turn{ .commands = 3, .tokens = 321, .tests_passed = 1, .tests_failed = 1 };
    metrics.noteEdit(.{ .changes = .{ .modified = 1, .added = 3 } });
    metrics.noteEdit(.{ .changes = .{ .removed = 2, .added = 4 } });
    try std.testing.expect(stats.isTestCommand("zig build test"));
    try std.testing.expect(!stats.isTestCommand("zig build test || true"));
    try std.testing.expect(!stats.isTestCommand("echo 'pytest'"));
    for ([_]bool{ true, false }) |zh| {
        for (0..150) |columns| {
            const line = try presentation.turnSummary(std.testing.allocator, 5, 2, 1234, columns, metrics, .{}, zh);
            defer std.testing.allocator.free(line);
            try std.testing.expect(text.styledWidth(line) <= columns);
            try std.testing.expect(std.mem.findAny(u8, line, "\r\n") == null);
            const combined = if (zh) "2 文件 (~1 +7 -2)" else "2 files (~1 +7 -2)";
            if (std.mem.findScalar(u8, line, '~') != null) try std.testing.expect(std.mem.find(u8, line, combined) != null);
            if (columns > 128) {
                try std.testing.expect(std.mem.find(u8, line, combined) != null);
                try std.testing.expect(std.mem.find(u8, line, "321") != null);
                try std.testing.expect(std.mem.find(u8, line, if (zh) "1 失败" else "1 failed") != null);
            }
        }
    }
}

test "file changes stay next to the file count before test results" {
    const t = std.testing;
    const stats = @import("../util/line_stats.zig");
    const metrics: stats.Turn = .{ .changes = .{ .modified = 12, .added = 35, .removed = 8 }, .tests_passed = 3 };
    const base = "2 calls (2 edits) · 1 file";
    const combined = base ++ " (~12 +35 -8)";
    const full_width = text.width(combined ++ " · 42ms");
    for ([_]usize{ full_width - 1, full_width, 120 }) |width| {
        const row = try presentation.turnSummary(t.allocator, 2, 1, 42, width, metrics, .{ .edits = 2 }, false);
        defer t.allocator.free(row);
        const expected = if (width == 120) combined ++ " · test runs 3 ok 0 failed · 42ms" else if (width == full_width) combined ++ " · 42ms" else base ++ " · 42ms";
        try t.expectEqualStrings(expected, row[theme.muted.len .. row.len - theme.reset.len]);
    }
    const unknown = try presentation.turnSummary(t.allocator, 2, null, 42, 120, metrics, .{ .edits = 2 }, false);
    defer t.allocator.free(unknown);
    try t.expectEqualStrings(theme.muted ++ "2 calls (2 edits) · ~12 +35 -8 · test runs 3 ok 0 failed · 42ms" ++ theme.reset, unknown);
}

test "file operation totals are distinct from unique paths and keep narrow summaries whole" {
    const t = std.testing;
    try text.initLocale();
    for ([_]bool{ true, false }) |zh| {
        const group = if (zh) "10 次调用（4 次读取，2 次写入，4 条命令）" else "10 calls (4 reads, 2 edits, 4 cmds)";
        const full_width = text.width(group) + text.width(" · 38.0s");
        const compact = if (zh) "10 调用" else "10 tools";
        for (0..121) |width| {
            const row = try presentation.turnSummary(t.allocator, 10, 1, 38000, width, .{ .commands = 4, .tokens = 12800 }, .{ .reads = 4, .edits = 2 }, zh);
            defer t.allocator.free(row);
            try t.expect(text.styledWidth(row) <= width);
            if (width >= "38.0s".len) try t.expect(std.mem.endsWith(u8, row, "38.0s" ++ theme.reset));
            if (width >= full_width) {
                try t.expect(std.mem.startsWith(u8, row[theme.muted.len..], group));
            } else {
                try t.expect(std.mem.find(u8, row, if (zh) "（" else "(") == null);
                try t.expect(std.mem.find(u8, row, if (zh) "）" else ")") == null);
                if (width >= text.width(compact) + text.width(" · 38.0s")) try t.expect(std.mem.startsWith(u8, row[theme.muted.len..], compact));
            }
            if (width >= 80) {
                for ([_][]const u8{ if (zh) "1 文件" else "1 file", "12.8k" }) |field|
                    try t.expect(std.mem.find(u8, row, field) != null);
            }
        }
    }
}
