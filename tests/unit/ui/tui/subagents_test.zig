test "subagent live preview changes tone in place and obeys reasoning visibility" {
    var rows = [_]subagent_status.Row{.{ .id = 1, .name = .from("Reviewer"), .detail = .from("Waiting for model response"), .waiting_for_model = true, .activity = .{ .model = .from("fixture-model"), .thinking = true, .live = .from("Checking recent changes.") } }};
    const window = TaskWindow.borrow(.{ .rows = &rows, .available = true });
    var buf: TaskLineBuffer = undefined;
    for (0..3) |i| {
        if (i == 2) {
            rows[0].activity.thinking = false;
            rows[0].activity.live = .from("Reviewing the tests.");
        }
        const band = window.fit(6, 0);
        try std.testing.expectEqual(3, band.count());
        var lines = band.lines(window, i == 0);
        try std.testing.expectEqualStrings("Subagents · 1 active", lines.next(&buf, 80, 0));
        _ = lines.next(&buf, 80, 0);
        const preview = lines.next(&buf, 80, 0);
        try std.testing.expectEqualStrings(switch (i) {
            0 => "    ↳ Checking recent changes.",
            1 => "    ↳ Thinking…",
            else => "    ↳ Reviewing the tests.",
        }, preview);
        try std.testing.expectEqualStrings(switch (i) {
            0 => theme.thinking,
            1 => theme.muted,
            else => theme.live_text,
        }, lines.tone);
    }
}

test "child panel ignores hidden reasoning updates before and after a passive resize" {
    var children = [_]subagent_status.Row{.{ .id = 1, .name = .from("Review"), .waiting_for_model = true, .activity = .{ .thinking = true, .live = .from("Checking the input.") } }};
    var fake: FakeRemote = .{};
    fake.snapshot.tasks.rows = &children;
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.show_reasoning = false;
    ui.observeAdvisories();
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    ui.dirty = false;
    children[0].activity.live = .from("Checking the output.");
    fake.snapshot.tasks.revision += 1;
    ui.observeAdvisories();
    try std.testing.expect(!ui.dirty);
    ui.resize(.{ .columns = 90, .rows = ui.size.rows + 5 });
    try std.testing.expect(ui.resize_waiting);
    children[0].activity.live = .from("Checking the queue.");
    fake.snapshot.tasks.revision += 1;
    ui.observeAdvisories();
    try std.testing.expect(ui.resize_waiting and !ui.drawReady());
    children[0].activity.thinking = false;
    fake.snapshot.tasks.revision += 1;
    ui.observeAdvisories();
    try std.testing.expect(ui.drawReady());
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "Checking the queue.") != null);
}

test "panel sweep keeps Unicode clusters, duration and column width fixed" {
    try text.initLocale();
    const a = std.testing.allocator;
    const caption = "    ↳ read 服务e\u{301}.zig";
    const timer = " · 8s";
    const line = caption ++ timer;
    var bright = false;
    for (0..theme.panel_steps) |phase| {
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        try frame_renderer.putPanelLine(&out.writer, a, 1, line, text.width(line), .{ .action = .{ .phase = phase, .end = caption.len } });
        const rendered = out.written();
        try std.testing.expectEqual(text.width(line), frame_renderer.rowWidth(rendered));
        try std.testing.expect(std.mem.endsWith(u8, rendered, timer ++ theme.reset ++ "\x1b[K"));
        try std.testing.expect(std.mem.find(u8, rendered, "e\u{301}") != null);
        const plain = try testPlainRow(a, rendered[0 .. rendered.len - "\x1b[K".len]);
        defer a.free(plain);
        try std.testing.expectEqualStrings(line, plain);
        if (std.mem.find(u8, rendered, theme.panel_band[0]) != null) bright = true;
    }
    try std.testing.expect(bright);
}

test "child panel staggers its rings and lights each thinking dot without changing the draft" {
    var fake: FakeRemote = .{};
    fake.snapshot.tasks.rows = &.{
        .{ .id = 1, .name = .from("Alpha"), .started_ms = 0 },
        .{ .id = 2, .name = .from("Beta"), .started_ms = 0 },
    };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try ui.feedInput("draft\x1b[D");
    try std.testing.expectEqualStrings(theme.neutralPulse(500, 1), theme.neutralPulse(0, 2));
    try std.testing.expect(!std.mem.eql(u8, theme.neutralPulse(300, 1), theme.neutralPulse(300, 2)));
    try std.testing.expectEqualStrings(theme.neutralPulse(0, 1), theme.neutralPulse(1600, 1));
    for (0..3) |i| {
        ui.clock_ms = i * 300;
        try ui.draw();
        const expected = [_][]const u8{
            "Thinking" ++ theme.muted ++ "." ++ theme.panel_band[0] ++ ".",
            "Thinking" ++ theme.muted ++ "." ++ theme.muted ++ "." ++ theme.panel_band[0] ++ ".",
            "Thinking" ++ theme.panel_band[0] ++ ".",
        };
        try std.testing.expect(std.mem.find(u8, ui.frame, expected[i]) != null);
        try screen.replay(ui.frame);
        try std.testing.expectEqual(2, screen.count("Thinking..."));
        try std.testing.expectEqualStrings("draft", ui.editor.bytes.items);
        try std.testing.expectEqual(4, ui.editor.cursor);
        testAcknowledgeFullFrame(&ui);
    }
}

test "child panel flashes only new successful actions and does not replay them on reconnect" {
    var children = [_]subagent_status.Row{.{ .id = 1, .name = .from("Alpha"), .started_ms = 0, .waiting_for_model = true }};
    children[0].activity.push(.success, .from("read previous.txt"));
    var fake: FakeRemote = .{};
    fake.snapshot.tasks.rows = &children;
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    for ([_]u64{ 0, 100, 300, 500, 600, 700 }) |now| {
        ui.clock_ms = now;
        if (now == 100) children[0].activity.push(.success, .from("read current.txt"));
        fake.snapshot.available = now != 600;
        try ui.draw();
        const tone = switch (now) {
            100 => theme.check_flash[0],
            300 => theme.check_flash[1],
            else => theme.success,
        };
        const expected = try std.mem.concat(ui.allocator, u8, &.{ tone, "    ✓", theme.muted });
        defer ui.allocator.free(expected);
        if (now < 600) try std.testing.expect(std.mem.find(u8, ui.frame, expected) != null);
        if (now >= 500) try std.testing.expectEqual(0, ui.observed_tasks.flashes.len);
        testAcknowledgeFullFrame(&ui);
    }
}

test "child panel preserves failures and cancellations with only a tool name" {
    var rows = [_]subagent_status.Row{.{ .id = 1, .waiting_for_model = true }};
    const window = TaskWindow.borrow(.{ .rows = &rows, .available = true });
    var buf: TaskLineBuffer = undefined;
    for ([_]subagent_status.Note.Kind{ .failed, .canceled, .success }, [_][]const u8{ "    ✗ bash", "    – bash", "    ↳ Thinking…" }) |kind, expected| {
        rows[0].activity.push(kind, .from("bash"));
        var lines = window.fit(2, 0).lines(window, true);
        _ = lines.next(&buf, 80, 0);
        try std.testing.expectEqualStrings(expected, lines.next(&buf, 80, 0));
    }
}

test "subagent automatic report is rendered once and an explicit get needs no second notice" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    const tasks: subagent_status.View = .{ .archive = &.{
        .{ .id = 1, .phase = .completed, .name = .from("Alpha"), .activity = .{ .live = .from("verified docs"), .automatic = true } },
        .{ .id = 2, .phase = .completed, .name = .from("Beta"), .activity = .{ .live = .from("explicit result") } },
    } };
    ui.observeReports(tasks);
    ui.observeReports(tasks);
    try std.testing.expectEqual(1, ui.records.items.len);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(1, screen.count("verified docs"));
    try std.testing.expect(!screen.visible("explicit result"));
}

test "subagent task clocks use owner start, tick locally, clear stale activity and freeze at terminal" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var fake: FakeRemote = .{};
    var children = [_]subagent_status.Row{.{ .id = 4, .name = .from("Worker"), .detail = .from("Reading file"), .started_ms = 12000, .tool_started_ms = 75000, .unread = 1 }};
    fake.snapshot.tasks.rows = &children;
    var ui = remoteUi(&fake, &bridge, &cancel);
    defer ui.deinit();
    ui.clock_ms = 78500; // A new frontend attached well after the worker started.
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(screen.visible("1m06s") and screen.visible("1 unread"));
    try std.testing.expectEqualStrings("    ~ Reading file ~ 3s", std.mem.trimEnd(u8, &screen.grid[screen.row - 3], " "));
    try std.testing.expectEqualStrings("", std.mem.trimEnd(u8, &screen.grid[screen.row - 2], " "));
    ui.dirty = false;
    const next_change = ui.activityClockWaitMs().?;
    try std.testing.expectEqual(theme.panelWaitMs(ui.clock_ms), next_change);
    ui.clock_ms += next_change - 1;
    ui.animate();
    try std.testing.expect(!ui.dirty);
    ui.clock_ms += 1;
    ui.animate();
    try std.testing.expect(ui.dirty);
    ui.clock_ms = 79500;
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(screen.visible("1m07s") and screen.visible("Reading file ~ 4s"));
    fake.snapshot.available = false; // Reconnecting with the previous projection still in hand.
    const unavailable = ui.connection.current();
    const offline = TaskWindow.borrow(taskView(unavailable));
    const budget = ui.size.rows -| ui.task_reserved;
    try std.testing.expect(!ui.observed_tasks.unchanged(offline, 0, budget, 79, ui.clock_ms, ui.show_reasoning));
    var local = unavailable;
    var rt: r.Runtime = undefined; // configured() only checks presence.
    local.runtime = &rt;
    try std.testing.expect(ui.observed_tasks.unchanged(TaskWindow.borrow(taskView(local)), 0, budget, 79, ui.clock_ms, ui.show_reasoning));
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(!screen.visible("Reading file ~ 4s"));
    fake.snapshot.available = true;
    children[0].tool_started_ms = null;
    children[0].detail = .from("Waiting for reply");
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqualStrings("    ~ Waiting for reply", std.mem.trimEnd(u8, &screen.grid[screen.row - 3], " "));
    children[0].phase = .stopping;
    children[0].detail = .{};
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(@as(usize, 3), ui.tail_task_rows);
    try std.testing.expect(screen.visible("stopping") and !screen.visible("Reading file"));
    // An empty active detail keeps its row but paints no orphan arrow. The
    // next blank is the main-status boundary, not the child's detail.
    try std.testing.expectEqualStrings("", std.mem.trimEnd(u8, &screen.grid[screen.row - 3], " "));
    try std.testing.expectEqualStrings("", std.mem.trimEnd(u8, &screen.grid[screen.row - 2], " "));
    children[0].phase = .completed;
    children[0].duration_ms = 68055;
    children[0].detail = .from("stale terminal detail");
    children[0].unread = 0;
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(@as(usize, 2), ui.tail_task_rows);
    try std.testing.expect(screen.visible("  ~ #4 Worker") and !screen.visible("completed") and screen.visible("1m08s"));
    try std.testing.expect(!screen.visible("stale terminal detail") and !screen.visible("unread"));
    ui.dirty = false;
    try std.testing.expect(ui.activityClockWaitMs() != null);
    ui.clock_ms += 400;
    ui.animate();
    try std.testing.expect(ui.dirty);
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(ui.activityClockWaitMs() == null);
    ui.dirty = false;
    ui.clock_ms += 4000;
    ui.animate();
    try std.testing.expect(!ui.dirty and fake.empty_polls == 0 and fake.manages == 0);
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(screen.visible("1m08s"));
}

test "subagent task band leaves three logical tool slots and the draft cursor intact" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var fake: FakeRemote = .{};
    fake.snapshot.tasks.rows = &.{.{ .id = 29, .name = .from("Review"), .detail = .from("Reading docs"), .started_ms = 0 }};
    var ui = remoteUi(&fake, &bridge, &cancel);
    defer ui.deinit();
    try ui.feedInput("unsent draft");
    try Ui.key(&ui, .left);
    const cursor = ui.editor.cursor;
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    for ([_][]const u8{ "subagent", "get_subagent_result" }, 1..) |name, id| {
        const key: p.ToolDisplayKey = .{ .generation = id, .index = 0 };
        try emitToolUi(&ui, .{ .tool_views = .{ .generation = id, .phase = .begin } });
        try emitToolUi(&ui, .{ .tool_view = .{ .key = key, .name = name, .agent = .from("#29 Review") } });
        try emitToolUi(&ui, .{ .tool_preview = .{ .index = 0, .arguments = "hidden" } });
        try replayToolFrame(&ui, &screen);
        try std.testing.expect(!screen.visible(name) and !ui.toolsPending());
        try emitToolUi(&ui, .{ .tool_view = .{ .key = key, .name = name, .ready = true } });
        try emitToolUi(&ui, .{ .tool_views = .{ .generation = id, .phase = .commit } });
        try emitToolUi(&ui, .{ .tool_started = .{ .id = id, .name = name, .display_key = key } });
        try replayToolFrame(&ui, &screen);
        try std.testing.expect(!screen.visible(name) and ui.active_tool == null);
        try emitToolUi(&ui, .{ .tool_result = .{ .id = id, .name = name, .display_key = key, .result = .{ .text = "", .agent = .{
            .title = .from("#29 Review · started"),
            .detail = .from("Verify the docs"),
            .model = .from("fixture-model"),
        } } } });
        try replayToolFrame(&ui, &screen);
        try std.testing.expectEqual(0, ui.stageCount());
        try std.testing.expectEqual(0, ui.tool_views.last_number);
        try std.testing.expect(!screen.visible(name) and screen.visible("    ~ Reading docs"));
    }
    for ([_][]const u8{ "tool-two", "tool-three", "tool-four" }) |label| {
        try ui.toolCompleted(null, .{ .kind = .read, .label = label }, .{ .text = "" }, false);
    }
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(3, ui.stageCount());
    try std.testing.expect(screen.visible("#01 ") and screen.visible("#03 "));
    for ([_][]const u8{ "Review ~ started", "Verify the docs", "fixture-model" }) |label| try std.testing.expect(!screen.visible(label));
    for ([_][]const u8{ "tool-two", "tool-three", "tool-four", "#29 Review", "    ~ Reading docs" }) |label| try std.testing.expect(screen.visible(label));
    try std.testing.expect(std.mem.find(u8, &screen.grid[screen.row], "unsent draft") != null);
    try std.testing.expectEqual(cursor, ui.editor.cursor);
}

test "subagent task timer stays quiet for off-page rows, passive resize and missing start" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var fake: FakeRemote = .{};
    var children: [15]subagent_status.Row = @splat(.{ .phase = .completed, .duration_ms = 1000 });
    for (&children, 1..) |*row, id| row.id = id;
    children[0].phase = .running; // No start clock; never invent an elapsed value.
    children[14].phase = .stopping;
    children[14].started_ms = 100;
    fake.snapshot.tasks.rows = &children;
    var ui = remoteUi(&fake, &bridge, &cancel);
    defer ui.deinit();
    ui.size.rows = 7;
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    ui.dirty = false;
    ui.clock_ms = 2000;
    ui.animate();
    try std.testing.expect(!ui.dirty);
    for (0..children.len) |_| {
        try Ui.key(&ui, .page_down);
        try ui.draw();
        testAcknowledgeFullFrame(&ui);
        if (ui.staged_band.top + ui.staged_band.shown == children.len) break;
    }
    try std.testing.expectEqual(100, ui.activity_wait_ms.?); // At 1.9s of the stopping task.
    ui.dirty = false;
    ui.resize(.{ .rows = 8, .columns = 80 });
    ui.clock_ms += 8000;
    ui.animate();
    ui.observeAdvisories();
    try std.testing.expect(ui.resize_waiting and !ui.drawReady());
}

test "subagent task viewport bounds columns and resize cannot acknowledge a partial band" {
    try text.initLocale();
    var fake: FakeRemote = .{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    const tasks = &fake.snapshot.tasks;
    var children: [31]subagent_status.Row = @splat(.{});
    for (&children, 1..) |*row, id| row.id = id;
    children[0] = .{ .id = 1, .name = .from("中文中文中文中文中文中文中文中文"), .detail = .from("never reaches left margin"), .phase = .failed, .unread = 2 };
    tasks.* = .{ .rows = &children, .revision = 1 };
    ui.size = .{ .columns = 32, .rows = 7 };
    try ui.draw();
    try std.testing.expect(ui.frame_task_rows > 1 and ui.frame_task_rows <= ui.size.rows - 1);
    try std.testing.expectEqual(@as(usize, 0), ui.tail_task_rows);
    try std.testing.expect(std.mem.find(u8, ui.frame, "failed · 2 unread") != null and std.mem.find(u8, ui.frame, "PgUp/PgDn") != null);
    try Ui.key(&ui, .page_down);
    try std.testing.expectEqual(@as(usize, 0), ui.task_top);
    ui.frame_offset = ui.frame.len / 2;
    ui.resize(.{ .columns = 15, .rows = 7 });
    try std.testing.expect(ui.tail_task_rows == 0 and ui.frame.len == 0 and ui.resize_rescue.len != 0);
    try std.testing.expect(std.mem.find(u8, ui.resize_rescue, "failed") == null);
    ui.resize_waiting = true;
    children[30].detail = .from("invisible");
    tasks.revision += 1;
    ui.observeAdvisories();
    try std.testing.expect(ui.resize_waiting);
    children[0].id = 2;
    tasks.revision += 1;
    ui.observeAdvisories();
    try std.testing.expect(!ui.resize_waiting);
}

test "subagent task slash command is not recognized and never dispatches" {
    var fake: FakeRemote = .{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    try ui.feedInput("/tasks\r");
    try std.testing.expectEqualStrings("Unknown command; use / to list commands", ui.notice.text);
    try std.testing.expect(ui.jobs == null and fake.manages == 0 and fake.submits == 0 and fake.enqueues == 0);
}

test "subagent task two-row page shows both active details in turn without a pager hint" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var fake: FakeRemote = .{};
    fake.snapshot.busy = true;
    fake.snapshot.tasks.rows = &.{
        .{ .id = 1, .name = .from("Alpha"), .detail = .from("Reading first") },
        .{ .id = 2, .name = .from("Beta"), .detail = .from("Editing second") },
    };
    fake.snapshot.steering = 1;
    fake.snapshot.previews = &.{.{ .id = 1, .text = "queued" }};
    var ui = remoteUi(&fake, &bridge, &cancel);
    defer ui.deinit();
    ui.size.rows = 7;
    try ui.feedInput("unsent draft");
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .rows = 7 };
    try ui.draw();
    try Ui.key(&ui, .page_down); // Staging a page alone does not authorize navigation.
    try std.testing.expectEqual(@as(usize, 0), ui.task_top);
    // Screen maps non-ASCII cells to '~'; also pin the actual UTF-8 glyph.
    try std.testing.expect(std.mem.find(u8, ui.frame, "    ↳ Reading first") != null);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(usize, 2), ui.size.rows - ui.task_reserved);
    try std.testing.expectEqual(@as(usize, 2), ui.tail_task_rows);
    try std.testing.expect(std.mem.startsWith(u8, &screen.grid[screen.row - 4], "  ~ #1 Alpha") and !screen.visible("PgUp/PgDn"));
    try std.testing.expectEqualStrings("    ~ Reading first", std.mem.trimEnd(u8, &screen.grid[screen.row - 3], " "));
    try std.testing.expectEqualStrings("", std.mem.trimEnd(u8, &screen.grid[screen.row - 2], " "));
    try Ui.key(&ui, .page_down);
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(std.mem.startsWith(u8, &screen.grid[screen.row - 4], "  ~ #2 Beta") and !screen.visible("Reading first"));
    try std.testing.expectEqualStrings("    ~ Editing second", std.mem.trimEnd(u8, &screen.grid[screen.row - 3], " "));
    try Ui.key(&ui, .page_up);
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(std.mem.startsWith(u8, &screen.grid[screen.row - 4], "  ~ #1 Alpha") and !screen.visible("Editing second"));
    try std.testing.expectEqualStrings("    ~ Reading first", std.mem.trimEnd(u8, &screen.grid[screen.row - 3], " "));
    try std.testing.expectEqualStrings("unsent draft", ui.editor.bytes.items);
    try std.testing.expectEqual(@as(usize, 0), fake.submits + fake.enqueues);
}

test "subagent task paging reaches every child without taking editor history or approval keys" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var fake: FakeRemote = .{};
    var children: [23]subagent_status.Row = @splat(.{ .name = .from("child") });
    for (&children, 1..) |*row, id| {
        row.id = id;
        if (id % 3 == 0) row.phase = .completed;
    }
    fake.snapshot.tasks.rows = &children;
    var ui = remoteUi(&fake, &bridge, &cancel);
    defer ui.deinit();
    ui.size.rows = 7;
    try ui.feedInput("my draft");
    try Ui.key(&ui, .left);
    const cursor = ui.editor.cursor;
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .rows = 7 };
    var seen: [children.len]bool = @splat(false);
    for (0..children.len) |_| {
        try replayToolFrame(&ui, &screen);
        try std.testing.expect(ui.tail_task_rows < ui.size.rows and ui.staged_band.hint);
        for (&seen, 1..) |*found, id| {
            var buf: [24]u8 = undefined;
            found.* = found.* or screen.visible(try std.fmt.bufPrint(&buf, "#{d} child", .{id}));
        }
        if (seen[seen.len - 1]) break;
        try Ui.key(&ui, .page_down);
    }
    for (seen) |found| try std.testing.expect(found);
    try std.testing.expectEqual(cursor, ui.editor.cursor);
    try std.testing.expectEqualStrings("my draft", ui.editor.bytes.items);
    const last = ui.task_top;
    try Ui.key(&ui, .page_up);
    try std.testing.expect(ui.task_top < last);
    try replayToolFrame(&ui, &screen);
    const top = ui.task_top;
    try Ui.key(&ui, .home);
    ui.input_history.commit(std.testing.allocator, try ui.input_history.prepare(std.testing.allocator, "earlier input"));
    try Ui.key(&ui, .up);
    try std.testing.expectEqualStrings("earlier input", ui.editor.bytes.items);
    try Ui.key(&ui, .down);
    try std.testing.expectEqualStrings("my draft", ui.editor.bytes.items);
    try std.testing.expectEqual(top, ui.task_top);
    try bridge.host().emit_fn(&bridge, .{ .permission = .{ .id = 22, .tool_name = "bash", .description = "test approval" } }, &cancel);
    try drainBridge(&ui);
    try Ui.key(&ui, .page_down);
    try std.testing.expect(ui.permission_scroll > 0 and ui.task_top == top and fake.approvals == 0);
    try ui.draw();
    try std.testing.expectEqual(@as(usize, 0), ui.frame_task_rows);
    testAcknowledgeFullFrame(&ui);
    ui.clearPermission();
    fake.snapshot.tasks.rows = children[0..1];
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try std.testing.expect(ui.task_top == 0 and ui.tail_task_rows == 3);
    try std.testing.expect(fake.submits == 0 and fake.enqueues == 0 and fake.cancels == 0);
}

fn expectParentDeltaAboveTasks(reasoning: bool) !void {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    const children: [20]subagent_status.Row = @splat(.{});
    var fake: FakeRemote = .{};
    fake.snapshot.busy = true;
    fake.snapshot.tasks.rows = &children;
    var ui = remoteUi(&fake, &bridge, &cancel);
    defer ui.deinit();
    ui.size.rows = 7;
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .rows = 7 };
    try pumpStageEvent(&ui, &fake, 1, .{ .user_committed = .{ .id = 1, .text = "question" } });
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(@as(u64, 1), fake.ack_sequence);
    const delta = "parent delta";
    try pumpStageEvent(&ui, &fake, 2, if (reasoning) .{ .reasoning = delta } else .{ .text = delta });
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expect(screen.visible(delta));
    try std.testing.expect(ui.frame_task_rows > 0);
    try std.testing.expectEqual(@as(u64, 1), fake.ack_sequence);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(u64, 2), fake.ack_sequence);
}

test "subagent task overflow keeps a parent reasoning delta visible" {
    try expectParentDeltaAboveTasks(true);
}

test "subagent task overflow keeps a parent prose delta visible" {
    try expectParentDeltaAboveTasks(false);
}

test "subagent task paging rejects a discarded unacknowledged page" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var children: [30]subagent_status.Row = @splat(.{});
    for (&children, 1..) |*row, id| row.id = id;
    var fake: FakeRemote = .{};
    fake.snapshot.tasks.rows = &children;
    var ui = remoteUi(&fake, &bridge, &cancel);
    defer ui.deinit();
    ui.size.rows = 7;
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try Ui.key(&ui, .page_down);
    const second = ui.task_top;
    try std.testing.expect(second != 0);
    try ui.draw();
    ui.frame_offset = ui.frame.len / 2;
    var baseline = try session_client.ownEvent(std.testing.allocator, 1, .{ .state = .calling_model });
    defer baseline.deinit();
    baseline.history_display_reset = true;
    ui.adoptReplayHistory(&baseline);
    try std.testing.expect(ui.frame.len == 0 and !ui.replay_refused);
    try Ui.key(&ui, .page_down);
    try std.testing.expectEqual(second, ui.task_top);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try Ui.key(&ui, .page_down);
    try std.testing.expect(ui.task_top > second);
}

test "subagent task paging rejects replaced visible identities at the same count" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var children: [24]subagent_status.Row = @splat(.{});
    for (&children, 1..) |*row, id| row.id = id;
    var fake: FakeRemote = .{};
    fake.snapshot.tasks.rows = children[0..23];
    var ui = remoteUi(&fake, &bridge, &cancel);
    defer ui.deinit();
    ui.size.rows = 7;
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    fake.snapshot.tasks.rows = children[1..]; // collect the first, launch one at the end
    try Ui.key(&ui, .page_down);
    try std.testing.expectEqual(@as(usize, 0), ui.task_top);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try Ui.key(&ui, .page_down);
    try std.testing.expect(ui.task_top != 0);
}

test "subagent task tiny to usable resize waits for a visible change" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var children: [20]subagent_status.Row = @splat(.{});
    var fake: FakeRemote = .{};
    fake.snapshot.tasks.rows = &children;
    var ui = remoteUi(&fake, &bridge, &cancel);
    defer ui.deinit();
    ui.size.rows = 6;
    ui.observeAdvisories();
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    ui.resize(.{ .columns = 80, .rows = 9 });
    ui.observeAdvisories();
    try std.testing.expect(ui.resize_waiting);
    children[19].phase = .completed;
    fake.snapshot.tasks.revision += 1;
    ui.observeAdvisories();
    try std.testing.expect(ui.resize_waiting);
    children[0].phase = .stopping;
    fake.snapshot.tasks.revision += 1;
    ui.observeAdvisories();
    try std.testing.expect(ui.drawReady());
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "stopping") != null);
}

test "subagent task paging preserves vertical goal across a short draft line" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    const children: [30]subagent_status.Row = @splat(.{});
    var fake: FakeRemote = .{};
    fake.snapshot.tasks.rows = &children;
    var ui = remoteUi(&fake, &bridge, &cancel);
    defer ui.deinit();
    ui.size.rows = 12;
    const draft = "abcd\nx\nabcdef";
    _ = try ui.editor.insert(draft);
    ui.editor.cursor = draft.len - 1;
    const initial = ui.editor.cursor;
    try Ui.key(&ui, .up);
    try std.testing.expectEqual(@as(usize, 6), ui.editor.cursor);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try Ui.key(&ui, .page_down);
    try std.testing.expect(ui.task_top > 0);
    try Ui.key(&ui, .down);
    try std.testing.expectEqual(initial, ui.editor.cursor);
    try std.testing.expectEqualStrings(draft, ui.editor.bytes.items);
}

test "subagent task window allocation is bounded by viewport and fallible" {
    var rows: [64]subagent_status.Row = @splat(.{});
    for (&rows, 0..) |*row, i| row.id = i;
    var mem: [4 * @sizeOf(subagent_status.Row) + @alignOf(subagent_status.Row)]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&mem);
    const state: Connection.State = .{ .runtime = null, .model = "fixture", .base_url = "", .tasks = .{ .rows = &rows } };
    const page = try TaskWindow.capture(fixed.allocator(), taskView(state), 62, 4);
    try std.testing.expectEqual(@as(usize, 60), page.first);
    try std.testing.expectEqual(@as(usize, 4), page.rows.len);
    try std.testing.expectError(error.OutOfMemory, TaskWindow.capture(fixed.allocator(), taskView(state), 62, 4));
    rows[63].id = 0;
    try std.testing.expectEqual(@as(u64, 63), page.rows[3].id);
}

test "jobs command scrolls a protected local snapshot without submitting or changing the queue" {
    const Fixture = struct {
        reads: usize = 0,
        fn list(ctx: *anyopaque, a: std.mem.Allocator) ![]background_status.Job {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.reads += 1;
            const filler: [430]u8 = @splat('x');
            return a.dupe(background_status.Job, &.{
                .{ .id = .from("bg-new"), .command = .from("echo " ++ filler ++ " TAIL"), .started_ms = 62100 },
                .{ .id = .from("bg-old"), .command = .from("[command hidden]"), .started_ms = 20 },
            });
        }
    };
    try text.initLocale();
    for ([_]bool{ false, true }) |busy| {
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        var fixture = Fixture{};
        ui.connection.context = &fixture;
        ui.connection.background_jobs_fn = Fixture.list;
        ui.busy = busy;
        ui.clock_ms = 62500;
        ui.size = .{ .columns = 42, .rows = 10 };
        const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
        try ui.feedInput("\x1b[200~/jobs\x1b[201~\r");
        try std.testing.expect(ui.jobs == null and ui.editor_pasted and fixture.reads == 0);
        try std.testing.expectEqualStrings("/jobs", ui.editor.bytes.items);
        try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);
        try ui.feedInput("\r");
        try std.testing.expect(ui.jobs != null and fixture.reads == 1 and ui.editor.bytes.items.len == 0);
        try ui.draw();
        try std.testing.expect(std.mem.find(u8, ui.frame, "Background jobs") != null);
        try std.testing.expect(std.mem.find(u8, ui.frame, "bg-new · 400ms · echo") != null);
        try std.testing.expect(std.mem.find(u8, ui.frame, "TAIL") == null);
        testAcknowledgeFullFrame(&ui);
        try Ui.key(&ui, .down);
        try std.testing.expectEqual(@as(usize, 1), ui.jobs.?.top);
        try Ui.key(&ui, .up);
        try std.testing.expectEqual(@as(usize, 0), ui.jobs.?.top);
        for (0..4) |_| try Ui.key(&ui, .page_down);
        try ui.draw();
        try std.testing.expect(std.mem.find(u8, ui.frame, "TAIL") != null);
        try std.testing.expect(std.mem.find(u8, ui.frame, "bg-old · 1m02s · [command hidden]") != null);
        testAcknowledgeFullFrame(&ui);
        try ui.parser.feed("\x1b[200~\x1b[A\x1b[201~\r", sink);
        try Ui.key(&ui, .enter);
        try std.testing.expect(ui.jobs != null);
        try ui.feedInput("\x1b[200~\x04\x1b[201~\x04"); // pasted bytes and terminator-read suffix cannot dismiss
        try std.testing.expect(ui.jobs != null and !ui.exitAuthorized());
        if (busy) {
            try ui.parser.feed("\x1b", sink);
            try ui.parser.expireEscape(sink);
        } else try ui.feedInput("\x04\x04"); // suffix must not quit the newly exposed idle composer
        try std.testing.expect(ui.jobs == null and ui.busy == busy and !ui.exitAuthorized());
        try std.testing.expectEqual(@as(usize, 1), fixture.reads);
        try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
        try expectCommandInput(&ui.records.items[0], "/jobs");
        try std.testing.expectEqual(@as(usize, 0), ui.input_history.entries.items.len);
        try std.testing.expectEqual(@as(usize, 0), ui.queueSnapshot().steering + ui.queueSnapshot().follow_up);
    }
}

test "subagent details keep the current filename, useful last action or complete sentence" {
    try text.initLocale();
    var rows = [_]subagent_status.Row{.{ .id = 8, .name = .from("兼容性检查"), .started_ms = 0, .waiting_for_model = true }};
    const window = TaskWindow.borrow(.{ .rows = &rows, .available = true });
    var buf: TaskLineBuffer = undefined;
    for ([_]struct { live: []const u8, action: []const u8 = "", tool: []const u8 = "", expected: []const u8 }{
        .{ .live = "Name", .expected = "    ↳ Thinking..." },
        .{ .live = "ibly", .expected = "    ↳ Thinking..." },
        .{ .live = "…ibly incorrect. Next", .expected = "    ↳ Thinking..." },
        .{ .live = "…的结尾。已核对配置。还有", .expected = "    ↳ 已核对配置。" },
        .{ .live = "So far. 正在检查兼容性。上一", .expected = "    ↳ 正在检查兼容性。" },
        .{ .live = "Look at device_state.py. Read", .expected = "    ↳ Look at device_state.py." },
        .{ .live = "Name", .action = "read /some/very/long/path/template.py · 131 lines · 2ms", .expected = "    ✓ read template.py · 131 lines" },
        .{ .live = "ibly", .action = "cat test · exit 0 · 8ms", .expected = "    ✓ cat test" },
        .{ .live = "ibly", .action = "cat test · exit 0 · 1.23s", .expected = "    ✓ cat test · 1.23s" },
        .{ .live = "ibly", .action = "cat last · exit 0 · 1.23s", .tool = "Running: read /very/long/path/当前文件.py", .expected = "    ↳ read 当前文件.py · 5s" },
    }) |case| {
        const row = &rows[0];
        row.detail = .from(case.tool);
        row.waiting_for_model = case.tool.len == 0;
        row.tool_started_ms = if (row.waiting_for_model) null else 1000;
        row.activity = .{ .live = .from(case.live) };
        row.activity.push(.success, .from(case.action));
        row.activity.push(.output, .from("unrelated output"));
        var lines = window.fit(8, 0).lines(window, true);
        try std.testing.expectEqualStrings("Subagents · 1 active", lines.next(&buf, 38, 6000));
        const title = lines.next(&buf, 38, 6000);
        try std.testing.expectEqual(38, text.width(title));
        try std.testing.expect(std.mem.startsWith(u8, title, "  ◦ #8 兼容性检查") and std.mem.endsWith(u8, title, "6s"));
        try std.testing.expectEqualStrings(case.expected, lines.next(&buf, 38, 6000));
    }
}

test "subagent terminal rows collapse successes and keep failure and blocked reasons" {
    const rows = [_]subagent_status.Row{
        .{ .id = 1, .name = .from("Done"), .phase = .completed, .detail = .from("Report ready") },
        .{ .id = 2, .name = .from("Bad"), .phase = .failed, .detail = .from("Execution failed") },
        .{ .id = 3, .name = .from("Check"), .phase = .blocked, .detail = .from("Approval required") },
    };
    const window = TaskWindow.borrow(.{ .rows = &rows, .available = true });
    var lines = window.fit(12, 0).lines(window, true);
    var buf: TaskLineBuffer = undefined;
    try std.testing.expectEqual(6, lines.band.count());
    for ([_][]const u8{ "Subagents · 0 active · 3 finished", "  ✓ #1 Done", "  ✗ #2 Bad · failed", "    ↳ Execution failed", "  ! #3 Check · blocked", "    ↳ Approval required" }) |want|
        try std.testing.expectEqualStrings(want, lines.next(&buf, 60, 2000));
    try std.testing.expect(lines.next_change_ms == null);
}

test "subagent tools leave canonical captions, failures and total call count intact" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try ui.applyEvent(.{ .assistant_committed = &.{
        .{ .tool_call = .{ .id = "launch", .name = "subagent", .arguments = "{}" } },
        .{ .tool_call = .{ .id = "collect", .name = "get_subagent_result", .arguments = "{}" } },
        .{ .tool_call = .{ .id = "read", .name = "read_file", .arguments = "{\"path\":\"after.txt\"}" } },
    } }, false, true);
    try ui.applyEvent(.{ .tool_result = .{ .id = 1, .name = "subagent", .result = .{ .text = "private result", .denied = true } } }, false, true);
    try ui.applyEvent(.{ .tool_result = .{ .id = 2, .name = "get_subagent_result", .result = .{ .text = "private result", .is_error = true, .agent = .{ .title = .from("#1 Review · blocked"), .detail = .from("Approval required") } } } }, false, true);
    try ui.applyEvent(.{ .tool_result = .{ .id = 3, .name = "read_file", .result = .{ .text = "" } } }, false, true);
    try ui.applyEvent(.{ .finished = .{ .archived_summary = true, .status = .success, .tool_calls = 3, .duration_ms = 1000 } }, false, true);
    try replayToolFrame(&ui, &screen);
    for ([_][]const u8{ "Subtask launch denied", "#1 Review", "Approval required", "#01 ", "after.txt", "3 tool calls" }) |want| try std.testing.expect(screen.visible(want));
    for ([_][]const u8{ "subagent", "#02 ", "private result" }) |hidden| try std.testing.expect(!screen.visible(hidden));
}
