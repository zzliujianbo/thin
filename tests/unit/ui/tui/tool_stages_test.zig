fn stageRolloverAllocationScenario(a: std.mem.Allocator) !void {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    ui.allocator = a;
    defer ui.deinit();
    const caption: presentation.Caption = .{ .kind = .read, .label = "owned.txt" };
    for (0..3) |_| try ui.toolCompleted(null, caption, .{ .text = "" }, false);
    const ids = ui.stage_ids;
    const next = ui.tool_views.last_number;
    ui.toolCompleted(null, caption, .{ .text = "AccessDenied", .is_error = true }, false) catch |err| {
        try std.testing.expectEqualSlices(u64, &ids, &ui.stage_ids);
        try std.testing.expectEqual(@as(usize, 3), ui.records.items.len);
        try std.testing.expectEqual(next, ui.tool_views.last_number);
        for (ids) |id| try std.testing.expect(ui.record_index.contains(id));
        return err;
    };
    const updated = ui.stage_ids;
    const fixed = updated[2];
    ui.toolCompleted(null, caption, .{ .text = "" }, false) catch |err| {
        try std.testing.expectEqualSlices(u64, &updated, &ui.stage_ids);
        try std.testing.expectEqual(@as(usize, 3), ui.records.items.len);
        return err;
    };
    try std.testing.expect(!ui.record_index.contains(ids[0]));
    try std.testing.expectEqualStrings("AccessDenied", ui.records.items[ui.record_index.get(fixed).?].failure_reason.?);
}

test "fourth tool moves the three-row window up once without highlighting its numbers" {
    const t = std.testing;
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    for ([_][]const u8{ "call-one", "call-two", "call-three" }) |label| {
        try ui.toolCompleted(null, .{ .kind = .read, .label = label }, .{ .text = "" }, false);
    }
    try replayToolFrame(&ui, &screen);
    try t.expect(screen.visible("#1 ") and screen.visible("call-one"));
    try ui.toolCompleted(null, .{ .kind = .read, .label = "call-four" }, .{ .text = "" }, false);
    for (0..4) |i| {
        ui.clock_ms = 200 + i * flow_interval_ms;
        try ui.draw();
        try t.expect(std.mem.find(u8, ui.frame, theme.tool_name ++ " #") == null);
        try screen.replay(ui.frame);
        testAcknowledgeFullFrame(&ui);
        try t.expect(!screen.visible("call-one"));
        const labels = [_][]const u8{ "call-two", "call-three", "call-four" };
        const numbers = [_][]const u8{ "#2 ", "#3 ", "#4 " };
        var shown: usize = 0;
        for (&screen.grid) |*line| {
            if (std.mem.find(u8, line, "call-") == null) continue;
            try t.expect(shown < labels.len);
            try t.expect(std.mem.find(u8, line, labels[shown]) != null and std.mem.startsWith(u8, line, numbers[shown]));
            shown += 1;
        }
        try t.expectEqual(labels.len, shown);
    }
}

test "batch bash group updates parent and child timers across delayed frames" {
    const t = std.testing;
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    ui.clock_ms = 5000;
    ui.busy = true;
    try emitToolUi(&ui, .{ .assistant_committed = &.{.{ .tool_call = .{ .id = "b", .name = "bash", .arguments = "{\"commands\":[{\"command\":\"abcd\"}]}" } }} });
    try emitToolUi(&ui, .{ .tool_started = .{ .id = 42, .name = "bash", .started_ms = 5000 } });
    try emitToolUi(&ui, .{ .batch_progress = .{ .id = 42, .index = 0, .command = "abcd", .total = 1, .phase = .running, .started_ms = 5000 } });
    for ([_]u64{ 5000, 5240, 5280 }) |now| {
        ui.clock_ms = now;
        ui.animate();
        try ui.draw();
        var buf: [32]u8 = undefined;
        const expected = try std.fmt.bufPrint(&buf, "{d}ms", .{now - 5000});
        try screen.replay(ui.frame);
        try t.expectEqual(2, screen.count(expected));
        try expectAdjacentRows(&screen, "batch_bash", "abcd");
        testAcknowledgeFullFrame(&ui);
    }
}

test "batch bash group keeps six indexed children in one rolling call and one completed record" {
    const t = std.testing;
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .braille_cell = '*' };
    for ([_][]const u8{ "first", "second", "third" }) |label| try ui.toolCompleted(null, .{ .kind = .bash, .label = label }, .{ .text = "{}" }, false);
    const blocks = [_]p.Block{.{ .tool_call = .{ .id = "b", .name = "bash", .arguments =
        \\{"commands":[{"command":"child A"},{"command":"child B"},{"command":"child C"},{"command":"child D"},{"command":"child E"},{"command":"child F"}]}
    } }};
    try emitToolUi(&ui, .{ .assistant_committed = &blocks });
    try emitToolUi(&ui, .{ .tool_started = .{ .id = 42, .name = "bash", .started_ms = 100 } });
    var progress: p.BatchProgress = .{ .id = 42, .index = 2, .command = "child C", .total = 6, .phase = .running, .started_ms = 200 };
    try emitToolUi(&ui, .{ .batch_progress = progress });
    progress.index = 0;
    progress.command = "child A";
    progress.started_ms = 210;
    try emitToolUi(&ui, .{ .batch_progress = progress });
    progress.index = 2;
    progress.command = "child C";
    progress.phase = .failed;
    progress.duration_ms = 37;
    progress.exit_code = 19;
    try emitToolUi(&ui, .{ .batch_progress = progress });
    progress.id += 1;
    progress.index = 1;
    try emitToolUi(&ui, .{ .batch_progress = progress }); // stale/unrelated parent
    ui.clock_ms = 237;
    const live = ui.active_tool.?.caption.batch.?.rows;
    try t.expect(live[0].phase == .running and live[0].started_ms == 210);
    try t.expect(live[1].phase == .queued and live[1].started_ms == null);
    try t.expect(live[2].phase == .failed and live[2].exit_code == 19 and live[2].duration_ms == 37);
    try replayToolFrame(&ui, &screen);
    try t.expect(screen.visible("1/6 finished") and screen.visible("137ms"));
    try t.expect(screen.visible("second") and screen.visible("third") and !screen.visible("first"));
    try t.expect(screen.visible("child A") and screen.visible("child F") and screen.visible("exit 19"));
    try expectAdjacentRows(&screen, "batch_bash", "child A");
    try expectAdjacentRows(&screen, "child B", "child C");
    ui.resize(.{ .rows = 9, .columns = 80 });
    var compact: @import("../tests/regular_screen.zig").Screen = .{ .rows = 9, .columns = 80 };
    try replayToolFrame(&ui, &compact);
    try t.expect(compact.visible("second") and compact.visible("third"));
    try t.expect(compact.visible("child A") and compact.visible("child C") and compact.visible("exit 19"));
    try t.expect(!compact.visible("child B") and !compact.visible("child D"));
    ui.resize(.{ .rows = 24, .columns = 80 });
    screen = .{ .braille_cell = '*' };
    try replayToolFrame(&ui, &screen);
    try t.expectEqual(6, screen.count("child "));
    try emitToolUi(&ui, .{ .tool_result = .{ .id = 42, .name = "bash", .result = .{ .text = "clipped body", .is_error = true, .duration_ms = 161 } } });
    try t.expectEqual(@as(usize, 3), ui.stage_len);
    const record_id = ui.stage_ids[2];
    const completed = &ui.records.items[ui.record_index.get(record_id).?];
    try t.expect(completed.tool_number == 4 and completed.batch.?.rows.len == 6 and completed.failure_reason == null);
    try completed.layout(t.allocator, 80);
    try t.expectEqual(@as(usize, 1), completed.lines.len);
    try t.expect(completed.batch.?.rows[2].phase == .failed and completed.batch.?.rows[2].exit_code == 19);
    for ([_][]const u8{ "later1", "later2" }) |label| try ui.toolCompleted(null, .{ .kind = .bash, .label = label }, .{ .text = "" }, false);
    try replayToolFrame(&ui, &screen);
    try t.expect(screen.count("batch_bash  failed") == 1 and screen.count("child ") == 6 and screen.count("later1") == 1 and screen.count("later2") == 1);
    try t.expect(screen.visible("exit 19") and !screen.visible("clipped body"));
    try ui.toolCompleted(null, .{ .kind = .bash, .label = "later3" }, .{ .text = "" }, false);
    try replayToolFrame(&ui, &screen);
    try t.expect(!screen.visible("Earlier") and !screen.visible("#4"));
    try t.expect(screen.count("batch_bash") == 0 and screen.count("child ") == 0 and screen.visible("later3"));
    try t.expect(!ui.record_index.contains(record_id));
    try ui.applyEvent(.{ .finished = .{ .status = .success } }, false, true);
    try replayToolFrame(&ui, &screen);
    try t.expect(!ui.record_index.contains(record_id));
    try t.expect(screen.count("batch_bash") == 0 and screen.count("child ") == 0);
}

test "batch bash group fits a short terminal and retires after one visible summary" {
    const t = std.testing;
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.size = .{ .rows = 8, .columns = 58 };
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .rows = 8, .columns = 58 };
    // Missing canonical metadata: typed progress identifies the parent, and
    // a terminal arrival order different from submission must not move a row.
    try ui.applyEvent(.{ .tool_started = .{ .id = 5, .name = "bash" } }, false, true);
    for (0..20) |n| {
        const i: u8 = @intCast(19 - n);
        var buf: [16]u8 = undefined;
        const label = try std.fmt.bufPrint(&buf, "member-{d:0>2}", .{i});
        try ui.applyEvent(.{ .batch_progress = .{ .id = 5, .index = i, .total = 20, .command = label, .phase = .succeeded, .duration_ms = i, .exit_code = 0 } }, false, true);
    }
    try ui.applyEvent(.{ .tool_result = .{ .id = 5, .name = "bash", .result = .{ .text = "{}" } } }, false, true);
    try replayToolFrame(&ui, &screen);
    try t.expect(screen.visible("batch_bash") and screen.visible("20/20") and screen.visible("member-00"));
    try t.expect(!screen.visible("member-19"));
    try t.expect(ui.records.items[0].delivery_complete);
    try ui.applyEvent(.{ .finished = .{ .status = .success } }, false, true);
    try replayToolFrame(&ui, &screen);
    try t.expect(screen.count("batch_bash") == 0 and screen.count("member-") == 0);
}

test "batch bash group leaves paging to overflowing tasks after a complete frame" {
    const t = std.testing;
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(t.allocator, t.io, &cancel);
    defer bridge.deinit();
    var fake: FakeRemote = .{};
    var tasks: [14]subagent_status.Row = @splat(.{ .name = .from("helper"), .phase = .completed });
    for (&tasks, 1..) |*task_, id| task_.id = id;
    fake.snapshot.tasks.rows = tasks[0..1];
    var ui = remoteUi(&fake, &bridge, &cancel);
    defer ui.deinit();
    ui.size = .{ .rows = 10, .columns = 58 };
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .rows = 10, .columns = 58 };
    try ui.applyEvent(.{ .tool_started = .{ .id = 5, .name = "bash" } }, false, true);
    for (0..20) |i| {
        var buf: [16]u8 = undefined;
        const cmd = try std.fmt.bufPrint(&buf, "member-{d:0>2}", .{i});
        try ui.applyEvent(.{ .batch_progress = .{ .id = 5, .index = @intCast(i), .total = 20, .command = cmd, .phase = .succeeded } }, false, true);
    }
    try ui.applyEvent(.{ .tool_result = .{ .id = 5, .name = "bash", .result = .{ .text = "{}" } } }, false, true);
    ui.admitDelivery(9, 1);
    try ui.draw();
    ui.frame_offset = 1;
    try Ui.key(&ui, .page_up);
    try t.expect(!ui.records.items[0].delivery_complete);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    try t.expect(screen.visible("batch_bash") and screen.visible("member-00") and screen.visible("#1 helper"));
    try t.expect(ui.records.items[0].delivery_complete);
    fake.snapshot.tasks.rows = &tasks;
    try Ui.key(&ui, .page_down);
    try t.expect(ui.task_top == 0);
    try replayToolFrame(&ui, &screen);
    try t.expect(ui.staged_band.shown < tasks.len);
    try Ui.key(&ui, .page_down);
    try t.expect(ui.task_top != 0);
}

test "batch bash group shows one safety header and retains unstarted facts live and restored" {
    const t = std.testing;
    const blocks = [_]p.Block{.{ .tool_call = .{ .id = "b", .name = "bash", .arguments =
        \\{"commands":[{"command":"same"},{"command":"same"},{"command":"last"}]}
    } }};
    for ([_][]const u8{
        "{\"operation\":\"bash_prepare\",\"error\":\"HighRiskBatch\",\"blocked_index\":2,\"risk\":\"sensitive_write\"}",
        "{\"operation\":\"bash_prepare\",\"error\":\"HighRiskBatch\"}",
    }, 0..) |body, i| {
        for ([_]bool{ false, true }) |restored| {
            var harness: UiFixture = .{};
            var ui = harness.init(null);
            defer harness.deinit(&ui);
            if (restored) {
                const projected = try @import("../util/batch_display.zig").project(t.allocator, body);
                defer t.allocator.free(projected);
                try ui.applyEvent(.{ .assistant_committed = &blocks }, false, true);
                try ui.applyNumberedEvent(.{ .tool_result = .{ .id = 1, .name = "bash", .result = .{ .text = projected, .is_error = true } } }, false, true, 1);
            } else {
                try emitToolUi(&ui, .{ .assistant_committed = &blocks });
                try emitToolUi(&ui, .{ .tool_result = .{ .id = 1, .name = "bash", .result = .{ .text = body, .is_error = true } } });
            }
            const record = &ui.records.items[0];
            try record.layout(t.allocator, 100);
            try t.expect(record.tool_number == 1 and record.lines.len == 1);
            try t.expect(std.mem.startsWith(u8, record.lines[0], "#1 " ++ theme.failure ++ "✗ "));
            const label: []const u8 = if (i == 0) "command 2 blocked for safety: sensitive path modification" else "blocked for safety: high-risk batch";
            try t.expect(std.mem.find(u8, record.lines[0], label) != null);
            if (i != 0) try t.expect(std.mem.find(u8, record.lines[0], "command ") == null);
            for (record.batch.?.rows) |row| try t.expect(row.not_started);
            try record.layout(t.allocator, 40);
            if (i == 0) try t.expect(std.mem.find(u8, record.lines[0], "command 2 blocked") != null);
        }
    }
}

test "tool diagnostics preserve batch validation and interruption receipts live and restored" {
    const t = std.testing;
    const blocks = [_]p.Block{.{ .tool_call = .{ .id = "b", .name = "bash", .arguments =
        \\{"commands":[{"command":"first","timeout_ms":0},{"command":"second"}]}
    } }};
    for ([_][3][]const u8{
        .{ "{\"operation\":\"bash_prepare\",\"error\":\"InvalidCommandTimeout\"}", "InvalidCommandTimeout", "not started" },
        .{ p.ToolResult.not_started, "not started", "not started" },
        .{ p.ToolResult.result_unknown, "result unknown", "unreported" },
    }, 0..) |row, i| {
        for ([_]bool{ true, false }) |replay| {
            var harness: UiFixture = .{};
            var ui = harness.init(null);
            defer harness.deinit(&ui);
            const projected = if (replay) try @import("../util/batch_display.zig").project(t.allocator, row[0]) else null;
            defer if (projected) |owned| t.allocator.free(owned);
            try ui.applyEvent(.{ .assistant_committed = &blocks }, false, true);
            try ui.applyEvent(.{ .tool_result = .{ .id = 1, .name = "bash", .result = .{ .text = projected orelse row[0], .is_error = true, .canceled = i != 0 } } }, false, true);
            const record = &ui.records.items[0];
            try record.layout(t.allocator, 100);
            try t.expect(record.lines.len == 1 and std.mem.find(u8, record.lines[0], row[1]) != null);
            for (record.batch.?.rows, 0..) |child, index| {
                const line = try presentation.batchChild(t.allocator, child, index, 80, null);
                defer t.allocator.free(line);
                try t.expect(std.mem.find(u8, line, row[2]) != null);
            }
        }
    }
}

test "batch bash group only interprets safety rejection for an intact failed execution" {
    const t = std.testing;
    const body = "{\"operation\":\"bash_prepare\",\"error\":\"HighRiskBatch\"}";
    const blocks = [_]p.Block{.{ .tool_call = .{ .id = "b", .name = "bash", .arguments = "{\"commands\":[{\"command\":\"HighRiskBatch\"}]}" } }};
    for ([_]struct { result: r.Execution, clipped: bool = false, label: []const u8 = "unreported" }{
        .{ .result = .{ .text = body } },
        .{ .result = .{ .text = body, .is_error = true, .truncated = true } },
        .{ .result = .{ .text = body, .is_error = true }, .clipped = true },
        .{ .result = .{ .text = body, .is_error = true, .denied = true }, .label = "skipped" },
        .{ .result = .{ .text = body, .is_error = true, .canceled = true } },
        .{ .result = .{ .text = body, .is_error = true, .cleanup_failed = true } },
        .{ .result = .{ .text = "{\"stdout\":\"HighRiskBatch\",\"exit_code\":2}", .is_error = true } },
        .{ .result = .{ .text = "{\"operation\":\"bash_prepare\",\"error\":\"InvalidCommandTimeout\",\"stdout\":\"private\"}", .is_error = true } },
        .{ .result = .{ .text = "{\"operation\":\"bash_prepare\",\"error\":\"InvalidCommandTimeout\"}", .is_error = true, .duration_ms = 1 } },
        .{ .result = .{ .text = "{\"operation\":\"bash_prepare\",\"error\":\"NotAHostError\"}", .is_error = true } },
    }) |case| {
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        try ui.applyEvent(.{ .assistant_committed = &blocks }, false, true);
        try ui.applyEvent(.{ .tool_result = .{ .id = 1, .name = "bash", .result = case.result } }, case.clipped, true);
        const record = &ui.records.items[0];
        try record.layout(t.allocator, 80);
        try t.expect(record.batch.?.rejection == null and !record.batch.?.rows[0].not_started);
        const child = try presentation.batchChild(t.allocator, record.batch.?.rows[0], 0, 80, null);
        defer t.allocator.free(child);
        try t.expect(std.mem.find(u8, child, case.label) != null);
    }
}

test "batch bash group restores one-child canonical result without renaming ordinary bash" {
    const t = std.testing;
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    const blocks = [_]p.Block{
        .{ .tool_call = .{ .id = "b", .name = "bash", .arguments = "{\"commands\":[{\"command\":\"设备🛰\\nstatus\"}]}" } },
        .{ .tool_call = .{ .id = "s", .name = "bash", .arguments = "{\"command\":\"echo batch_bash\"}" } },
    };
    try ui.applyEvent(.{ .assistant_committed = &blocks }, false, true);
    try ui.applyEvent(.{ .tool_result = .{ .id = 1, .name = "bash", .result = .{ .text = "{\"commands\":[{\"index\":1,\"command\":\"设备🛰\\nstatus\",\"failed\":false,\"exit_code\":0,\"duration_ms\":73}]}" } } }, false, true);
    // A command containing batch-like words is still a single bash, even if
    // an inconsistent progress event arrives with the same host id.
    try ui.applyEvent(.{ .tool_started = .{ .id = 2, .name = "bash" } }, false, true);
    try ui.applyEvent(.{ .batch_progress = .{ .id = 2, .index = 0, .total = 1, .command = "echo batch_bash", .phase = .queued } }, false, true);
    try t.expect(ui.active_tool.?.caption.batch == null);
    try ui.applyEvent(.{ .tool_result = .{ .id = 2, .name = "bash", .result = .{ .text = "{}" } } }, false, true);
    const batch = &ui.records.items[0];
    const row = batch.batch.?.rows[0];
    try t.expect(row.phase == .succeeded and row.exit_code == 0 and row.duration_ms == 73);
    try t.expectEqualStrings("设备🛰 status", row.command);
    try t.expect(ui.records.items[1].batch == null and ui.records.items[1].tool_number == 2);
    for (1..40) |width| {
        try batch.layout(t.allocator, width);
        try t.expectEqual(@as(usize, 1), batch.lines.len);
        for (batch.lines) |line| try t.expect(std.unicode.utf8ValidateSlice(line));
    }
}

test "rolling tool stage bounds mixed successes and failures in arrival order" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    for (0..12) |i| {
        try ui.toolCompleted(null, .{ .kind = .read, .label = "test" }, .{ .text = "IsDir", .is_error = i % 2 == 0 }, false);
        try std.testing.expectEqual(@min(i + 1, 3), ui.stageCount());
        try std.testing.expectEqual(ui.stageCount(), ui.records.items.len);
        for (ui.records.items, 0..) |row, n| try std.testing.expectEqual(i + 2 - ui.stageCount() + n, row.tool_number);
    }
    try ui.applyEvent(.{ .finished = .{ .status = .success } }, false, true);
    try std.testing.expectEqual(0, ui.records.items.len);
}

test "every slash command card leaves one blank row before the first tool only" {
    const Command = @import("../app/slash_history.zig").Command;
    for (std.meta.tags(Command)) |command| for ([_]bool{ false, true }) |draw_command_first| {
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        var screen: @import("../tests/regular_screen.zig").Screen = .{};
        ui.recordSlash(command);
        if (draw_command_first) try replayToolFrame(&ui, &screen);
        try ui.toolCompleted(null, .{ .kind = .bash, .label = "first-command" }, .{ .text = "" }, false);
        try ui.toolCompleted(null, .{ .kind = .bash, .label = "second-command" }, .{ .text = "" }, false);
        try replayToolFrame(&ui, &screen);
        try expectBlankBetween(&screen, command.label(), "first-command");
        try expectAdjacentRows(&screen, "first-command", "second-command");
        try ui.applyEvent(.{ .finished = .{ .status = .success } }, false, true);
        try replayToolFrame(&ui, &screen);
        try std.testing.expect(!screen.visible("first-command") and !screen.visible("second-command"));
    };
}

test "a tool failure is visible until replaced by three newer calls" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try ui.toolCompleted(null, .{ .kind = .read, .label = "missing" }, .{ .text = "IsDir", .is_error = true }, false);
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(screen.visible("IsDir"));
    for (0..100) |_| try ui.toolCompleted(null, .{ .kind = .read, .label = "ok" }, .{ .text = "" }, false);
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(!screen.visible("IsDir") and ui.stageCount() == 3);
}

test "rolling tool stage bounds long failure runs and keeps context and input" {
    const t = std.testing;
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.size = .{ .rows = 12, .columns = 40 };
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .rows = 12, .columns = 40 };
    _ = try ui.add(.user, "prior-context");
    _ = try ui.editor.insert("keep-input");
    try replayToolFrame(&ui, &screen);
    const caption: presentation.Caption = .{ .kind = .read, .label = "staged" };
    for (0..120) |_| try ui.toolCompleted(null, caption, .{ .text = "IsDir", .is_error = true }, false);
    const before = ui.draw_record_visits;
    try ui.draw();
    try t.expect(ui.frame_records.len <= ui.size.rows);
    try t.expect(ui.draw_record_visits - before <= ui.size.rows);
    try t.expectEqual(@as(usize, 4), ui.records.items.len);
    const newest = &ui.records.items[3];
    for (ui.frame_records) |entry| {
        if (entry.record_id != newest.id) continue;
        try t.expect(entry.tail_rows == 2 and entry.visible_complete);
        break;
    } else return error.MissingNewestFailure;
    ui.frame_offset = 1;
    ui.finishFrame();
    try t.expect(!newest.delivery_complete);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    try t.expect(newest.delivery_complete and ui.records.items[1].delivery_complete);
    try t.expectEqual(@as(usize, 3), screen.count("staged"));
    try t.expect(!screen.visible("#1 ") and screen.visible("prior-context") and screen.visible("keep-input"));
}

test "rolling tool stage replacement owns or rolls back every allocation" {
    var backing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(backing.allocator(), stageRolloverAllocationScenario, .{});
}

test "denial is one warning tool row without a separate reason or literal output" {
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |local| {
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        try ui.applyEvent(.{ .tool_result = .{ .id = 12, .name = "bash", .local = local, .result = .{ .is_error = true, .denied = true, .text = "private refusal detail" } } }, false, true);
        try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
        const row = &ui.records.items[0];
        try row.layout(a, 80);
        try std.testing.expectEqual(@as(usize, 1), row.lines.len);
        try std.testing.expect(std.mem.find(u8, row.lines[0], theme.warning ++ "!") != null);
        try std.testing.expect(std.mem.find(u8, row.lines[0], theme.warning ++ " bash") != null);
        try std.testing.expect(std.mem.find(u8, row.lines[0], "private refusal detail") == null);
    }
}

test "cleanup failure survives cancellation" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    try ui.toolCompleted(null, .{ .kind = .bash, .label = "original" }, .{ .text = "private", .is_error = true, .canceled = true, .cleanup_failed = true }, false);
    try std.testing.expectEqualStrings("cleanup failed", ui.records.items[0].failure_reason.?);
    try ui.applyEvent(.{ .finished = .{ .status = .canceled } }, false, true);
    try std.testing.expectEqualStrings("cleanup failed", ui.records.items[0].failure_reason.?);
}

test "rolling tool stage retires previous calls across text and keeps the canceled action" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try ui.applyEvent(.{ .assistant_committed = &.{.{ .text = "phase-intro" }} }, false, true);
    for ([_][]const u8{ "first.txt", "failed.txt", "third.txt", "fourth.txt", "fifth.txt", "sixth.txt" }, 0..) |path, i| {
        const caption: presentation.Caption = .{ .kind = .read, .label = path };
        try ui.toolCompleted(null, caption, .{ .text = if (i == 1) "FileNotFound" else "private result", .is_error = i == 1 }, false);
        try replayToolFrame(&ui, &screen);
        try std.testing.expectEqual(@min(i + 1, 3), ui.stageCount());
        try std.testing.expectEqual(1 + ui.stageCount(), ui.records.items.len);
        try std.testing.expect(!ui.records.items[ui.records.items.len - 1].output);
        try std.testing.expect(!screen.visible("private result"));
    }
    try std.testing.expect(!screen.visible("failed.txt") and !screen.visible("FileNotFound"));
    try std.testing.expect(!screen.visible("third.txt") and screen.visible("fourth.txt") and screen.visible("fifth.txt") and screen.visible("sixth.txt"));
    try ui.applyEvent(.{ .tool_started = .{ .id = 7, .name = "running_tool" } }, false, true);
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(screen.visible("running_tool") and !screen.visible("failed.txt") and screen.visible("sixth.txt"));
    try std.testing.expect(!screen.visible("fourth.txt") and screen.visible("fifth.txt"));
    try ui.applyEvent(.{ .tool_result = .{ .id = 7, .name = "running_tool", .result = .{ .text = "private result" } } }, false, true);
    try ui.applyEvent(.{ .text = "next" }, false, true);
    try ui.applyEvent(.{ .text = " phase" }, false, true);
    try ui.applyEvent(.{ .assistant_committed = &.{.{ .text = "next phase" }} }, false, true);
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(@as(usize, 2), ui.records.items.len);
    try std.testing.expectEqual(@as(usize, 0), ui.stageCount());
    try std.testing.expect(ui.records.items[1].output);
    try ui.toolCompleted(null, .{ .kind = .read, .label = "last.txt" }, .{ .text = "", .canceled = true }, false);
    try ui.applyEvent(.{ .finished = .{ .status = .canceled } }, false, true);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "failed.txt") == null);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(usize, 1), screen.count("last.txt"));
    try std.testing.expectEqual(@as(usize, 0), screen.count("failed.txt"));
    try std.testing.expectEqual(@as(usize, 0), ui.stageCount());
    try std.testing.expect(ui.records.items[2].output);
}
test "sequential tools stay contiguous and disappear before the final reply" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    for ([_][]const u8{ "one.txt", "two.txt", "three.txt" }) |path| {
        const args = try std.fmt.allocPrint(std.testing.allocator, "{{\"path\":\"{s}\"}}", .{path});
        defer std.testing.allocator.free(args);
        const call = try shared.tools.Call.init(std.testing.allocator, "read_file", args);
        defer call.deinit(std.testing.allocator);
        const caption = try presentation.fromCall(std.testing.allocator, call);
        defer caption.deinit(std.testing.allocator);
        try ui.toolCompleted(null, caption, .{ .text = "hidden-result", .file_stats = .{ .read = 1 } }, false);
        try ui.draw();
        try screen.replay(ui.frame);
        try std.testing.expectEqual(@as(usize, 1), screen.count(path));
        try std.testing.expect(screen.visible(path));
        try std.testing.expectEqual(screen.rows - 1, screen.row);
        testAcknowledgeFullFrame(&ui);
    }
    try expectAdjacentRows(&screen, "one.txt", "two.txt");
    try expectAdjacentRows(&screen, "two.txt", "three.txt");
    try ui.replaceCommitted(&.{.{ .text = "answer-body" }}, false, true);
    try replayToolFrame(&ui, &screen);
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(@as(usize, 1), screen.count("answer-body"));
    for ([_][]const u8{ "one.txt", "two.txt", "three.txt" }) |path| try std.testing.expectEqual(@as(usize, 0), screen.count(path));
}

test "configured effort colors idle prefix before reasoning but never the busy marker" {
    const Owner = struct {
        effort: shared.ReasoningEffort,
        fn current(raw: *anyopaque) Connection.State {
            const self: *@This() = @ptrCast(@alignCast(raw));
            var state = FixtureConnection.current(raw);
            state.reasoning_effort = self.effort;
            return state;
        }
    };
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var owner: Owner = .{ .effort = .high };
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    ui.connection = .{ .context = &owner, .current_fn = Owner.current, .configure_fn = FixtureConnection.configure };
    _ = try ui.editor.insert("input-default");
    // Idle startup, without any delta or mutable Runtime reads.
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, (comptime theme.effortColor(.high)) ++ "fixture" ++ theme.reset) != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, theme.reset ++ " input-default") != null);
    testAcknowledgeFullFrame(&ui);
    ui.mode = .calling_model;
    ui.display.reset();
    ui.display.observe(.{ .state = .calling_model }, 0);
    // Sample distinct spinner glyphs so an identical frame can skip repaint.
    for ([_]u64{ 1100, 3100, 9160 }) |now| {
        ui.clock_ms = now;
        try ui.draw();
        const marker = try std.fmt.allocPrint(std.testing.allocator, "{s}{s}{s} input-default", .{ theme.command_pulse[(now / 80) % theme.command_pulse.len], activity.spinner(now), theme.reset });
        defer std.testing.allocator.free(marker);
        try std.testing.expect(std.mem.find(u8, ui.frame, marker) != null);
        // Waiting for the first token keeps the static effort colour: only the
        // busy marker animates, never the model label.
        const idle_label = try std.fmt.allocPrint(std.testing.allocator, "{s}fixture", .{theme.effortColor(.high)});
        defer std.testing.allocator.free(idle_label);
        try std.testing.expect(std.mem.find(u8, ui.frame, idle_label) != null);
        for (theme.model_flow) |shade| {
            const flowing = try std.fmt.allocPrint(std.testing.allocator, "{s}f", .{shade});
            defer std.testing.allocator.free(flowing);
            try std.testing.expect(std.mem.find(u8, ui.frame, flowing) == null);
        }
        testAcknowledgeFullFrame(&ui);
    }
    // A real delta starts the flow and inter-chunk gaps keep it: the call is
    // still producing output even when one frame arrives with no new bytes.
    ui.clock_ms = 9200;
    ui.display.observe(.{ .text = "token" }, 9200);
    try ui.draw();
    const palette = theme.modelPalette(ui.display.view(ui.clock_ms).rate_band);
    try std.testing.expect(std.mem.find(u8, ui.frame, palette[@intCast(ui.fast_step % palette.len)]) != null);
    testAcknowledgeFullFrame(&ui);
    ui.clock_ms = 12_000;
    try ui.draw();
    const later_palette = theme.modelPalette(ui.display.view(ui.clock_ms).rate_band);
    try std.testing.expect(std.mem.find(u8, ui.frame, later_palette[@intCast(ui.fast_step % later_palette.len)]) != null);
    testAcknowledgeFullFrame(&ui);
    // The call ending silences the animation immediately, including for tools.
    ui.display.finish(.{ .status = .success });
    try ui.draw();
    for (theme.model_flow) |shade| {
        const flowing = try std.fmt.allocPrint(std.testing.allocator, "{s}f", .{shade});
        defer std.testing.allocator.free(flowing);
        try std.testing.expect(std.mem.find(u8, ui.frame, flowing) == null);
    }
    const idle_label = try std.fmt.allocPrint(std.testing.allocator, "{s}fixture", .{theme.effortColor(.high)});
    defer std.testing.allocator.free(idle_label);
    try std.testing.expect(std.mem.find(u8, ui.frame, idle_label) != null);
    testAcknowledgeFullFrame(&ui);
    ui.display.observe(.{ .reasoning = "late thought" }, 9100);
    ui.display.finish(.{ .status = .success });
    ui.mode = null;
    owner.effort = .low;
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, (comptime theme.effortColor(.low)) ++ "fixture" ++ theme.reset) != null);
    testAcknowledgeFullFrame(&ui);
    owner.effort = .unspecified;
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "\x1b[1mfixture" ++ theme.reset) != null);
    testAcknowledgeFullFrame(&ui);
}
test "composer frame keeps context occupancy colors static while model and spinner animate" {
    for ([_]bool{ false, true }) |busy| {
        for ([_]u64{ 0, 25, 80, 95 }) |tokens| {
            var harness: UiFixture = .{};
            var ui = harness.init(null);
            defer harness.deinit(&ui);
            const Project = struct {
                fn current(raw: *anyopaque) Connection.State {
                    var state = FixtureConnection.configuredCurrent(raw);
                    state.project_dir = "/test/abcdefghij";
                    return state;
                }
            };
            ui.connection.current_fn = Project.current;
            ui.display.observe(.{ .context_snapshot = .{ .tokens = tokens, .limit = 100, .estimated = tokens } }, 0);
            if (busy) ui.mode = .calling_model;
            ui.clock_ms = 80;
            _ = try ui.editor.insert("default-input");
            try ui.draw();
            // Only the percentage changes color. The directory stays neutral.
            const block: []const u8 = switch (tokens) {
                0 => "\x1b[38;2;204;208;210m:0%",
                25 => "\x1b[38;2;204;208;210m:25%",
                80 => "\x1b[38;2;215;135;135m:80%",
                95 => "\x1b[38;2;215;135;135m:95%",
                else => unreachable,
            };
            const marker: []const u8 = if (busy) theme.command_pulse[1] ++ "⠙" else theme.prompt_marker ++ ">";
            const suffix = try std.mem.concat(std.testing.allocator, u8, &.{ "@abcdefghij", block, if (busy) " " else "", theme.reset, "\x1b[1m", marker, theme.reset, " default-input" });
            defer std.testing.allocator.free(suffix);
            try std.testing.expect(std.mem.find(u8, ui.frame, suffix) != null);
            var screen: @import("../tests/regular_screen.zig").Screen = .{};
            try screen.replay(ui.frame);
            var buf: [64]u8 = undefined;
            const row = try std.fmt.bufPrint(&buf, "fixture@abcdefghij:{d}%{s} default-input", .{ tokens, if (busy) " ~" else ">" });
            try std.testing.expect(std.mem.startsWith(u8, &screen.grid[screen.row], row));
            try std.testing.expectEqual(row.len, screen.col);
            testAcknowledgeFullFrame(&ui);
        }
    }
}
test "pending restored history stays visible with an unmatched tool result and unavailable service" {
    try text.initLocale();
    var fixture = SelectionFixture{ .settings_notice = .init(.capability_pending, "Thinking setting not applied. Supported levels unknown.") };
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    try replayMessages(&ui, std.testing.allocator, &.{
        .{ .role = .user, .blocks = &.{.{ .text = "retained question" }} },
        .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "absent-call", .text = "retained result" } }} },
        .{ .role = .assistant, .blocks = &.{.{ .text = "retained answer" }} },
    });
    const count = ui.records.items.len;
    try std.testing.expect(count >= 2);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings(fixture.settings_notice.?.text, try ui.hint(arena.allocator(), ui.connection.current()));
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("new question\r", sink);
    try std.testing.expect(!ui.busy);
    try std.testing.expectEqual(count + 1, ui.records.items.len);
    try std.testing.expectEqual(NoticeLevel.failure, ui.records.items[count].notice_level);
    try std.testing.expect(ui.future == null and !ui.busy and ui.prompt == null);
    try std.testing.expectEqualStrings("retained answer", ui.records.items[count - 1].body.items);
    try std.testing.expectEqual(@as(usize, 1), ui.input_history.entries.items.len);
    try std.testing.expectEqualStrings("retained question", ui.input_history.entries.items[0]);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "retained answer") != null);
}
test "legacy reported usage setting does not alter the typed composer or cursor" {
    try text.initLocale();
    var fixture: SelectionFixture = .{ .available = true, .report_usage = true };
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("typed", sink);
    try ui.draw();
    try std.testing.expectEqualStrings("typed", ui.editor.bytes.items);
    try std.testing.expectEqual(@as(usize, 5), ui.editor.cursor);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try screen.replay(ui.frame);
    const prompt = "fixture-old@?:3%> typed";
    try std.testing.expect(std.mem.startsWith(u8, &screen.grid[screen.row], prompt));
    try std.testing.expectEqual(prompt.len, screen.col);
    try std.testing.expect(!screen.visible("Context:") and !screen.visible("3.1%"));
}

test "live activity rolls off old calls, highlights one result and keeps only the phase report" {
    const t = std.testing;
    var fixture: UiFixture = .{};
    var ui = fixture.init(null);
    defer fixture.deinit(&ui);
    ui.busy = true;
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    _ = try ui.add(.user, "fix layout");
    _ = try ui.editor.insert("my draft");
    for (0..3) |_| try ui.toolCompleted(null, .{ .kind = .read, .label = "early.zig" }, .{
        .text = "private-read",
        .file_stats = .{ .read = 12 },
    }, false);
    try emitToolUi(&ui, .{ .assistant_committed = &.{
        .{ .text = "Fix the cursor." },
        .{ .tool_call = .{ .id = "e", .name = "edit_file", .arguments =
        \\{"path":"layout.zig","edits":[{"old_text":"private-old","new_text":"private-new"}]}
        } },
    } });
    const edit = @import("../util/tool_observations.zig").Edit.init("const x = 1;", "const x = 2;").?;
    try emitToolUi(&ui, .{ .tool_result = .{ .id = 4, .name = "edit_file", .result = .{
        .text = "private-result",
        .file_stats = .{ .changes = .{ .modified = 1 } },
        .edit_preview = edit,
    } } });
    try ui.toolCompleted(null, .{ .kind = .bash, .label = "git diff --check" }, .{ .text = "" }, false);
    try emitToolUi(&ui, .{ .tool_started = .{ .id = 6, .name = "bash" } });
    try replayToolFrame(&ui, &screen);
    try t.expect(!screen.visible("Earlier") and !screen.visible("36 lines") and screen.visible("Fix the cursor."));
    try t.expect(!screen.visible("Recent calls"));
    try t.expect(screen.visible("- const x = 1;") and screen.visible("+ const x = 2;"));
    try t.expect(!screen.visible("early.zig") and !screen.visible("private"));
    try expectAdjacentRows(&screen, "layout.zig", "- const x");
    try expectAdjacentRows(&screen, "+ const x", "git diff");
    const list = try @import("../core/todo.zig").List.from(&.{.{ .content = "verify cursor", .status = .in_progress }});
    _ = ui.todo_panel.observe(&list, 0, true);
    try replayToolFrame(&ui, &screen);
    try t.expect(screen.visible("Fix the cursor.") and screen.visible("verify cursor") and screen.visible("+ const x"));
    ui.todo_panel = .{};
    try emitToolUi(&ui, .{ .tool_result = .{ .id = 6, .name = "bash", .result = .{ .text = "private", .test_passed = true } } });
    try replayToolFrame(&ui, &screen);
    try t.expect(screen.visible("Test command passed") and !screen.visible("const x") and screen.visible("Fix the cursor."));
    try ui.applyEvent(.{ .finished = .{ .status = .success } }, false, true);
    ui.busy = false;
    try replayToolFrame(&ui, &screen);
    try t.expect(!screen.visible("Test command") and screen.visible("Fix the cursor.") and !screen.visible("layout.zig"));
    try t.expectEqual(0, ui.stage_reports.rows.items.len);
    try t.expect(ui.stage_highlight == null);
    try t.expectEqualStrings("my draft", ui.editor.bytes.items);
}

test "live activity omits older groups and drops optional rows first in compact layouts" {
    const t = std.testing;
    for ([_]struct { columns: usize = 80, rows: usize = 24, detailed: bool = true, expanded: bool = false }{
        .{ .expanded = true }, .{ .columns = 40 }, .{ .rows = 9 }, .{ .detailed = false },
    }) |size| {
        var fixture: UiFixture = .{};
        var ui = fixture.init(null);
        defer fixture.deinit(&ui);
        ui.size = .{ .columns = size.columns, .rows = size.rows };
        ui.connection.display.detailed = size.detailed;
        var screen: @import("../tests/regular_screen.zig").Screen = .{ .columns = size.columns, .rows = size.rows };
        for ([_]shared.tools.Kind{ .bash, .read, .edit, .edit, .read, .read }) |kind|
            try ui.toolCompleted(null, .{ .kind = kind, .label = "early" }, .{ .text = "" }, false);
        try ui.toolCompleted(null, .{ .kind = .bash, .label = "rg pattern" }, .{ .text = "private", .search_count = 7 }, false);
        try replayToolFrame(&ui, &screen);
        try t.expect(ui.stage_reports.rows.items.len == 0 and ui.stageCount() == 3);
        try t.expect(screen.visible("rg pattern") and !screen.visible("private"));
        try t.expectEqual(size.expanded, screen.visible("7 matching lines"));
        try t.expect(!screen.visible("#4") and !screen.visible("Earlier") and !screen.visible("Recent calls"));
        try t.expect(!screen.visible("#1"));
        try ui.toolCompleted(null, .{ .kind = .bash, .label = "pytest" }, .{ .is_error = true, .test_passed = false, .text =
            \\{"exit_code":1,"stderr":"private"}
        }, false);
        try replayToolFrame(&ui, &screen);
        try t.expect(screen.visible("exit 1") and !screen.visible("7 matching lines") and !screen.visible("private"));
        try t.expectEqual(size.detailed, screen.visible("Test command failed"));
        try ui.applyEvent(.{ .finished = .{ .status = .failed } }, false, true);
        try t.expect(ui.stage_reports.rows.items.len == 0 and ui.stage_highlight == null);
        try t.expectEqual(1, ui.records.items.len);
    }
}

test "live activity waits on the request clock without moving the editor" {
    const t = std.testing;
    var fixture: UiFixture = .{};
    var ui = fixture.init(null);
    defer fixture.deinit(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    ui.busy = true;
    ui.connection.current_fn = FixtureConnection.configuredCurrent;
    ui.connection.display.animations = false;
    _ = try ui.add(.user, "please check");
    ui.clock_ms = 1000;
    ui.display.meter.beginCall();
    ui.response_wait_started_ms = ui.clock_ms;
    try replayToolFrame(&ui, &screen);
    try t.expect(screen.visible("Waiting for response") and !screen.visible("Alt+Enter"));
    const cursor = screen.row;
    ui.clock_ms = 4000;
    try replayToolFrame(&ui, &screen);
    try t.expect(screen.visible("3s") and screen.visible("Alt+Enter"));
    try t.expectEqual(cursor, screen.row);
    try emitToolUi(&ui, .{ .text = "Here" });
    try replayToolFrame(&ui, &screen);
    try t.expect(!screen.visible("Alt+Enter") and ui.response_wait_started_ms == null);
}

test "the latest three calls roll through eight and nine without a folded section" {
    const t = std.testing;
    var fixture: UiFixture = .{};
    var ui = fixture.init(null);
    defer fixture.deinit(&ui);
    ui.busy = true;
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    for (0..2) |_| try ui.toolCompleted(null, .{ .kind = .read, .label = "old.txt" }, .{
        .text = "",
        .file_stats = .{ .read = 18 },
    }, false);
    for ([_][]const u8{ "early1", "early2", "early3", "git status", "git diff" }) |cmd|
        try ui.toolCompleted(null, .{ .kind = .bash, .label = cmd }, .{ .text = "" }, false);
    try emitToolUi(&ui, .{ .tool_started = .{ .id = 801, .name = "bash" } });
    for (0..2) |phase| {
        if (phase == 1) try emitToolUi(&ui, .{ .tool_result = .{ .id = 801, .name = "bash", .result = .{ .text = "" } } });
        try replayToolFrame(&ui, &screen);
        for ([_][]const u8{ "Earlier", "Recent calls", "#1", "#2", "#3", "#4", "#5" }) |old| try t.expect(!screen.visible(old));
        try expectAdjacentRows(&screen, "#6 ~ bash git status", "#7 ~ bash git diff");
        try expectAdjacentRows(&screen, "#7 ~ bash git diff", "#8 ");
        try t.expect(!screen.visible("old.txt") and !screen.visible("early1") and !screen.visible("early3"));
        try t.expectEqual(1, screen.count("#8 "));
    }
    try ui.toolCompleted(null, .{ .kind = .bash, .label = "later" }, .{ .text = "" }, false);
    try replayToolFrame(&ui, &screen);
    try t.expect(!screen.visible("#6") and screen.visible("#9 ~ bash later"));
    try t.expect(!screen.visible("git status") and !screen.visible("#3~#5"));
}

test "simultaneous previews share the rolling window across three digit numbers and withdrawal" {
    const t = std.testing;
    var fixture: UiFixture = .{};
    var ui = fixture.init(null);
    defer fixture.deinit(&ui);
    ui.busy = true;
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    ui.connection.display.detailed = false;
    try ui.stage_reports.add(t.allocator, "Check files", null);
    ui.tool_views.last_number = 96;
    for ([_][]const u8{ "a.txt", "b.txt", "c.txt" }) |file|
        try ui.toolCompleted(null, .{ .kind = .read, .label = file }, .{ .text = "" }, false);
    try emitToolUi(&ui, .{ .tool_views = .{ .generation = 9, .phase = .begin } });
    for ([_][]const u8{ "echo one", "echo two" }, 0..) |command, i| {
        try emitToolUi(&ui, .{ .tool_view = .{
            .key = .{ .generation = 9, .index = i },
            .name = "bash",
            .fields = .{ .command = .{ .text = command } },
        } });
    }
    try replayToolFrame(&ui, &screen);
    try t.expect(!screen.visible("#97 ") and !screen.visible("#98 "));
    try expectAdjacentRows(&screen, "#99 ", "#100 ");
    try expectAdjacentRows(&screen, "#100 ", "#101 ");
    const first = try rowStartingWith(&screen, "#100 ");
    const column = std.mem.find(u8, &screen.grid[first], "echo one").?;
    try t.expectEqual(std.mem.find(u8, &screen.grid[first - 1], "read_file").?, std.mem.find(u8, &screen.grid[first], "bash").?);
    try t.expect(screen.visible("bash echo one"));
    try t.expectEqual(column, std.mem.find(u8, &screen.grid[first + 1], "echo two").?);
    try t.expectEqual(1, screen.count("Check files"));
    try emitToolUi(&ui, .{ .tool_views = .{ .generation = 9, .phase = .discard } });
    try replayToolFrame(&ui, &screen);
    try t.expect(!screen.visible("#100 ") and !screen.visible("#101 "));
    try expectAdjacentRows(&screen, "#97 ", "#98 ");
    try expectAdjacentRows(&screen, "#98 ", "#99 ");
    try t.expectEqual(1, screen.count("Check files"));
}

test "phase reports survive tool rollover, streaming and completion exactly once" {
    const t = std.testing;
    for ([_]bool{ true, false }) |detailed| {
        var fixture: UiFixture = .{};
        var ui = fixture.init(null);
        defer fixture.deinit(&ui);
        ui.busy = true;
        ui.natural_flow = true;
        ui.connection.display.detailed = detailed;
        ui.connection.display.chinese = true;
        var screen: @import("../tests/regular_screen.zig").Screen = .{};
        _ = try ui.add(.user, "test phase reports");
        _ = try ui.editor.insert("unsent");
        const phases = [_][]const u8{ "Trace the issue.", "Update the file.", "Verify the change." };
        for (phases, 0..) |report, i| {
            try emitToolUi(&ui, .{ .text = report });
            try replayToolFrame(&ui, &screen);
            for (phases[0 .. i + 1]) |label| try t.expectEqual(1, screen.count(label));
            try emitToolUi(&ui, .{ .assistant_committed = &.{
                .{ .text = report },
                .{ .tool_call = .{ .id = "check", .name = "bash", .arguments = "{}" } },
            } });
            for (0..3) |_| try ui.toolCompleted(null, .{ .kind = .bash, .label = "check" }, .{ .text = "private" }, false);
            try replayToolFrame(&ui, &screen);
            for (phases[0 .. i + 1]) |label| try t.expectEqual(1, screen.count(label));
            try t.expect(!screen.visible("已折叠") and !screen.visible("最近调用") and !screen.visible("private"));
        }
        try expectAdjacentRows(&screen, phases[0], phases[1]);
        try expectAdjacentRows(&screen, phases[1], phases[2]);
        try expectAdjacentRows(&screen, phases[2], "#1 ");
        try t.expect(!screen.visible("#4") and screen.visible("#2 ") and screen.visible("#3 "));
        try emitToolUi(&ui, .{ .text = "Final answer." });
        try replayToolFrame(&ui, &screen);
        for (phases) |label| try t.expectEqual(1, screen.count(label));
        try t.expectEqual(9, ui.tool_views.last_number);
        try t.expect(!screen.visible("#1 ") and !screen.visible("#3 ") and screen.visible("Final answer."));
        try emitToolUi(&ui, .{ .assistant_committed = &.{.{ .text = "Final answer." }} });
        try replayToolFrame(&ui, &screen);
        for (phases) |label| try t.expectEqual(1, screen.count(label));
        try ui.applyEvent(.{ .finished = .{ .status = .success } }, false, true);
        ui.busy = false;
        try replayToolFrame(&ui, &screen);
        try t.expectEqual(0, ui.stageCount());
        try t.expectEqual(0, ui.stage_reports.rows.items.len);
        for (phases) |label| try t.expectEqual(1, screen.count(label));
        try expectBlankBetween(&screen, phases[2], "Final answer.");
        try t.expectEqual(0, screen.count("#3 "));
        try t.expectEqual(1, screen.count("Final answer."));
        try t.expectEqualStrings("unsent", ui.editor.bytes.items);
    }
}

test "a growing reply can use the whole viewport and its beginning is scrollable before commit" {
    const t = std.testing;
    for ([_]bool{ false, true }) |with_calls| {
        var fixture: UiFixture = .{};
        var ui = fixture.init(null);
        defer fixture.deinit(&ui);
        ui.busy = true;
        ui.natural_flow = true;
        ui.size = .{ .rows = 15, .columns = 80 };
        var screen: @import("../tests/regular_screen.zig").Screen = .{ .rows = 15, .columns = 80 };
        _ = try ui.add(.user, "work");
        _ = try ui.editor.insert("keep draft");
        const phases = [_][]const u8{ "Step A", "Step B", "Step C", "Step D", "Step E", "Step F", "Step G", "Step H" };
        for (phases) |label| {
            try ui.replaceCommitted(&.{ .{ .text = label }, .{ .tool_call = .{ .id = "x", .name = "bash", .arguments = "{}" } } }, false, true);
            if (with_calls) try ui.toolCompleted(null, .{ .kind = .bash, .label = "check" }, .{ .text = "" }, false);
        }
        try replayToolFrame(&ui, &screen);
        for (phases) |label| try t.expect(screen.visible(label));
        const start = "Reply start";
        const mid = "\nline 2\nline 3\nline 4\nline 5\nline 6\nline 7\nline 8";
        const end = "\nline 9\nline 10\nline 11\nline 12\nline 13\nline 14\nline 15\nReply end";
        for ([_][]const u8{ start, mid, end }) |chunk| {
            try emitToolUi(&ui, .{ .text = chunk });
            try replayToolFrame(&ui, &screen);
            try t.expect(!screen.visible("#1 ") and screen.visible("keep draft"));
            if (chunk.len == mid.len) try t.expect(screen.visible("Reply start") and screen.visible("line 8"));
        }
        try t.expect(screen.visible("Reply end"));
        const anchor = screen.row;
        try ui.feedInput("\x1b[5~");
        try replayToolFrame(&ui, &screen);
        try t.expect(screen.visible("Reply start") and screen.visible("Step H"));
        try t.expectEqual(anchor, screen.row);
        try ui.feedInput("\x1b[F");
        try replayToolFrame(&ui, &screen);
        try t.expect(screen.visible("Reply end"));
        try emitToolUi(&ui, .{ .assistant_committed = &.{.{ .text = start ++ mid ++ end }} });
        try ui.applyEvent(.{ .finished = .{ .status = .success } }, false, true);
        ui.busy = false;
        try replayToolFrame(&ui, &screen);
        for (phases) |label| try t.expectEqual(1, screen.count(label));
        try t.expectEqual(1, screen.count("Reply start"));
        try t.expectEqual(1, screen.count("Reply end"));
        try t.expectEqual(0, screen.count("#8 "));
        try t.expectEqualStrings("keep draft", ui.editor.bytes.items);
    }
}

test "a full stage with a queued message and a notice keeps its first row on reply" {
    const t = std.testing;
    var fixture: UiFixture = .{};
    var ui = fixture.init(null);
    defer fixture.deinit(&ui);
    ui.busy = true;
    ui.natural_flow = true;
    ui.size = .{ .rows = 15, .columns = 80 };
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .rows = 15, .columns = 80 };
    _ = try ui.add(.user, "work");
    _ = try ui.add(.notice, "Saved checkpoint");
    _ = try ui.inbox.enqueue(t.allocator, .steering, "queued input");
    ui.setNotice(.operation_pending, "sync pending");
    const phases = [_][]const u8{ "Step A", "Step B", "Step C", "Step D" };
    for (phases) |phase| {
        try ui.replaceCommitted(&.{ .{ .text = phase }, .{ .tool_call = .{ .id = "x", .name = "bash", .arguments = "{}" } } }, false, true);
        try ui.toolCompleted(null, .{ .kind = .bash, .label = "check" }, .{ .text = "" }, false);
    }
    try emitToolUi(&ui, .{ .assistant_committed = &.{.{ .tool_call = .{ .id = "b", .name = "bash", .arguments =
        \\{"commands":[{"command":"child A"},{"command":"child B"}]}
    } }} });
    try emitToolUi(&ui, .{ .tool_started = .{ .id = 5, .name = "bash" } });
    try emitToolUi(&ui, .{ .tool_result = .{ .id = 5, .name = "bash", .result = .{ .text = "{}" } } });
    const chunks = [_][]const u8{ "", "first line", "\n\n", "second line\nlast line" };
    for (chunks, [_][]const u8{ "", "first line", "first line", "last line" }) |chunk, last| {
        if (chunk.len != 0) try ui.appendDraft(.assistant, chunk);
        try replayToolFrame(&ui, &screen);
        for (phases) |label| try t.expect(screen.visible(label));
        for ([_][]const u8{ "#1 ", "#2 ", "child A", "child B" }) |label|
            try t.expectEqual(last.len == 0, screen.visible(label));
        try t.expect(screen.visible("queued input") and screen.visible("sync pending"));
        if (last.len != 0) try t.expect(screen.visible(last));
    }
    const reply = chunks[1] ++ chunks[2] ++ chunks[3];
    try emitToolUi(&ui, .{ .assistant_committed = &.{.{ .text = reply }} });
    try ui.applyEvent(.{ .finished = .{ .status = .success } }, false, true);
    ui.busy = false;
    try replayToolFrame(&ui, &screen);
    try expectBlankBetween(&screen, "first line", "second line");
    for (phases) |phase| try t.expectEqual(1, screen.count(phase));
}

test "replacing a history snapshot restores phase reports, answer and statistics once" {
    const t = std.testing;
    var fixture: UiFixture = .{};
    var ui = fixture.init(null);
    defer fixture.deinit(&ui);
    var first = try session_client.ownEvent(t.allocator, 1, .{ .user_committed = .{ .id = 1, .text = "inspect" } });
    defer first.deinit();
    first.history_replay = true;
    first.history_display_reset = true;
    for (0..2) |_| {
        ui.adoptReplayHistory(&first);
        try t.expect(!ui.replay_refused);
        try t.expectEqual(0, ui.records.items.len);
        try ui.applyHistoryItem(&first);
        try replayItem(&ui, t.allocator, .{ .assistant_committed = &.{
            .{ .text = "Check the project." },
            .{ .tool_call = .{ .id = "test", .name = "bash", .arguments = "{\"command\":\"pwd\"}" } },
        } });
        try replayItem(&ui, t.allocator, .{ .tool_result = .{ .id = 1, .name = "bash", .result = .{ .text = "{}" } } });
        try replayItem(&ui, t.allocator, .{ .assistant_committed = &.{.{ .text = "Project checked." }} });
        try replayItem(&ui, t.allocator, .{ .finished = .{ .archived_summary = true, .status = .success, .tool_calls = 1, .duration_ms = 42 } });
        var screen: @import("../tests/regular_screen.zig").Screen = .{};
        try replayToolFrame(&ui, &screen);
        try t.expectEqual(1, screen.count("Check the project."));
        try t.expectEqual(1, screen.count("Project checked."));
        try t.expectEqual(1, screen.count("1 tool call"));
        try t.expectEqual(0, screen.count("pwd"));
        try expectBlankBetween(&screen, "Check the project.", "Project checked.");
        try expectBlankBetween(&screen, "Project checked.", "1 tool call");
    }
}

test "only consecutive duplicate and empty reports are skipped and errors are not marked successful" {
    const t = std.testing;
    var reports: tool_stage.Reports = .{};
    defer reports.clear(t.allocator);
    try reports.add(t.allocator, "first", null);
    reports.observeResult(t.allocator, null, false);
    reports.observeResult(t.allocator, null, true);
    try reports.add(t.allocator, " first ", null);
    try reports.add(t.allocator, " \n", null);
    try reports.add(t.allocator, "second", null);
    reports.observeResult(t.allocator, null, true);
    try reports.add(t.allocator, "first", null);
    try t.expectEqual(3, reports.rows.items.len);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var lines: std.ArrayList([]const u8) = .empty;
    const repeated = try reports.preview(a, &lines, 44, 3, " first\n", null);
    try t.expectEqual(2, lines.items.len);
    try t.expect(std.mem.find(u8, repeated, "• ") != null);
    try t.expectEqual(3, reports.rows.items.len);
    lines.clearRetainingCapacity();
    try reports.append(a, &lines, 44, 1, 0);
    try t.expectEqual(1, lines.items.len);
    try t.expect(std.mem.find(u8, lines.items[0], "• ") != null);
    lines.clearRetainingCapacity();
    try reports.append(a, &lines, 44, 3, 0);
    try t.expectEqual(3, lines.items.len);
    try t.expect(std.mem.find(u8, lines.items[0], "! ") != null);
    try t.expect(std.mem.find(u8, lines.items[1], "✓ ") != null);
}

test "shell commands follow bash immediately while file paths align and keep metrics" {
    const t = std.testing;
    var fixture: UiFixture = .{};
    var ui = fixture.init(null);
    defer fixture.deinit(&ui);
    ui.busy = true;
    ui.size = .{ .rows = 18, .columns = 64 };
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .rows = 18, .columns = 64 };
    try ui.toolCompleted(null, .{ .kind = .read, .label = "src/long-example-filename-to-clip-900-lines.txt" }, .{ .text = "", .file_stats = .{ .read = 42 } }, false);
    try ui.toolCompleted(null, .{ .kind = .edit, .label = "draw.zig" }, .{ .text = "", .file_stats = .{ .changes = .{ .added = 2 } } }, false);
    try ui.toolCompleted(null, .{ .kind = .bash, .label = "zig build" }, .{ .text = "" }, false);
    try replayToolFrame(&ui, &screen);
    const read = &screen.grid[try rowStartingWith(&screen, "#1 ")];
    const edit = &screen.grid[try rowStartingWith(&screen, "#2 ")];
    const shell = &screen.grid[try rowStartingWith(&screen, "#3 ")];
    const start = std.mem.find(u8, read, "src/").?;
    try t.expectEqual(start, std.mem.find(u8, edit, "draw.zig").?);
    try t.expect(std.mem.find(u8, shell, "bash zig build") != null);
    try t.expect(std.mem.endsWith(u8, read[0..63], "...  42 lines"));
    try t.expect(std.mem.endsWith(u8, edit[0..63], "~0 +2 -0 lines"));
    try t.expect(!screen.visible("900-lines"));
    try t.expectEqualStrings("✓ bash zig build", ui.records.items[2].body.items);
    try ui.records.items[2].layout(ui.allocator, 30);
    try t.expect(std.mem.find(u8, ui.records.items[2].lines[0], " bash " ++ theme.muted ++ "zig build") != null);
}

test "short screens keep old phases available after an interruption" {
    const t = std.testing;
    var fixture: UiFixture = .{};
    var ui = fixture.init(null);
    defer fixture.deinit(&ui);
    ui.busy = true;
    ui.size.rows = 8;
    for ([_][]const u8{ "Inspect layout", "Check width", "Check height", "Edit file", "Run tests", "Check result" }) |phase| {
        try ui.replaceCommitted(&.{ .{ .text = phase }, .{ .tool_call = .{ .id = "x", .name = "bash", .arguments = "{}" } } }, false, true);
        try ui.toolCompleted(null, .{ .kind = .bash, .label = "cmd" }, .{ .text = "" }, false);
    }
    var short: @import("../tests/regular_screen.zig").Screen = .{ .rows = 8 };
    try replayToolFrame(&ui, &short);
    try t.expect(!short.visible("Inspect layout") and short.visible("Check result"));
    try t.expectEqual(6, ui.stage_reports.rows.items.len);
    ui.resize(.{ .columns = 80, .rows = 24 });
    var tall: @import("../tests/regular_screen.zig").Screen = .{};
    try replayToolFrame(&ui, &tall);
    try t.expect(tall.visible("Inspect layout") and tall.visible("Check result"));
    try t.expect(tall.visible("#1") and !tall.visible("#4"));
    try ui.toolCompleted(null, .{ .kind = .read, .label = "broken.txt" }, .{ .text = "FileNotFound", .is_error = true }, false);
    try ui.applyEvent(.{ .finished = .{ .status = .failed } }, false, true);
    try replayToolFrame(&ui, &tall);
    try t.expectEqual(0, ui.stage_reports.rows.items.len);
    try t.expect(tall.visible("Inspect layout") and tall.visible("Check result"));
    try t.expect(tall.visible("broken.txt") and tall.visible("FileNotFound"));
}

test "a successful retry clears only matching unresolved operations across phases" {
    const t = std.testing;
    var fixture: UiFixture = .{};
    var ui = fixture.init(null);
    defer fixture.deinit(&ui);
    ui.busy = true;
    const cases = [_]struct { phase: []const u8, args: []const u8, failed: bool, remaining: usize }{
        .{ .phase = "Read files", .args = "{\"path\":\"a.txt\",\"offset\":2}", .failed = true, .remaining = 1 },
        .{ .phase = "Read files", .args = "{ \"offset\": 2, \"path\": \"a.txt\" }", .failed = true, .remaining = 1 },
        .{ .phase = "Read files", .args = "{\"path\":\"b.txt\"}", .failed = true, .remaining = 2 },
        .{ .phase = "Retry", .args = "{\"path\":\"a.txt\",\"offset\":5}", .failed = false, .remaining = 2 },
        .{ .phase = "Retry", .args = "{\"offset\":2,\"path\":\"a\\u002etxt\"}", .failed = false, .remaining = 1 },
        .{ .phase = "Retry", .args = "{\"path\":\"b.txt\"}", .failed = false, .remaining = 0 },
    };
    for (cases, 1..) |case, id| {
        try ui.applyEvent(.{ .assistant_committed = &.{
            .{ .text = case.phase },
            .{ .tool_call = .{ .name = "read_file", .id = "read", .arguments = case.args } },
        } }, false, true);
        try ui.applyEvent(.{ .tool_started = .{ .name = "read_file", .id = id } }, false, true);
        try ui.applyEvent(.{ .tool_result = .{ .name = "read_file", .id = id, .result = .{
            .is_error = case.failed,
            .text = if (case.failed) "FileNotFound" else "ok",
        } } }, false, true);
        try t.expectEqual(case.remaining, ui.stage_reports.rows.items[0].unresolved);
        try t.expectEqual(case.remaining, ui.stage_reports.pending.items.len);
    }
    try t.expectEqual(2, ui.stage_reports.rows.items.len);
    try t.expect(ui.stage_reports.rows.items[0].succeeded);
    try ui.draw();
    try t.expect(std.mem.find(u8, ui.frame, theme.success ++ "✓ ") != null);
    testAcknowledgeFullFrame(&ui);
}

test "batch retries preserve command order and string whitespace" {
    const t = std.testing;
    const cases = [_][]const u8{
        \\{"commands":[{"command":"echo a","timeout_ms":1000},{"command":"pwd"}]}
        ,
        \\{"commands": [ { "timeout_ms": 1000, "command": "echo a" }, {"command":"pwd"} ]}
        ,
        \\{"commands":[{"command":"pwd"},{"command":"echo a","timeout_ms":1000}]}
        ,
        \\{"commands":[{"command":"echo  a","timeout_ms":1000},{"command":"pwd"}]}
        ,
    };
    var keys: [cases.len]u64 = undefined;
    for (cases, &keys) |args, *key| {
        const call = try shared.tools.Call.init(t.allocator, "bash", args);
        defer call.deinit(t.allocator);
        key.* = call.retry_key.?;
    }
    try t.expectEqual(keys[0], keys[1]);
    try t.expect(keys[0] != keys[2] and keys[0] != keys[3]);
}

test "an overflowing phase list scrolls with the reply above fixed panels" {
    const t = std.testing;
    var fixture: UiFixture = .{};
    var ui = fixture.init(null);
    defer fixture.deinit(&ui);
    ui.busy = true;
    ui.natural_flow = true;
    ui.size = .{ .rows = 16, .columns = 80 };
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .rows = 16, .columns = 80 };
    _ = try ui.add(.user, "work");
    for (0..18) |i| {
        var buf: [32]u8 = undefined;
        const report = try std.fmt.bufPrint(&buf, "Phase-{d:0>2}", .{i + 1});
        try ui.replaceCommitted(&.{ .{ .text = report }, .{ .tool_call = .{ .id = "x", .name = "bash", .arguments = "{}" } } }, false, true);
        try ui.toolCompleted(null, .{ .kind = .bash, .label = "check" }, .{ .text = "" }, false);
    }
    try replayToolFrame(&ui, &screen);
    const cursor = screen.row;
    try t.expect(screen.visible("Phase-18") and !screen.visible("Phase-01") and screen.visible("#1 "));
    try ui.appendDraft(.assistant, "result 1\nresult 2\nresult 3\nresult 4\nresult 5\nresult 6\nresult 7\nresult 8");
    try replayToolFrame(&ui, &screen);
    try t.expectEqual(cursor, screen.row);
    try t.expectEqual(18, ui.stage_reports.rows.items.len);
    for ([_][]const u8{ "result 1", "result 8" }) |label| try t.expect(screen.visible(label));
    try t.expect(screen.visible("Phase-18") and !screen.visible("#1 "));

    const list = try @import("../core/todo.zig").List.from(&.{
        .{ .content = "current step", .status = .in_progress },
        .{ .content = "next step", .status = .pending },
        .{ .content = "check", .status = .pending },
        .{ .content = "review", .status = .pending },
        .{ .content = "finish", .status = .pending },
    });
    _ = ui.todo_panel.observe(&list, 0, true);
    try replayToolFrame(&ui, &screen);
    try t.expect(screen.visible("Todo 0/5") and screen.visible("current step"));
    try t.expect(screen.visible("result 8") and !screen.visible("#1 "));
    ui.todo_panel = .{};
    try replayToolFrame(&ui, &screen);
    try t.expectEqual(cursor, screen.row);
    try t.expect(!screen.visible("Todo 0/5") and screen.visible("result 8"));

    for (0..10) |_| _ = try ui.inbox.enqueue(t.allocator, .follow_up, "older queued item");
    for ([_][]const u8{ "queued A", "queued B", "queued C" }) |item|
        _ = try ui.inbox.enqueue(t.allocator, .follow_up, item);
    try replayToolFrame(&ui, &screen);
    try t.expect(!screen.visible("older queued item"));
    for ([_][]const u8{ "queued A", "queued B", "queued C", "result 1", "result 8" }) |label| try t.expect(screen.visible(label));
}

test "phase transitions fade only the previous label on existing frames" {
    const t = std.testing;
    for ([_]bool{ true, false }) |animate| {
        var fixture: UiFixture = .{};
        var ui = fixture.init(null);
        defer fixture.deinit(&ui);
        ui.busy = true;
        ui.connection.display.animations = animate;
        ui.clock_ms = 1000;
        for ([_][]const u8{ "phase-A", "phase-B", "phase-C" }) |report| {
            try ui.replaceCommitted(&.{ .{ .text = report }, .{ .tool_call = .{ .id = "x", .name = "bash", .arguments = "{}" } } }, false, true);
        }
        try ui.draw();
        try t.expect(std.mem.find(u8, ui.frame, theme.muted ++ "phase-A") != null);
        try t.expectEqual(animate, std.mem.find(u8, ui.frame, "\x1b[38;5;252mphase-B") != null);
        testAcknowledgeFullFrame(&ui);
        ui.clock_ms += 400;
        try ui.draw();
        try t.expect(std.mem.find(u8, ui.frame, "phase-A") == null);
        try t.expectEqual(animate, std.mem.find(u8, ui.frame, theme.muted ++ "phase-B") != null);
        testAcknowledgeFullFrame(&ui);
    }
}

test "wheel and drag keep the reading position and panels fixed as more text arrives" {
    const t = std.testing;
    var fake = FakeRemote{ .snapshot = .{ .available = true, .busy = true, .control_epoch = 1 } };
    var fixture: UiFixture = .{};
    var ui = fixture.init(&fake);
    defer fixture.deinit(&ui);
    ui.connection.current_fn = footerJobsCurrent;
    ui.natural_flow = true;
    ui.size = .{ .rows = 24, .columns = 80 };
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .rows = 24, .columns = 80, .braille_cell = '*' };
    const wide = "1234567890123456789012345678901234567890123456789012345678901234567890123456END";
    _ = try ui.add(.user, wide);
    var prior: std.Io.Writer.Allocating = .init(t.allocator);
    defer prior.deinit();
    try prior.writer.writeAll("first paragraph\n");
    for (0..32) |_| try prior.writer.writeAll("middle paragraph\n");
    try prior.writer.writeAll("last paragraph");
    _ = try ui.add(.assistant, prior.written());
    try replayToolFrame(&ui, &screen);
    _ = try ui.add(.user, "current question");
    try ui.feedInput("unfinished input");
    fake.snapshot.background = .{ .active_count = 1, .latest = .{ .id = .from("job"), .command = .from("watch"), .started_ms = 0 } };
    fake.snapshot.tasks.rows = &.{.{ .id = 5, .name = .from("Child"), .detail = .from("Reading docs") }};
    const list = try @import("../core/todo.zig").List.from(&.{.{ .content = "check", .status = .in_progress }});
    _ = ui.todo_panel.observe(&list, 0, true);
    ui.setNotice(.operation_pending, "sync pending");
    try ui.appendDraft(.assistant, "summary beginning\n");
    for (0..32) |_| try ui.appendDraft(.assistant, "summary line\n");
    try ui.appendDraft(.assistant, "newest line");
    try replayToolFrame(&ui, &screen);
    try t.expect(screen.visible("newest line") and !screen.visible("first paragraph"));
    const cursor = screen.row;
    const history = screen.history_len;
    const panel = try rowStartingWith(&screen, "Background");
    const lower = screen.grid;
    try t.expect(screen.visible("Todo 0/1") and screen.visible("Reading docs") and screen.visible("sync pending"));
    try ui.feedInput("\x1b[<64;10;");
    try t.expect(ui.scroll.top == null);
    try ui.feedInput("5M");
    try replayToolFrame(&ui, &screen);
    try t.expect(ui.scroll.top != null and !screen.visible("newest line"));
    try ui.feedInput("\x1b[<0;80;1M\x1b[<0;80;1m");
    try replayToolFrame(&ui, &screen);
    try t.expect(screen.visible("first paragraph") and screen.visible(wide));
    for (0..12) |_| try ui.appendDraft(.assistant, "\nmore text");
    try ui.appendDraft(.assistant, "\nlatest line");
    try replayToolFrame(&ui, &screen);
    try t.expect(screen.visible("first paragraph") and !screen.visible("latest line"));
    try t.expectEqual(history, screen.history_len);
    try t.expectEqual(cursor, screen.row);
    for (lower[panel..cursor], screen.grid[panel..cursor]) |old, now| try t.expectEqualStrings(&old, &now);
    try ui.feedInput("\x1b[<0;80;1M\x1b[<32;79;24M\x1b[<0;79;24m");
    try replayToolFrame(&ui, &screen);
    try t.expect(ui.scroll.top == null and screen.visible("latest line"));
    try t.expectEqualStrings("unfinished input", ui.editor.bytes.items);
    try t.expectEqual(cursor, screen.row);
    try t.expectEqual(history, screen.history_len);
}

test "the first wheel step after a shorter final answer uses the visible range" {
    const t = std.testing;
    var fixture: UiFixture = .{};
    var ui = fixture.init(null);
    defer fixture.deinit(&ui);
    ui.natural_flow = true;
    ui.size = .{ .rows = 12, .columns = 80 };
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .rows = 12, .columns = 80 };
    _ = try ui.add(.assistant, "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\neleven\ntwelve\nthirteen\nfourteen\nfifteen\nsixteen");
    try replayToolFrame(&ui, &screen);
    ui.busy = true;
    for (0..36) |_| try ui.appendDraft(.assistant, "provisional text\n");
    try replayToolFrame(&ui, &screen);
    try ui.feedInput("\x1b[<64;1;1M");
    try replayToolFrame(&ui, &screen);
    const reading = ui.scroll.top.?;
    try ui.replaceCommitted(&.{.{ .text = "short answer" }}, false, true);
    try replayToolFrame(&ui, &screen);
    const bottom = ui.scroll.track.last;
    try t.expect(bottom > 3 and bottom < reading);
    try ui.feedInput("\x1b[<64;1;1M");
    try replayToolFrame(&ui, &screen);
    try t.expectEqual(bottom - 3, ui.scroll.top.?);
}

test "a new phase renumbers a remote preview, execution and result together" {
    const t = std.testing;
    var fixture: UiFixture = .{};
    var ui = fixture.init(null);
    defer fixture.deinit(&ui);
    ui.busy = true;
    try ui.applyNumberedEvent(.{ .tool_result = .{ .id = 1, .name = "bash", .result = .{ .text = "ok" } } }, false, true, 11);
    try ui.applyEvent(.{ .text = "Next phase" }, false, true);
    try t.expectEqual(0, ui.stageCount());
    const key: p.ToolDisplayKey = .{ .generation = 2, .index = 0 };
    try ui.applyNumberedEvent(.{ .tool_view = .{ .key = key, .name = "bash", .ready = true } }, false, true, 12);
    try t.expectEqual(1, ui.tool_views.get(key).?.tool_number);
    try ui.applyNumberedEvent(.{ .tool_started = .{ .id = 2, .name = "bash", .display_key = key } }, false, true, 12);
    try t.expectEqual(1, ui.active_tool.?.tool_number);
    try ui.applyNumberedEvent(.{ .tool_result = .{ .id = 2, .name = "bash", .display_key = key, .result = .{ .text = "ok" } } }, false, true, 12);
    try t.expectEqual(1, ui.records.items[ui.record_index.get(ui.stage_ids[0]).?].tool_number);
    try t.expectEqual(12, ui.tool_views.last_number);
}

test "first wheel event after an idle resize still opens transcript history" {
    const t = std.testing;
    var fixture: UiFixture = .{};
    var ui = fixture.init(null);
    defer fixture.deinit(&ui);
    ui.natural_flow = true;
    ui.size = .{ .rows = 12, .columns = 80 };
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .rows = 12, .columns = 80 };
    _ = try ui.add(.assistant, "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\neleven\ntwelve\nthirteen\nfourteen\nfifteen\nsixteen");
    try replayToolFrame(&ui, &screen);
    try t.expect(screen.visible("sixteen") and !screen.visible("one"));
    ui.resize(.{ .rows = 13, .columns = 80 });
    screen.rows = 13;
    try ui.feedInput("\x1b[<64;4;4M");
    try t.expect(ui.scroll.top != null and !ui.resize_waiting);
    const reading = ui.scroll.top;
    try ui.feedInput("\r");
    try t.expectEqual(reading, ui.scroll.top);
    try replayToolFrame(&ui, &screen);
    try t.expect(!screen.visible("sixteen") and screen.visible("twelve"));
    try ui.feedInput("\x1b[<64;4;4M\x1b[<64;4;4M");
    try replayToolFrame(&ui, &screen);
    try t.expect(screen.visible("one"));
    try ui.feedInput("\x1b[F");
    try replayToolFrame(&ui, &screen);
    try t.expect(screen.visible("sixteen") and !screen.visible("one"));
}
