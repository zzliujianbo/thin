test "background indicators track running jobs, not foreground activity or a single terminal notice" {
    const Fixture = struct {
        count: usize = 1,
        fn current(raw: *anyopaque) Connection.State {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return .{ .runtime = null, .available = true, .model = "fixture", .base_url = "", .background = .{ .active_count = self.count } };
        }
    };
    var fixture: Fixture = .{};
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.connection.context = &fixture;
    ui.connection.current_fn = Fixture.current;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    ui.clock_ms = 80;
    ui.dirty = false;
    ui.animate();
    try std.testing.expect(!ui.dirty);
    const job: background_status.Job = .{ .id = .from("id"), .command = .from("sleep"), .started_ms = 0 };
    const first_window: BackgroundWindow = .{ .jobs = &.{job}, .total = Fixture.current(&fixture).background.active_count };
    try std.testing.expectEqual(@as(usize, 2), first_window.desired());
    try std.testing.expectEqualStrings("Background · 1 active", (try first_window.line(ui.clock_ms, ui.size.columns, arena.allocator(), 0, first_window.desired())).text);
    const first = try first_window.line(ui.clock_ms, ui.size.columns, arena.allocator(), 1, first_window.desired());
    try std.testing.expect(std.mem.startsWith(u8, first.text, "  sleep  ") and std.mem.endsWith(u8, first.text, "0s"));
    try std.testing.expectEqual(ui.size.columns - 1, text.width(first.text));
    try std.testing.expect(first.next_change_ms == 920);
    fixture.count = 3;
    try ui.appendBackgroundCompletion(.{ .id = background_status.Id.from("old-job"), .command = background_status.Command.from("sleep"), .result = .canceled, .duration_ms = 60 });
    ui.clock_ms = 160;
    const multiple: BackgroundWindow = .{ .jobs = &.{job}, .total = Fixture.current(&fixture).background.active_count };
    try std.testing.expectEqualStrings("Background · 3 active", (try multiple.line(ui.clock_ms, ui.size.columns, arena.allocator(), 0, 3)).text);
    try std.testing.expectEqualStrings(first.text, (try multiple.line(ui.clock_ms, ui.size.columns, arena.allocator(), 1, 3)).text);
    const more = try multiple.line(ui.clock_ms, ui.size.columns, arena.allocator(), 2, 3);
    try std.testing.expectEqualStrings("  +2 more · /jobs", more.text);
    try std.testing.expect(more.next_change_ms == null);
    const collapsed = try multiple.line(ui.clock_ms, ui.size.columns, arena.allocator(), 0, 1);
    try std.testing.expect(collapsed.next_change_ms == null);
    fixture.count = 0;
    const none: BackgroundWindow = .{ .jobs = &.{}, .total = Fixture.current(&fixture).background.active_count };
    try std.testing.expectEqual(@as(usize, 0), none.desired());
    ui.secret_mode = true;
}

test "background status uses space for the command and elapsed time, never the job ID" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const command = "java -jar report.jar --input daily-data --format parquet";
    const job: background_status.Job = .{ .id = .from("0123456789abcdef0123456789abcdef-7"), .command = .from(command), .started_ms = 500 };
    ui.size.columns = 80;
    ui.clock_ms = 134500;
    const line = try jobs_panel.backgroundJobLine(ui.clock_ms, ui.size.columns, arena.allocator(), job);
    try std.testing.expect(std.mem.startsWith(u8, line.text, "  " ++ command ++ "  ") and std.mem.endsWith(u8, line.text, "2m14s"));
    try std.testing.expectEqual(79, text.width(line.text));
    try std.testing.expect(line.next_change_ms == 1000 and std.mem.indexOf(u8, line.text, job.id.slice()) == null);
    // Two prefix cells, twelve for the command, seven for the timer and
    // one reserved terminal column.
    const fitting = try jobs_panel.backgroundJobLine(ui.clock_ms, 22, arena.allocator(), job);
    try std.testing.expect(fitting.next_change_ms != null and std.mem.endsWith(u8, fitting.text, "  2m14s"));
    ui.size.columns = 21;
    const narrow = try jobs_panel.backgroundJobLine(ui.clock_ms, ui.size.columns, arena.allocator(), job);
    try std.testing.expect(std.mem.indexOf(u8, narrow.text, "java") != null and text.width(narrow.text) < ui.size.columns);
    try std.testing.expect(narrow.next_change_ms == null);
}

test "background outcomes keep a distinct one-line caption even without color" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    for ([_]struct { background_status.Result, ?background_status.Failure, NoticeLevel, []const u8 }{
        .{ .success, null, .success, "  ✓ done" },
        .{ .canceled, null, .plain, "  –" },
        .{ .failed, .timeout, .failure, "  ✗ (timeout)" },
        .{ .canceled, .cleanup, .failure, "  ✗ (cleanup)" },
    }) |case| {
        try ui.appendBackgroundCompletion(.{ .id = background_status.Id.from("job"), .command = background_status.Command.from("[command hidden]"), .result = case[0], .failure = case[1], .duration_ms = 100 });
        const row = ui.records.items[ui.records.items.len - 1];
        try std.testing.expect(row.single_row and row.notice_level == case[2]);
        var buf: [128]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "{s} Job · 100ms", .{case[3]}), row.body.items);
    }
}

test "background stops share a heading below the live tools and above Todo" {
    var fake: FakeRemote = .{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.natural_flow = true;
    ui.busy = true;
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    const list = try @import("../core/todo.zig").List.from(&.{.{ .content = "check results", .status = .in_progress }});
    _ = ui.todo_panel.observe(&list, 0, true);
    _ = try ui.add(.user, "stop the services");
    try ui.applyEvent(.{ .assistant_committed = &.{
        .{ .text = "Stopping the services." },
        .{ .tool_call = .{ .id = "stop", .name = "background", .arguments = "{}" } },
    } }, false, true);
    try ui.applyEvent(.{ .tool_started = .{ .id = 1, .name = "background" } }, false, true);
    // A service may exit before or after the stop call reports success.
    for ([_][]const u8{ "service-one", "service-two" }, 1..) |name, seq| {
        try ui.applyEvent(.{ .background_completed = .{ .id = .from(name), .command = .from(name), .result = .canceled, .duration_ms = 1200 } }, false, true);
        ui.admitDelivery(9, seq);
        try replayToolFrame(&ui, &screen);
        try std.testing.expectEqual(seq, fake.ack_sequence);
        if (seq == 1) {
            const number = ui.active_tool.?.tool_number;
            ui.clearActiveTool();
            try ui.toolCompleted(number, .{ .kind = .background, .label = "stop server" }, .{ .text = "" }, false);
        }
    }
    try ui.applyEvent(.{ .text = " \n" }, false, true);
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(screen.visible("Stopping the services.") and screen.visible("#01 "));
    try ui.applyEvent(.{ .assistant_committed = &.{
        .{ .text = " \n" },
        .{ .tool_call = .{ .id = "verify", .name = "bash", .arguments = "{\"command\":\"pwd\"}" } },
    } }, false, true);
    try ui.applyEvent(.{ .tool_started = .{ .id = 2, .name = "bash" } }, false, true);
    try replayToolFrame(&ui, &screen);
    try replayToolFrame(&ui, &screen);
    try expectAdjacentRows(&screen, "Stopping the services.", "#01 ");
    try expectAdjacentRows(&screen, "stop server", "#02 ");
    try expectAdjacentRows(&screen, "stop server", "bash");
    try expectBlankBetween(&screen, "bash", "Background");
    try expectAdjacentRows(&screen, "Background", "service-one");
    try expectAdjacentRows(&screen, "service-one", "service-two");
    try expectBlankBetween(&screen, "service-two", "Todo");
    try std.testing.expectEqual(1, screen.count("Background"));
    ui.clearActiveTool();
    try ui.applyEvent(.{ .finished = .{ .status = .success } }, false, true);
    ui.busy = false;
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(1, screen.count("Background"));
    try std.testing.expectEqual(1, screen.count("service-one"));
    try std.testing.expectEqual(1, screen.count("service-two"));
    try expectAdjacentRows(&screen, "service-one", "service-two");
    try std.testing.expect(!screen.visible("stop server"));
    try std.testing.expect(!screen.visible("Stopping the services."));
}

test "streaming a new report keeps background exits below the next tool" {
    var fake: FakeRemote = .{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.natural_flow = true;
    ui.busy = true;
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try ui.toolCompleted(null, .{ .kind = .background, .label = "stop server" }, .{ .text = "" }, false);
    try ui.applyEvent(.{ .background_completed = .{ .id = .from("first"), .command = .from("service-one"), .result = .canceled, .duration_ms = 20 } }, false, true);
    ui.admitDelivery(9, 1);
    try replayToolFrame(&ui, &screen);
    try ui.applyEvent(.{ .text = "Checking results." }, false, true);
    try replayToolFrame(&ui, &screen);
    try ui.applyEvent(.{ .background_completed = .{ .id = .from("second"), .command = .from("service-two"), .result = .success, .duration_ms = 40 } }, false, true);
    ui.admitDelivery(9, 2);
    try replayToolFrame(&ui, &screen);
    try ui.applyEvent(.{ .assistant_committed = &.{
        .{ .text = "Checking results." },
        .{ .tool_call = .{ .id = "verify", .name = "bash", .arguments = "{\"command\":\"pwd\"}" } },
    } }, false, true);
    try ui.applyEvent(.{ .tool_started = .{ .id = 2, .name = "bash" } }, false, true);
    try replayToolFrame(&ui, &screen);
    try expectAdjacentRows(&screen, "Checking results.", "#02 ");
    try expectBlankBetween(&screen, "bash", "Background");
    try expectAdjacentRows(&screen, "Background", "service-one");
    try expectAdjacentRows(&screen, "service-one", "service-two");
    try std.testing.expectEqual(2, fake.ack_sequence);
    ui.clearActiveTool();
    try ui.applyEvent(.{ .finished = .{ .status = .success } }, false, true);
    ui.busy = false;
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(1, screen.count("Background"));
    try std.testing.expectEqual(1, screen.count("service-one"));
    try std.testing.expectEqual(1, screen.count("service-two"));
}

test "short tool window acknowledges only displayed job exits and releases every receipt once" {
    var fake: FakeRemote = .{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.natural_flow = true;
    ui.busy = true;
    ui.size = .{ .columns = 48, .rows = 7 };
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .columns = 48, .rows = 7 };
    try ui.applyEvent(.{ .tool_started = .{ .id = 1, .name = "bash" } }, false, true);
    const names = [_][]const u8{ "job-A", "job-B", "job-C", "job-D", "job-E" };
    for (names, 1..) |name, seq| {
        try ui.applyEvent(.{ .background_completed = .{ .id = .from(name), .command = .from(name), .result = .success, .duration_ms = 20 } }, false, true);
        ui.admitDelivery(9, seq);
    }
    for (names, 1..) |name, seq| {
        try replayToolFrame(&ui, &screen);
        try std.testing.expect(screen.visible("bash") and screen.visible(name));
        try std.testing.expectEqual(seq, fake.ack_sequence);
    }
    ui.clearActiveTool();
    ui.busy = false;
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(1, screen.count("Background"));
    for (names) |name| try std.testing.expectEqual(1, screen.count(name));
}

test "background completion preview proves only its visible row before canonical release" {
    var fake: FakeRemote = .{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.size = .{ .columns = 48, .rows = 10 };
    const paragraph: [960]u8 = @splat('x');
    try ui.appendDraft(.assistant, &paragraph);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    const body = ui.draft.?;
    try std.testing.expect(ui.records.items[body].stream_written > 0);
    for ([_][]const u8{ "job-one", "job-two" }, 1..) |id, seq| {
        try ui.applyEvent(.{ .background_completed = .{ .id = background_status.Id.from("opaque-id"), .command = background_status.Command.from(id), .result = .success, .duration_ms = 1 } }, false, true);
        ui.admitDelivery(9, seq);
        try std.testing.expectEqual(ui.records.items[body + seq].id, ui.delivery_fences.items[seq - 1].record_id);
    }
    ui.secret_mode = true;
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    ui.secret_mode = false;
    try std.testing.expectEqual(@as(u64, 0), fake.ack_sequence);
    for ([_][]const u8{ "job-one", "job-two" }, 1..) |id, seq| {
        try ui.draw();
        try std.testing.expect(std.mem.find(u8, ui.frame, id) != null);
        ui.frame_offset = ui.frame.len - 1;
        ui.finishFrame();
        try std.testing.expectEqual(@as(u64, seq - 1), fake.ack_sequence);
        testAcknowledgeFullFrame(&ui);
        try std.testing.expectEqual(@as(u64, seq), fake.ack_sequence);
        try std.testing.expect(!ui.records.items[body + seq].output);
    }
    try ui.replaceCommitted(&.{.{ .text = &paragraph }}, false, true);
    try ui.applyEvent(.{ .finished = .{ .status = .success } }, false, true);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    for (ui.records.items[body..]) |record| try std.testing.expect(record.output);
}

test "background completion is admitted before exact-id retirement" {
    const Fixture = struct {
        fn current(_: *anyopaque) Connection.State {
            return .{ .runtime = null, .available = true, .model = "fixture", .base_url = "" };
        }
        pending: ?background_status.Terminal = .{ .id = background_status.Id.from("job"), .command = background_status.Command.from("中文😀"), .result = .failed, .duration_ms = 1234, .exit_code = 7, .failure = .exit },
        takes: usize = 0,
        fn peek(raw: *anyopaque) ?background_status.Terminal {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return self.pending;
        }
        fn take(raw: *anyopaque, id: background_status.Id) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.pending) |*terminal| {
                if (std.mem.eql(u8, terminal.id.slice(), id.slice())) {
                    self.pending = null;
                    self.takes += 1;
                }
            }
        }
    };
    var fixture: Fixture = .{};
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.connection.context = &fixture;
    ui.connection.current_fn = Fixture.current;
    ui.connection.peek_background_fn = Fixture.peek;
    ui.connection.take_background_fn = Fixture.take;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    ui.allocator = failing.allocator();
    ui.pollBackgroundCompletion();
    ui.allocator = std.testing.allocator;
    try std.testing.expectEqual(@as(usize, 0), fixture.takes);
    try std.testing.expectEqualStrings("job", fixture.pending.?.id.slice());
    try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);
    ui.pollBackgroundCompletion();
    ui.pollBackgroundCompletion();
    try std.testing.expectEqual(@as(usize, 1), fixture.takes);
    try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
    const row = ui.records.items[0];
    try std.testing.expect(row.single_row);
    try std.testing.expectEqual(NoticeLevel.failure, row.notice_level);
    try std.testing.expect(std.mem.indexOf(u8, row.body.items, "✗ (exit 7) 中文😀") != null);
    try std.testing.expect(std.mem.indexOf(u8, row.body.items, "1.23s") != null);
    ui.size = .{ .columns = 24, .rows = 12 };
    try ui.draw();
    try std.testing.expectEqual(@as(usize, 1), ui.records.items[0].lines.len);
    try std.testing.expectEqual(@as(usize, 23), ui.records.items[0].columns);
    try std.testing.expect(@import("text.zig").styledWidth(ui.records.items[0].lines[0]) <= 23);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expect(ui.records.items[0].output);
    ui.resize(.{ .columns = 12, .rows = 12 });
    ui.clock_ms = 80;
    ui.animate();
    try std.testing.expect(ui.resize_waiting and !ui.drawReady() and ui.frame.len == 0);
    fixture.pending = .{ .id = background_status.Id.from("other"), .command = background_status.Command.from("另一个😀长任务名称"), .result = .canceled, .duration_ms = 9 };
    ui.pollBackgroundCompletion();
    try std.testing.expectEqual(@as(usize, 2), fixture.takes);
    try std.testing.expectEqual(NoticeLevel.plain, ui.records.items[1].notice_level);
    try ui.draw();
    const second = &ui.records.items[1];
    try std.testing.expect(second.single_row);
    try std.testing.expectEqual(@as(usize, 1), second.lines.len);
    try std.testing.expectEqual(@as(usize, 11), second.columns);
    try std.testing.expect(@import("text.zig").styledWidth(second.lines[0]) <= 11);
    try std.testing.expect(std.unicode.utf8ValidateSlice(second.lines[0]));
    testAcknowledgeFullFrame(&ui);

    ui.busy = true;
    ui.setNotice(.quiet, "Running");
    try ui.appendDraft(.assistant, "before ");
    const draft = ui.draft.?;
    fixture.pending = .{ .id = background_status.Id.from("mid"), .command = background_status.Command.from("true"), .result = .success, .duration_ms = 1 };
    ui.pollBackgroundCompletion();
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(usize, 3), fixture.takes);
    // A receipt is visible immediately, but cannot enter scrollback until
    // the preceding draft resolves into a final answer or a tool report.
    try std.testing.expect(ui.records.items[draft + 1].delivery_complete);
    try std.testing.expect(!ui.records.items[draft + 1].output);
    try ui.appendDraft(.assistant, "after");
    try std.testing.expect(ui.busy and ui.draft.? == draft);
    try std.testing.expectEqualStrings("Running", ui.notice.text);
    try std.testing.expectEqualStrings("before after", ui.records.items[draft].body.items);
    try ui.replaceCommitted(&.{.{ .text = "before after" }}, false, true);
    try ui.applyEvent(.{ .finished = .{ .status = .success } }, false, true);
    ui.busy = false;
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try std.testing.expect(ui.records.items[draft].output and ui.records.items[draft + 1].output);
}
test "idle background timer wakes only at visible changes and preserves the queue and title" {
    const Fixture = struct {
        fn current(raw: *anyopaque) Connection.State {
            var state = FixtureConnection.configuredCurrent(raw);
            state.project_dir = "/work/project";
            state.background = .{ .active_count = 1, .preview = &.{.{ .id = .from("clock"), .command = .from("sleep"), .started_ms = 0 }} };
            return state;
        }
    };
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.connection.current_fn = Fixture.current;
    _ = try ui.inbox.enqueue(std.testing.allocator, .follow_up, "queued input");
    try std.testing.expect(!ui.busy);
    ui.clock_ms = 0;
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "\x1b]2;project\x07") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, theme.muted ++ "  sleep  ") != null);
    try std.testing.expect(ui.activityClockWaitMs() == null);
    testAcknowledgeFullFrame(&ui);
    for ([_]u64{ 1000, 2000 }) |now| {
        ui.dirty = false;
        const wait: u64 = theme.panel_interval_ms;
        try std.testing.expectEqual(wait, ui.activityClockWaitMs().?);
        ui.clock_ms += wait - 1;
        ui.animate();
        try std.testing.expect(!ui.dirty);
        try std.testing.expectEqual(@as(u16, 1), ui.nextWaitMs(false));
        ui.clock_ms = now;
        ui.animate();
        try std.testing.expect(ui.dirty and !ui.workingOnTask());
        try ui.draw();
        const expected = try std.fmt.allocPrint(ui.allocator, "  sleep{s}{d}s", .{ @as([70]u8, @splat(' ')), now / 1000 });
        defer ui.allocator.free(expected);
        try std.testing.expect(std.mem.find(u8, ui.frame, expected) != null);
        try std.testing.expect(ui.frame_sparse and std.mem.find(u8, ui.frame, "queued input") == null);
        try std.testing.expect(std.mem.find(u8, ui.frame, "\x1b]2;") == null);
        testAcknowledgeFullFrame(&ui);
    }
    ui.size.columns = 10;
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try std.testing.expect(ui.activityClockWaitMs() == null);
    ui.size.columns = 80;
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(theme.panel_interval_ms, ui.activityClockWaitMs().?);
    ui.secret_mode = true;
    ui.dirty = false;
    ui.clock_ms += 1000;
    ui.animate();
    try std.testing.expect(!ui.dirty);
    ui.secret_mode = false;
    ui.settings_open = true;
    ui.clock_ms += 1000;
    ui.animate();
    try std.testing.expect(!ui.dirty);
    ui.settings_open = false;
    ui.connection.current_fn = FixtureConnection.configuredCurrent;
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try std.testing.expect(ui.activityClockWaitMs() == null);
    ui.resize_waiting = true;
    ui.clock_ms += 1000;
    ui.dirty = true;
    ui.animate();
    try std.testing.expect(ui.dirty);
}

test "background heading animates alone between clock ticks and stops with the last job" {
    var fake: FakeRemote = .{};
    fake.snapshot.background = .{ .active_count = 1, .latest = .{ .id = .from("job"), .command = .from("worker"), .started_ms = 0 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.connection.current_fn = footerJobsCurrent;
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try ui.feedInput("draft");
    for ([_]u64{ 0, 500, 900 }) |now| {
        ui.clock_ms = now;
        try ui.draw();
        try screen.replay(ui.frame);
        try std.testing.expect(screen.visible("Background ~ 1 active") and screen.visible("  worker") and screen.visible("draft"));
        if (now != 0) {
            try std.testing.expect(ui.frame_sparse);
            try std.testing.expect(std.mem.find(u8, ui.frame, "worker") == null and std.mem.find(u8, ui.frame, "draft") == null);
            try std.testing.expect(std.mem.find(u8, ui.frame, theme.panel_band[0]) != null);
        }
        const active = try std.mem.concat(ui.allocator, u8, &.{ theme.activeTone(theme.panelPhase(now, 0)), "active" });
        defer ui.allocator.free(active);
        try std.testing.expect(std.mem.find(u8, ui.frame, active) != null);
        testAcknowledgeFullFrame(&ui);
    }
    try std.testing.expectEqual(theme.panelPhase(0, 0), theme.panelPhase(3000, 0));
    try std.testing.expect(theme.headingWaitMs(2100) > theme.panel_interval_ms);
    fake.snapshot.background = .{};
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try std.testing.expect(ui.activityClockWaitMs() == null);
}

test "light background jobs share the earliest visible second and only repaint changed rows" {
    const jobs = [_]background_status.Job{
        .{ .id = .from("one"), .command = .from("alpha"), .started_ms = 0 },
        .{ .id = .from("two"), .command = .from("beta"), .started_ms = 180 },
        .{ .id = .from("three"), .command = .from("gamma"), .started_ms = 400 },
    };
    var fake: FakeRemote = .{};
    fake.snapshot.background = .{ .active_count = jobs.len, .preview = &jobs };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.connection.current_fn = footerJobsCurrent;
    ui.connection.color_mode = .light;
    ui.clock_ms = 480;
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "  alpha  ") != null);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(20, ui.activityClockWaitMs().?);
    ui.clock_ms += 520;
    try ui.draw();
    try std.testing.expectEqual(theme.panel_interval_ms, ui.activity_wait_ms.?);
    try std.testing.expect(std.mem.find(u8, ui.frame, "alpha") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "beta") == null and std.mem.find(u8, ui.frame, "gamma") == null);
    testAcknowledgeFullFrame(&ui);
}

test "a steering answer sent with a tool call appears between the question and tool row" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.busy = true;
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try ui.toolCompleted(null, .{ .kind = .read, .label = "first.txt" }, .{ .text = "" }, false);
    try ui.applyEvent(.{ .user_committed = .{ .id = 2, .text = "Should we cache this?" } }, false, true);
    const answer = "Yes, caching avoids repeat requests.";
    try ui.applyEvent(.{ .text = answer }, false, true);
    try ui.applyEvent(.{ .assistant_committed = &.{
        .{ .text = answer },
        .{ .tool_call = .{ .id = "next", .name = "read_file", .arguments = "{}" } },
    } }, false, true);
    try ui.toolCompleted(null, .{ .kind = .read, .label = "cache.txt" }, .{ .text = "" }, false);
    try replayAnswerFrame(&ui, &screen, null);
    try expectBlankBetween(&screen, "Should we cache this?", answer);
    try expectAdjacentRows(&screen, answer, "cache.txt");
    try std.testing.expectEqual(@as(usize, 1), screen.count(answer));
}

test "notice body OOM publishes no partial record and preserves foreground notice" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.setNotice(.warning, "foreground marker");
    const seed = "seed notice";
    try ui.appendNotice(.plain, seed);
    try ui.reserveRecord(); // Warm both containers for the next publication.
    const before = ui.records.items.len;
    const seed_id = ui.records.items[0].id;
    const next_id = ui.next_record_id;
    const foreground = ui.notice.text;
    {
        const allocator = ui.allocator;
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
        ui.allocator = failing.allocator();
        defer ui.allocator = allocator;
        try std.testing.expectError(error.OutOfMemory, ui.appendNotice(.warning, "new warning"));
    }
    try std.testing.expectEqual(before, ui.records.items.len);
    try std.testing.expectEqual(before, ui.record_index.count());
    try std.testing.expectEqual(next_id, ui.next_record_id);
    try std.testing.expectEqual(seed_id, ui.records.items[0].id);
    try std.testing.expectEqual(@as(usize, 0), ui.record_index.get(seed_id).?);
    try std.testing.expectEqual(Kind.notice, ui.records.items[0].kind);
    try std.testing.expectEqual(NoticeLevel.plain, ui.records.items[0].notice_level);
    try std.testing.expectEqualStrings(seed, ui.records.items[0].body.items);
    try std.testing.expectEqualStrings(foreground, ui.notice.text);
    try ui.appendNotice(.warning, "new warning");
    try std.testing.expectEqual(before + 1, ui.records.items.len);
    try std.testing.expectEqual(NoticeLevel.warning, ui.records.items[before].notice_level);
    try std.testing.expectEqualStrings("new warning", ui.records.items[before].body.items);
    try std.testing.expectEqualStrings(foreground, ui.notice.text);
}
test "complete publishes a failed terminal once and keeps it out of the footer" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    ui.prompt = try std.testing.allocator.dupe(u8, "fixture");
    ui.job = .{ .runtime = undefined, .cancel = &cancel, .prompt = ui.prompt.? };
    ui.busy = true;
    ui.job.terminal = .{ .status = .failed, .detail = error.ModelRequestFailed };
    ui.job.terminal.?.setFailureText("ConnectionRefused");
    ui.job.done.store(true, .release);
    try ui.complete();
    try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
    try std.testing.expectEqual(NoticeLevel.failure, ui.records.items[0].notice_level);
    try std.testing.expectEqualStrings("Failed", ui.notice.text);
    try std.testing.expect(std.mem.startsWith(u8, ui.records.items[0].body.items, "\u{2717}"));
    try std.testing.expect(std.mem.find(u8, ui.records.items[0].body.items, "ConnectionRefused") != null);
    try std.testing.expect(std.mem.find(u8, ui.records.items[0].body.items, "ModelRequestFailed") == null);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const hint = try ui.hint(arena.allocator(), ui.connection.current());
    try std.testing.expectEqualStrings("Use /login to sign in to the selected provider.", hint);
    try std.testing.expect(std.mem.find(u8, hint, "Failed") == null);
    // A different genuine notice is not swallowed by the terminal alias.
    ui.setNotice(.warning, "Foreground action failed");
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 2), ui.records.items.len);
    try std.testing.expectEqualStrings("Foreground action failed", ui.records.items[1].body.items);
    try std.testing.expectEqual(NoticeLevel.warning, ui.records.items[1].notice_level);
    try std.testing.expectEqualStrings("Use /login to sign in to the selected provider.", try ui.hint(arena.allocator(), ui.connection.current()));
}
test "settings and log advisories publish on change and again after recurrence" {
    const Fixture = struct {
        runtime: r.Runtime = undefined,
        settings_error: ?anyerror = null,
        log_error: ?anyerror = null,
        fn current(raw: *anyopaque) Connection.State {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return .{ .runtime = &self.runtime, .model = "fixture", .base_url = "http://unused.invalid", .settings_error = self.settings_error, .log_error = self.log_error, .checkpoint_error = self.log_error, .title_error = self.log_error };
        }
    };
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var fixture = Fixture{};
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    ui.connection.context = &fixture;
    ui.connection.current_fn = Fixture.current;
    fixture.settings_error = error.TestSettingsFailure;
    fixture.log_error = error.TestLogFailure;
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 4), ui.records.items.len);
    try expectNoticeRow(&ui.records.items[0], .warning, "Save settings (~/.thin/config.json): TestSettingsFailure");
    try expectNoticeRow(&ui.records.items[1], .warning, "Record session journal (.thin/sessions): TestLogFailure");
    try expectNoticeRow(&ui.records.items[2], .warning, "Save session checkpoint (.thin/sessions): TestLogFailure");
    try expectNoticeRow(&ui.records.items[3], .warning, "Save session title (.thin/sessions): TestLogFailure");
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 4), ui.records.items.len);
    fixture.settings_error = null;
    fixture.log_error = null;
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 4), ui.records.items.len);
    fixture.settings_error = error.TestSettingsFailure;
    fixture.log_error = error.TestLogFailure;
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 8), ui.records.items.len);
    for (ui.records.items) |record| try std.testing.expectEqual(NoticeLevel.warning, record.notice_level);
}
test "deferred notices own their text, exclude private hints, and retry publication OOM" {
    const a = std.testing.allocator;
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.busy = true;
    ui.adoptNotice(.warning, try a.dupe(u8, "earlier"));
    ui.adoptNotice(.failure, try a.dupe(u8, "later")); // Frees the original earlier caption.
    ui.setNotice(.secret_hint, "private test marker");
    ui.setNotice(.waiting, pending_session_notice);
    ui.setNotice(.hint, canceling_notice);
    ui.secret_mode = true;
    try ui.secretKey(.cancel);
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);
    ui.busy = false;
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    ui.allocator = failing.allocator();
    ui.observeAdvisories();
    ui.allocator = a;
    try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);
    ui.observeAdvisories();
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 2), ui.records.items.len);
    try expectNoticeRow(&ui.records.items[0], .warning, "earlier");
    try expectNoticeRow(&ui.records.items[1], .failure, "later");

    // Failed retention reports one ordered, non-sensitive gap; the next
    // foreground slot remains usable and is not mistaken for a delivered event.
    ui.busy = true;
    ui.setNotice(.warning, "not retained");
    failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    ui.allocator = failing.allocator();
    ui.setNotice(.warning, "after gap");
    ui.allocator = a;
    ui.busy = false;
    ui.observeAdvisories();
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 4), ui.records.items.len);
    try expectNoticeRow(&ui.records.items[2], .warning, "Out of memory; some display notices could not be retained");
    try expectNoticeRow(&ui.records.items[3], .warning, "after gap");
}

test "equal notice captions are neither event IDs nor severity or restore authority" {
    var fixture: SelectionFixture = .{ .available = true };
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    const caption = session_client.restored_notice;
    fixture.settings_notice = .{ .kind = .warning, .text = caption, .event = .{ .id = 1 } };
    ui.setNotice(.failure, caption);
    ui.setNotice(.failure, caption); // Another real action in the same input batch.
    ui.observeAdvisories();
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 3), ui.records.items.len);
    try std.testing.expectEqual(NoticeLevel.failure, ui.records.items[0].notice_level);
    try std.testing.expectEqual(NoticeLevel.failure, ui.records.items[1].notice_level);
    try std.testing.expectEqual(NoticeLevel.warning, ui.records.items[2].notice_level);
    try std.testing.expect(!ui.history_notice_shown);
    fixture.settings_notice.?.text = "Edited display copy";
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 3), ui.records.items.len);
    try std.testing.expectEqualStrings(caption, ui.records.items[2].body.items);
    fixture.settings_notice.?.text = caption;
    fixture.settings_notice.?.event.id = 2;
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 4), ui.records.items.len);
    // A source-local warning doesn't rearm the owner's already published ID.
    fixture.settings_notice.?.event = .{ .source = .client, .id = 2 };
    ui.observeAdvisories();
    fixture.settings_notice.?.event = .{ .id = 2 };
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 5), ui.records.items.len);
    // The restore pair is linked by view, not by caption equality.
    ui.setNotice(.restored, "Session history opened");
    fixture.settings_notice = .{ .kind = .restored, .text = caption, .event = .{ .id = 3 } };
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 6), ui.records.items.len);
    try std.testing.expectEqualStrings("Session history opened", ui.records.items[5].body.items);
    try std.testing.expect(ui.history_notice_shown);
    ui.setNotice(.warning, "Ready"); // Same caption as hidden idle status.
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 7), ui.records.items.len);
    try std.testing.expectEqual(NoticeLevel.warning, ui.records.items[6].notice_level);
}

test "queue conflict stays a hint until ownership matches; failed stop release is a failure" {
    var fake = FakeRemote{ .fail_release = true };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    fake.snapshot.control_epoch += 1;
    try std.testing.expect(!try ui.remoteStart(fake.client(), .prompt, "unsent"));
    try std.testing.expect(ui.persistentNotice());
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 0), fake.submits);
    try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);
    ui.remote_epoch = fake.snapshot.control_epoch;
    try std.testing.expect(!ui.persistentNotice());
    ui.busy = true;
    ui.openStop();
    try std.testing.expect(ui.stop_open);
    try Ui.key(&ui, .escape);
    ui.observeAdvisories();
    try std.testing.expect(!ui.stop_open and !fake.last_confirming_active);
    try std.testing.expectEqual(@as(usize, 0), fake.cancel_clears);
    try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
    try std.testing.expectEqual(NoticeLevel.failure, ui.records.items[0].notice_level);
    try std.testing.expectEqualStrings("Stop dismissed. Reconnect to release the pending confirmation.", ui.records.items[0].body.items);
}

test "one-shot rejections publish once and stay out of the hint" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const state = ui.connection.current();

    for ([_][]const u8{
        "Too many pending actions. Draft kept.",
        "Queue resume requires idle, fresh input",
        "Metadata refresh requires an idle session",
        "Metadata refresh unavailable",
        "Usage: /model [exact-id | --refresh]",
    }) |message| {
        ui.setNotice(.warning, message);
        try std.testing.expect(!ui.persistentNotice());
        try std.testing.expect(std.mem.find(u8, try ui.hint(arena.allocator(), state), message) == null);
        const before = ui.records.items.len;
        ui.observeAdvisories();
        try std.testing.expectEqual(before + 1, ui.records.items.len);
        const record = ui.records.items[before];
        try std.testing.expectEqual(Kind.notice, record.kind);
        try std.testing.expectEqual(NoticeLevel.warning, record.notice_level);
        try std.testing.expectEqualStrings(message, record.body.items);
        try std.testing.expect(std.mem.find(u8, try ui.hint(arena.allocator(), state), message) == null);
        ui.observeAdvisories();
        try std.testing.expectEqual(before + 1, ui.records.items.len);
    }

    ui.openSettingsMenu();
    ui.openSettingsValue(.command_timeout_ms, state);
    const title = Ui.settingsValueTitle(.command_timeout_ms);
    try std.testing.expectEqualStrings(title, ui.notice.text);
    try std.testing.expect(ui.persistentNotice());
    const before = ui.records.items.len;
    ui.observeAdvisories();
    ui.observeAdvisories();
    try std.testing.expectEqual(before, ui.records.items.len);
    try std.testing.expectEqualStrings(title, try ui.hint(arena.allocator(), state));
}
test "async failure severity follows purpose and available configuration" {
    const FixtureState = struct {
        available: bool = false,

        fn current(raw: *anyopaque) Connection.State {
            const self: *const @This() = @ptrCast(@alignCast(raw));
            return .{ .runtime = null, .available = self.available, .model = "fixture", .base_url = "" };
        }
    };
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var fixture = FixtureState{};
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    ui.connection.context = &fixture;
    ui.connection.current_fn = FixtureState.current;

    for ([_]bool{ false, true }) |available| {
        fixture.available = available;
        try std.testing.expectEqual(NoticeKind.failure, ui.asyncFailureKind(.submit));
        try std.testing.expectEqual(if (available) NoticeKind.warning else NoticeKind.failure, ui.asyncFailureKind(.configure));
        for ([_]AsyncPurpose{ .preference, .enqueue, .model, .effort, .refresh, .cancel }) |purpose| {
            try std.testing.expectEqual(NoticeKind.warning, ui.asyncFailureKind(purpose));
        }
    }
}
