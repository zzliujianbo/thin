test "local command restore is adjacent display only with paired result" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    const messages = [_]p.Message{
        .{ .role = .user, .blocks = &.{.{ .text = "  !exit 7" }} },
        .{ .role = .assistant, .origin = .local_command, .blocks = &.{
            .{ .text = "Translated host explanation" },
            .{ .tool_call = .{ .id = "local_command_1", .name = "bash", .arguments = "{\"command\":\"must-not-execute\"}" } },
        } },
        .{ .role = .tool, .origin = .local_command, .blocks = &.{.{ .tool_result = .{ .call_id = "local_command_1", .text = "{\"stdout\":\"restored-stream\",\"stderr\":\"restored-error\",\"exit_code\":7}", .is_error = true } }} },
    };
    try std.testing.expectEqual(@as(usize, 1), messages[1].displayBlocks().len);
    try replayMessages(&ui, std.testing.allocator, &messages);
    try std.testing.expect(bridge.pop() == null);
    try std.testing.expect(!ui.busy);
    try std.testing.expectEqual(@as(usize, 3), ui.records.items.len);
    try std.testing.expect(ui.records.items[1].command_row);
    try std.testing.expect(!ui.records.items[2].command_row);
    try ui.draw();
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try screen.replay(ui.frame);
    for ([_][]const u8{ "restored-stream", "restored-error", "Command exited with status 7" }) |label| try std.testing.expectEqual(@as(usize, 1), screen.count(label));
    for ([_][]const u8{ "stdout:", "stderr:", "exit:", "output encoding:" }) |label| try std.testing.expectEqual(@as(usize, 0), screen.count(label));
    try std.testing.expect(std.mem.indexOf(u8, ui.frame, "Translated host explanation") == null);
}

fn expectWindowTitle(ui: *Ui, comptime title: ?[]const u8) !void {
    try ui.draw();
    const prefix = "\x1b]2;";
    try std.testing.expectEqual(@as(usize, @intFromBool(title != null)), std.mem.count(u8, ui.frame, prefix));
    if (title) |name| try std.testing.expect(std.mem.find(u8, ui.frame, prefix ++ name ++ "\x07") != null);
    testAcknowledgeFullFrame(ui);
}

test "window title follows only the attached main task and skips unchanged frames" {
    var fake: FakeRemote = .{ .project_dir = "/work/项目" };
    fake.snapshot.busy = true;
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);

    try expectWindowTitle(&ui, "⠋ 项目");
    ui.clock_ms = activity.title_spinner_interval_ms - 1;
    try expectWindowTitle(&ui, null);
    ui.clock_ms += 1;
    try expectWindowTitle(&ui, "⠙ 项目");

    fake.item = try session_client.ownEvent(std.testing.allocator, ui.remote_epoch, .{ .finished = .{ .status = .canceled } });
    fake.snapshot.busy = false;
    try ui.pumpRemote();
    try ui.complete();
    try expectWindowTitle(&ui, "项目");
    fake.snapshot.available = false;
    try std.testing.expect(!ui.busy and ui.remoteSynchronizing());
    ui.clock_ms += activity.title_spinner_interval_ms;
    try expectWindowTitle(&ui, null);
}

test "window title advances between composer frames without redrawing the body" {
    var fake: FakeRemote = .{ .project_dir = "/work/project" };
    fake.snapshot.busy = true;
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    try expectWindowTitle(&ui, "⠋ project");
    ui.dirty = false;
    ui.clock_ms = 60;
    ui.animate();
    try std.testing.expect(ui.dirty);
    try expectWindowTitle(&ui, null);
    ui.dirty = false;
    ui.clock_ms = 80; // Ordinary tint redraws must not postpone the title.
    try expectWindowTitle(&ui, null);
    ui.clock_ms = 99;
    try std.testing.expectEqual(1, ui.nextWaitMs(false));
    ui.clock_ms += 1;
    ui.animate();
    ui.animateTitle();
    try std.testing.expect(!ui.dirty and ui.frame.len == 0);
    try std.testing.expectEqualStrings("\x1b]2;⠙ project\x07", ui.pending_title);

    ui.pending_title = ""; // The standalone OSC was written.
    try expectWindowTitle(&ui, null);
    ui.clock_ms = 120;
    ui.animate();
    try std.testing.expect(ui.dirty);
    try expectWindowTitle(&ui, null);
    ui.clock_ms = 200;
    try expectWindowTitle(&ui, "⠹ project");
}

test "window title leaves Ghostty a quiet interval after late writes and redraws" {
    var fake: FakeRemote = .{ .project_dir = "/work/project" };
    fake.snapshot.busy = true;
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);

    ui.clock_ms = 95;
    try ui.draw();
    ui.clock_ms = 198; // The first frame stalled until just before a clock boundary.
    testAcknowledgeFullFrame(&ui);
    for ([_]u64{ 200, 240, 273, 297 }) |now| {
        ui.clock_ms = now;
        try expectWindowTitle(&ui, null);
    }
    ui.clock_ms = 298;
    try expectWindowTitle(&ui, "⠙ project");
    ui.clock_ms += 1000; // Missing a full revolution must still advance once.
    try expectWindowTitle(&ui, "⠹ project");
    ui.clock_ms += 75;
    try expectWindowTitle(&ui, null);
}

test "passive resize keeps title animation independent of the suspended screen" {
    var fake: FakeRemote = .{ .project_dir = "/work/project" };
    fake.snapshot.busy = true;
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    try expectWindowTitle(&ui, "⠋ project");
    ui.resize(.{ .columns = 70, .rows = 24 });
    ui.clock_ms = 99;
    try std.testing.expectEqual(1, ui.nextWaitMs(false));
    ui.clock_ms += 1;
    ui.animate();
    ui.animateTitle();
    try std.testing.expect(ui.resize_waiting and !ui.dirty and ui.frame.len == 0);
    try std.testing.expectEqualStrings("\x1b]2;⠙ project\x07", ui.pending_title);
}

test "window title advances without repainting a static panel or interleaving partial writes" {
    var fake: FakeRemote = .{ .project_dir = "/work/project" };
    fake.snapshot.busy = true;
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    try drawJobsFixture(&ui);
    ui.dirty = false;
    ui.clock_ms = activity.title_spinner_interval_ms - 1;
    try std.testing.expectEqual(1, ui.nextWaitMs(false));
    ui.clock_ms += 1;
    ui.animate();
    ui.animateTitle();
    try std.testing.expect(!ui.dirty and ui.frame.len == 0);
    try std.testing.expectEqualStrings("\x1b]2;⠙ project\x07", ui.pending_title);

    ui.pending_title = ui.pending_title[5..]; // Split in the middle of the spinner.
    ui.clock_ms += activity.title_spinner_interval_ms;
    ui.animateTitle();
    try std.testing.expectEqualStrings("\x1b]2;⠙ project\x07"[5..], ui.pending_title);
    ui.requestDraw();
    try std.testing.expect(!ui.drawReady());
    ui.resize(.{ .columns = 70, .rows = 24 });
    try std.testing.expect(ui.pending_title.len == 0 and ui.resize_rescue[0] == 0x18);
    ui.resize_rescue = "";
    try std.testing.expect(ui.drawReady());
    try expectWindowTitle(&ui, "⠹ project");
}

test "window title spinner preserves safe UTF-8 within the OSC byte limit" {
    const prefix: [249]u8 = @splat('x');
    var fake: FakeRemote = .{ .project_dir = "/work/" ++ prefix ++ "项目" };
    fake.snapshot.busy = true;
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);

    try expectWindowTitle(&ui, "⠋ " ++ prefix);
    fake.snapshot.busy = false;
    try ui.pumpRemote();
    try ui.pumpRemote();
    try expectWindowTitle(&ui, prefix ++ "项目");
    fake.project_dir = "/work/bad\x07name";
    fake.snapshot.busy = true;
    try ui.pumpRemote();
    try expectWindowTitle(&ui, "⠋ thin");
}

test "running dot ticks between flow steps without moving the command" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.busy = true;
    ui.clock_ms = 360;
    try emitToolUi(&ui, .{ .tool_started = .{ .id = 1, .name = "bash", .started_ms = 360 } });
    ui.last_draw_ms = ui.clock_ms;
    ui.dirty = false;
    ui.clock_ms = 380;
    ui.animate();
    try std.testing.expect(!ui.dirty);
    // The first hold ends at 600. The first new shade arrives between
    // the 600 and 640 ms flow steps.
    ui.clock_ms = 600;
    ui.animate();
    try std.testing.expect(ui.dirty and ui.fast_step == 1);
    ui.last_draw_ms = ui.clock_ms;
    ui.dirty = false;
    ui.clock_ms = 619;
    ui.animate();
    try std.testing.expect(!ui.dirty);
    try std.testing.expectEqual(1, ui.nextWaitMs(false));
    ui.clock_ms = 620;
    ui.animate();
    try std.testing.expect(ui.dirty and ui.fast_step == 1);
    ui.last_draw_ms = ui.clock_ms;
    ui.dirty = false;
    ui.clock_ms = 643;
    ui.animate();
    try std.testing.expect(ui.dirty and ui.fast_step == 2);
    try std.testing.expectEqual(680, ui.fast_next_ms);
}

test "running tool flow advances one column per animation step" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    // The wall clock is deliberately far from zero; the row phase must come
    // from the call's own step, not from this value.
    ui.clock_ms = 5000;
    ui.busy = true;
    try emitToolUi(&ui, .{ .tool_started = .{ .id = 1, .name = "bash", .started_ms = 5000 } });
    const first = try ui.pendingCommand(std.testing.allocator, 79);
    defer std.testing.allocator.free(first);
    const expected_first = try std.fmt.allocPrint(std.testing.allocator, "{s} bash {s}(", .{
        theme.tool_name,
        theme.flow_band[0],
    });
    defer std.testing.allocator.free(expected_first);
    try std.testing.expect(std.mem.find(u8, first, expected_first) != null);

    // One 40ms frame advances exactly one column: the first command character
    // trails one shade and the next character owns the bright head.
    ui.clock_ms += 40;
    ui.animate();
    try std.testing.expectEqual(@as(u64, 1), ui.fast_step);
    const second = try ui.pendingCommand(std.testing.allocator, 79);
    defer std.testing.allocator.free(second);
    const expected_second = try std.fmt.allocPrint(std.testing.allocator, "{s} bash {s}({s}c", .{
        theme.tool_name,
        theme.flow_band[1],
        theme.flow_band[0],
    });
    defer std.testing.allocator.free(expected_second);
    try std.testing.expect(std.mem.find(u8, second, expected_second) != null);

    // A long stall still advances only one column; it never catches up by
    // jumping the head several cells.
    ui.clock_ms += 200;
    ui.animate();
    try std.testing.expectEqual(@as(u64, 2), ui.fast_step);
    const third = try ui.pendingCommand(std.testing.allocator, 79);
    defer std.testing.allocator.free(third);
    const expected_third = try std.fmt.allocPrint(std.testing.allocator, "{s} bash {s}({s}c{s}o", .{
        theme.tool_name,
        theme.flow_band[2],
        theme.flow_band[1],
        theme.flow_band[0],
    });
    defer std.testing.allocator.free(expected_third);
    try std.testing.expect(std.mem.find(u8, third, expected_third) != null);
}
test "streaming label advances one phase per animation frame" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.busy = true;
    ui.mode = .calling_model;
    ui.display.meter.reset();
    ui.display.meter.beginCall();
    ui.display.meter.observe(0, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
    ui.clock_ms = 400; // The rate window is known and output is streaming.
    ui.fast_step = 0;
    ui.fast_next_ms = ui.clock_ms;
    ui.animate();
    try std.testing.expectEqual(@as(u64, 1), ui.fast_step);
    const interval = activity.labelInterval(ui.display.view(ui.clock_ms).live_tps_tenths);
    // A late loop advances exactly one shade, never a catch-up jump.
    ui.clock_ms += @max(interval * 3, 200);
    ui.animate();
    try std.testing.expectEqual(@as(u64, 2), ui.fast_step);
    // A frame before the new deadline leaves the phase alone.
    ui.clock_ms += interval / 2 + 1;
    ui.animate();
    try std.testing.expectEqual(@as(u64, 2), ui.fast_step);
    // Ending the call silences the slot even though the composer stays busy.
    ui.display.finish(.{ .status = .success });
    ui.clock_ms += 400;
    ui.animate();
    try std.testing.expectEqual(@as(u64, 2), ui.fast_step);
}
test "committed record prefix is skipped by the draw scan" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    for (0..500) |_| {
        const index = try ui.add(.notice, "committed history row");
        ui.records.items[index].output = true;
    }
    _ = try ui.add(.notice, "live tail row");
    ui.dirty = true;
    ui.draw_record_visits = 0;
    try ui.draw();
    // Only the one live record enters the draw loop; the 500 released rows are
    // skipped by the advancing scan, not revisited every frame.
    try std.testing.expectEqual(@as(usize, 1), ui.draw_record_visits);
    testAcknowledgeFullFrame(&ui);
    ui.records.items[ui.records.items.len - 1].output = true;
    ui.dirty = true;
    ui.draw_record_visits = 0;
    try ui.draw();
    try std.testing.expectEqual(@as(usize, 0), ui.draw_record_visits);
}
test "removing a released record behind the scan restarts the live scan" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    for (0..3) |_| {
        const index = try ui.add(.notice, "released row");
        ui.records.items[index].output = true;
    }
    _ = try ui.add(.notice, "live row");
    ui.dirty = true;
    try ui.draw();
    try std.testing.expectEqual(@as(usize, 3), ui.live_start);
    testAcknowledgeFullFrame(&ui);
    ui.records.items[3].output = true;
    ui.dirty = true;
    ui.draw_record_visits = 0;
    try ui.draw();
    try std.testing.expectEqual(@as(usize, 4), ui.live_start);
    try std.testing.expectEqual(@as(usize, 0), ui.draw_record_visits);
    // The live scan has advanced past every released record. Removing one from
    // behind it shifts every index and must restart the scan instead of
    // skipping the new tail.
    ui.removeRecord(0);
    try std.testing.expectEqual(@as(usize, 0), ui.live_start);
}
test "command elapsed time uses source timestamps freezes results and resets per call" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    const host = bridge.host();
    const drain = struct {
        fn apply(target: *Ui) !void {
            while (target.bridge.pop()) |value| {
                var item = value;
                defer item.deinit();
                try target.event(item);
            }
        }
    }.apply;
    ui.clock_ms = 5000; // UI may consume both events long after execution.
    try host.emit_fn(host.context, .{ .tool_started = .{ .id = 1, .name = "bash", .started_ms = 1000 } }, &cancel);
    try drain(&ui);
    const running = try ui.pendingCommand(std.testing.allocator, 79);
    defer std.testing.allocator.free(running);
    try std.testing.expect(std.mem.endsWith(u8, running, "4.00s" ++ theme.reset));
    ui.clock_ms = 5500;
    const later = try ui.pendingCommand(std.testing.allocator, 79);
    defer std.testing.allocator.free(later);
    try std.testing.expect(std.mem.endsWith(u8, later, "4.50s" ++ theme.reset));
    ui.clock_ms = 61_000;
    const minute = try ui.pendingCommand(std.testing.allocator, 79);
    defer std.testing.allocator.free(minute);
    try std.testing.expect(std.mem.endsWith(u8, minute, "  1m00s" ++ theme.reset));
    try host.emit_fn(host.context, .{ .tool_result = .{ .id = 1, .name = "bash", .result = .{ .text = "done", .duration_ms = 420 } } }, &cancel);
    try drain(&ui);
    try std.testing.expectEqual(@as(?u64, 420), ui.records.items[0].duration_ms);
    try ui.records.items[0].layout(std.testing.allocator, 79);
    try std.testing.expect(std.mem.endsWith(u8, ui.records.items[0].lines[0], "  420ms" ++ theme.reset));
    ui.clock_ms = 8000;
    try ui.records.items[0].layout(std.testing.allocator, 60); // Resize cannot restart a completed timer.
    try std.testing.expect(std.mem.endsWith(u8, ui.records.items[0].lines[0], "  420ms" ++ theme.reset));
    // Start/result drained in the same UI tick retain the measured duration.
    try host.emit_fn(host.context, .{ .tool_started = .{ .id = 2, .name = "bash", .started_ms = 6100 } }, &cancel);
    try host.emit_fn(host.context, .{ .tool_result = .{ .id = 2, .name = "bash", .result = .{ .text = "failed", .is_error = true, .duration_ms = 230 } } }, &cancel);
    try drain(&ui);
    try std.testing.expectEqual(@as(?u64, 230), ui.records.items[1].duration_ms);
    try std.testing.expectEqual(presentation.Outcome.failed, ui.records.items[1].command_spans.items[0].outcome);
    try ui.records.items[1].layout(std.testing.allocator, 60);
    try std.testing.expect(std.mem.endsWith(u8, ui.records.items[1].lines[0], "  230ms" ++ theme.reset));
    // A denied/preparation-failed call did not execute: do not invent 0ms.
    try host.emit_fn(host.context, .{ .tool_result = .{ .id = 3, .name = "bash", .result = .{ .text = "not executed", .is_error = true } } }, &cancel);
    try drain(&ui);
    try std.testing.expect(ui.records.items[2].duration_ms == null);
    try ui.records.items[2].layout(std.testing.allocator, 60);
    try std.testing.expect(std.mem.find(u8, ui.records.items[2].lines[0], "0ms") == null);
}
test "cold completion summary survives baseline replacement exactly once without finishing a current task" {
    const a = std.testing.allocator;
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.busy = true;
    _ = try ui.editor.insert("draft");
    var entry = try session_client.ownEvent(a, 1, .{ .finished = .{ .archived_summary = true, .status = .paused, .files_edited = 2, .tool_calls = 9, .duration_ms = 121000 } });
    defer entry.deinit();
    entry.history_replay = true;
    entry.history_display_reset = true;
    for (0..2) |_| {
        ui.adoptReplayHistory(&entry);
        try ui.applyHistoryItem(&entry);
        try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
        const row = ui.records.items[0];
        try std.testing.expectEqualStrings("Paused", row.body.items);
        try std.testing.expectEqual(@as(?u64, 121000), row.notice_duration_ms);
        try std.testing.expectEqual(@as(?u32, 2), row.notice_files_edited);
        try std.testing.expectEqual(@as(u32, 9), row.notice_tool_calls);
        try std.testing.expect(ui.busy and ui.last_terminal == null);
        try std.testing.expectEqualStrings("draft", ui.editor.bytes.items);
    }
}

test "unknown file counts keep calls and duration while only live summaries show the clock" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var result: r.Terminal = .{ .status = .success, .duration_ms = 42, .tool_calls = 3, .files_edited = null };
    ui.queueTerminalNotice(result);
    result.archived_summary = true;
    try ui.applyEvent(.{ .finished = result }, false, true);
    try std.testing.expectEqual(@as(usize, 2), ui.records.items.len);
    for (ui.records.items, 0..) |*row, i| {
        try row.layout(ui.allocator, 80);
        try std.testing.expectEqual(@as(usize, 1), row.lines.len);
        if (i == 0) {
            try expectTimedSummary(row, "3 tool calls", "42ms");
        } else {
            try std.testing.expectEqualStrings(theme.muted ++ "3 tool calls · 42ms" ++ theme.reset, row.lines[0]);
        }
    }
}

test "user card covers prompt shell and slash input but not the saved commands label" {
    const Screen = @import("../tests/regular_screen.zig").Screen;
    const a = std.testing.allocator;
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.natural_flow = true;
    ui.size = .{ .columns = 44, .rows = 20 };
    ui.recordSlash(.settings);
    try ui.appendSavedCommands(&.{ .usage, .review_git });
    var item = try session_client.ownEvent(a, 1, .{ .user_committed = .{ .id = 1, .text = "ordinary input" } });
    defer item.deinit();
    item.history_replay = true;
    item.history_display_reset = true;
    ui.adoptReplayHistory(&item);
    try ui.applyHistoryItem(&item);
    try ui.applyEvent(.{ .user_committed = .{ .id = 2, .text = "!echo example" } }, false, true);
    try ui.draw();
    var screen: Screen = .{ .columns = ui.size.columns, .rows = ui.size.rows };
    var colors = screen;
    colors.track_user_background = true;
    try screen.replay(ui.frame);
    try colors.replay(ui.frame);
    const labels = [_][]const u8{ "/settings", "Saved commands:", "/usage", "/review git", "ordinary input", "!echo example" };
    var previous_y: usize = 0;
    for (labels, 0..) |label, i| {
        const y = for (0..screen.history_len + screen.rows) |y| {
            const row = if (y < screen.history_len) screen.history[y] else screen.grid[y - screen.history_len];
            if (std.mem.eql(u8, std.mem.trimEnd(u8, row[0..screen.columns], " "), label)) break y;
        } else return error.MissingInputRow;
        // Saved commands form one card. Separate cards share one blank row.
        if (i != 0) try std.testing.expectEqual(previous_y + @as(usize, if (i == 3) 1 else 2), y);
        previous_y = y;
        try std.testing.expectEqual(@as(usize, 1), screen.count(label));
        const cells = if (y < colors.history_len) colors.history[y] else colors.grid[y - colors.history_len];
        for (cells[0..screen.columns]) |cell| try std.testing.expectEqual(i != 1, cell == Screen.user_cell);
    }
}

test "user card background spans live and replayed canonical cells without coloring other rows" {
    const Screen = @import("../tests/regular_screen.zig").Screen;
    const a = std.testing.allocator;
    const digits = "0123456789012345678901234567890123456789";
    const value = "first\n\n" ++ digits ++ "\nlast";
    for ([_]bool{ false, true }) |restored| for ([_]usize{ 19, 32 }) |columns| {
        var cancel = p.Cancellation{};
        var bridge = bridge_module.Bridge.init(a, std.testing.io, &cancel);
        defer bridge.deinit();
        var ui = fixtureUi(&bridge, &cancel);
        defer ui.deinit();
        ui.natural_flow = true;
        const event: r.Event = .{ .user_committed = .{ .id = 9, .text = value } };
        if (restored) {
            var item = try session_client.ownEvent(a, 1, event);
            defer item.deinit();
            item.history_replay = true;
            item.history_display_reset = true;
            ui.adoptReplayHistory(&item);
            try ui.applyHistoryItem(&item);
        } else try ui.applyEvent(event, false, true);
        _ = try ui.add(.assistant, "answer");
        _ = try ui.add(.tool, "tool result");
        _ = try ui.editor.insert("draft");
        // Reflow the still-unwritten card at the new physical width.
        try ui.draw();
        ui.resize(.{ .columns = columns, .rows = 12 });
        try ui.draw();
        var glyphs: Screen = .{ .columns = columns, .rows = 12, .row = 11 };
        var colors: Screen = glyphs;
        colors.track_user_background = true;
        var no_bce = colors;
        no_bce.bce = false;
        try no_bce.replay(ui.frame);
        try glyphs.replay(ui.frame);
        try colors.replay(ui.frame);
        testAcknowledgeFullFrame(&ui);
        try std.testing.expect(glyphs.visible("answer") and glyphs.visible("tool result") and glyphs.visible("draft"));
        const first = for (0..glyphs.history_len + glyphs.rows) |i| {
            const row = if (i < glyphs.history_len) glyphs.history[i] else glyphs.grid[i - glyphs.history_len];
            if (std.mem.startsWith(u8, &row, "first")) break i;
        } else return error.MissingUserCard;
        const short = if (first < no_bce.history_len) no_bce.history[first] else no_bce.grid[first - no_bce.history_len];
        for (short[0..columns], 0..) |cell, x| try std.testing.expectEqual(x < "first".len, cell == Screen.user_cell);
        const count = 3 + (std.math.divCeil(usize, digits.len, columns - 1) catch unreachable);
        for (0..colors.history_len + colors.rows) |i| {
            const row = if (i < colors.history_len) colors.history[i] else colors.grid[i - colors.history_len];
            for (row[0..columns]) |cell| try std.testing.expectEqual(i >= first and i < first + count, cell == Screen.user_cell);
        }
        try std.testing.expect(!colors.user_background);

        // A loan is already a complete ACKed wire row, including its erase.
        // Rendering it inside the live tail must not erase it a second time.
        const wire = for (ui.menu_history.?.above) |row| {
            if (std.mem.indexOf(u8, row, "last") != null) break row;
        } else return error.MissingUserLoan;
        var out = Io.Writer.Allocating.init(a);
        defer out.deinit();
        var marks: std.ArrayList(Ui.NativeRow) = .empty;
        _ = try ui.drawTailBody(&out.writer, .{ .a = a, .physical = &marks, .active_marks = &.{}, .transcript_rows = 0, .body_rows = 2, .content_body_rows = 2, .secret_lines = .{ .lines = &.{}, .total_lines = 0, .truncated = false }, .show_thinking = false, .thinking_lines = &.{}, .borrowed_count = 1, .lines = &.{ wire, "next" } });
        try colors.replay("\r");
        try colors.replay(out.written());
        for (colors.grid[colors.row - 1][0..columns]) |cell| try std.testing.expectEqual(Screen.user_cell, cell);
        for (colors.grid[colors.row][0..columns]) |cell| try std.testing.expect(cell != Screen.user_cell);
    };
}

// The sink accepts exactly the indicated bytes; only the last write of an
// entire frame can ACK. A height increase here keeps the old rows/cursor; no
// terminal-width reflow or physical terminal is assumed.
fn checkAbandonedRestore(cut: enum { before_caption, inside_caption, caption, after_caption, baseline_after_caption, before_user, inside_user, after_user }, check_color: bool) !void {
    const Screen = @import("../tests/regular_screen.zig").Screen;
    const a = std.testing.allocator;
    var fake = FakeRemote{};
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(a, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = remoteUi(&fake, &bridge, &cancel);
    defer ui.deinit();
    ui.natural_flow = true;
    ui.size = .{ .columns = 56, .rows = 8 };
    const target: session_client.ResumeTarget = .{ .id = "0123456789abcdef0123456789abcdef".*, .title = .fromText("A long title that wraps across rows in the terminal example") };
    fake.snapshot.session_id = target.id;
    fake.snapshot.control_epoch += 1;
    var outcome: session_client.Outcome = .{ .switched = true, .restored = true, .notice = try target.boundary(a) };
    defer outcome.deinit(a);
    ui.acceptManage(&outcome, true);
    var item = try session_client.ownEvent(a, fake.snapshot.control_epoch, .{ .user_committed = .{ .id = 9, .text = "CARD-body" } });
    defer item.deinit();
    item.history_replay = true;
    item.history_display_reset = true;
    if (cut != .baseline_after_caption) {
        ui.adoptReplayHistory(&item);
        try ui.applyHistoryItem(&item);
    }
    try ui.draw();
    const caption = std.mem.indexOf(u8, ui.frame, "Resumed:").?;
    const last = "example";
    const end = std.mem.indexOf(u8, ui.frame, last).? + last.len;
    const user = std.mem.indexOf(u8, ui.frame, "CARD-body");
    const stop = switch (cut) {
        .before_caption => caption,
        .inside_caption => end - 1,
        .caption => end,
        .after_caption, .baseline_after_caption => end + std.mem.indexOf(u8, ui.frame[end..], "\r\n").? + 2,
        .before_user => user.?,
        .inside_user => user.? + 2,
        .after_user => user.? + std.mem.indexOf(u8, ui.frame[user.?..], "\r\n").? + 2,
    };
    var glyphs: Screen = .{ .columns = ui.size.columns, .rows = ui.size.rows, .row = 7 };
    var colors = glyphs;
    colors.track_user_background = true;
    const prior = "old scrollback\r\nprotected shell";
    try glyphs.replay(prior);
    try colors.replay(prior);
    try glyphs.replay(ui.frame[0..stop]);
    try colors.replay(ui.frame[0..stop]);
    ui.didWriteFrame(stop);
    if (cut == .baseline_after_caption) {
        ui.adoptReplayHistory(&item); // A late canonical baseline abandons this partial frame first.
        try ui.applyHistoryItem(&item);
    }
    ui.resize(.{ .columns = ui.size.columns, .rows = 9 });
    try std.testing.expect(!ui.records.items[0].output and !ui.records.items[1].output);
    try std.testing.expect(!ui.tail_relative and !ui.frame_fresh and ui.delivery_acked == 0);
    glyphs.rows = 9;
    colors.rows = 9;
    try glyphs.replay(ui.resize_rescue);
    try colors.replay(ui.resize_rescue);
    ui.resize_rescue = "";
    try ui.draw();
    try glyphs.replay(ui.frame);
    try colors.replay(ui.frame);
    ui.didWriteFrame(ui.frame.len);
    for ([_][]const u8{ "old scrollback", "protected shell" }, 7..) |expected, i| {
        const line = if (i < glyphs.history_len) glyphs.history[i] else glyphs.grid[i - glyphs.history_len];
        try std.testing.expectEqualStrings(expected, std.mem.trimEnd(u8, &line, " "));
        try std.testing.expectEqual(@as(usize, 1), glyphs.count(expected));
    }
    try std.testing.expect(glyphs.history_len > 1 and ui.records.items[1].output);
    if (check_color) {
        // No fully colored blank or partial-text card. Erasures and scrollback
        // colors are interpreted separately from the actual printed glyphs.
        for (0..glyphs.history_len + glyphs.rows) |i| {
            const line = if (i < glyphs.history_len) glyphs.history[i] else glyphs.grid[i - glyphs.history_len];
            const paint = if (i < colors.history_len) colors.history[i] else colors.grid[i - colors.history_len];
            try std.testing.expectEqual(std.mem.startsWith(u8, &line, "CARD-body"), std.mem.allEqual(u8, paint[0..colors.columns], Screen.user_cell));
        }
        try std.testing.expectEqual(@as(usize, if (cut == .after_user) 2 else 1), glyphs.count("CARD-body"));
    } else {
        // Incomplete old text is terminal-owned: retry the caption rather than
        // swallowing the missing suffix. Never duplicate a complete caption.
        try std.testing.expectEqual(@as(usize, 1), glyphs.count(last));
        try std.testing.expectEqual(@as(usize, if (cut == .inside_caption) 2 else 1), glyphs.count("Resumed:"));
    }
}

test "Todo panel tracks active item across five rows, collapses on a short screen and expires once" {
    const plans = @import("../core/todo.zig");
    var list = try plans.List.from(&.{
        .{ .content = "first", .status = .completed },
        .{ .content = "second", .status = .completed },
        .{ .content = "third", .status = .completed },
        .{ .content = "fourth", .status = .completed },
        .{ .content = "fifth", .status = .completed },
        .{ .content = "检查光标", .status = .in_progress },
        .{ .content = "last", .status = .pending },
    });
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.connection.display.chinese = true;
    try std.testing.expect(ui.todo_panel.observe(&list, 0, true));
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "Todo 5/7") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "/todo") == null);
    try std.testing.expect(std.mem.indexOf(u8, ui.frame, "✓ second") == null);
    try std.testing.expect(std.mem.indexOf(u8, ui.frame, "✓ third") != null);
    try std.testing.expect(std.mem.indexOf(u8, ui.frame, theme.reset ++ theme.prompt_marker ++ "•" ++ theme.strong ++ theme.brand ++ " 检查光标") != null);
    try std.testing.expect(std.mem.indexOf(u8, ui.frame, theme.reset ++ "◦ last") != null);
    testAcknowledgeFullFrame(&ui);
    const heading = try ui.todo_panel.line(ui.allocator, 0);
    defer ui.allocator.free(heading.text);
    try std.testing.expectEqualStrings("Todo 5/7", heading.text);
    ui.size = .{ .rows = 8, .columns = 16 };
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "Todo 5/7") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "检查光标") == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "✓ third") == null);
    testAcknowledgeFullFrame(&ui);
    list.rows[5].status = .completed;
    list.rows[6].status = .completed;
    try std.testing.expect(ui.todo_panel.observe(&list, 1, true));
    const complete = try ui.todo_panel.line(ui.allocator, 0);
    defer ui.allocator.free(complete.text);
    try std.testing.expectEqualStrings("Todo 7/7", complete.text);
    try std.testing.expectEqualStrings(theme.success, complete.color);
    try std.testing.expect(!ui.todo_panel.observe(&list, 2000, false));
    try std.testing.expectEqual(@as(usize, 1), ui.todo_panel.desired());
    try std.testing.expect(ui.todo_panel.observe(&list, 2001, false));
    try std.testing.expectEqual(@as(usize, 0), ui.todo_panel.desired());
    try std.testing.expect(!ui.todo_panel.observe(&list, 5000, false));
}
