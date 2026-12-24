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
        try std.testing.expectEqual(@as(usize, 0), ui.stage_failures.items.len);
        try std.testing.expectEqual(@as(usize, 3), ui.records.items.len);
        try std.testing.expectEqual(next, ui.tool_views.last_number);
        for (ids) |id| try std.testing.expect(ui.record_index.contains(id));
        return err;
    };
    const fixed = ui.stage_failures.items[0];
    ui.toolCompleted(null, caption, .{ .text = "" }, false) catch |err| {
        try std.testing.expectEqualSlices(u64, &ids, &ui.stage_ids);
        try std.testing.expectEqual(@as(usize, 4), ui.records.items.len);
        try std.testing.expectEqual(fixed, ui.stage_failures.items[0]);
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
    try t.expect(screen.visible("#01 ") and screen.visible("call-one"));
    try ui.toolCompleted(null, .{ .kind = .read, .label = "call-four" }, .{ .text = "" }, false);
    for (0..4) |i| {
        ui.clock_ms = 200 + i * flow_interval_ms;
        try ui.draw();
        try t.expect(std.mem.find(u8, ui.frame, theme.tool_name ++ " #") == null);
        try screen.replay(ui.frame);
        testAcknowledgeFullFrame(&ui);
        try t.expect(!screen.visible("call-one"));
        const labels = [_][]const u8{ "call-two", "call-three", "call-four" };
        const numbers = [_][]const u8{ "#02 ", "#03 ", "#04 " };
        var shown: usize = 0;
        for (&screen.grid) |*line| {
            if (std.mem.find(u8, line, "call-") == null) continue;
            try t.expect(shown < labels.len);
            try t.expect(std.mem.find(u8, line, labels[shown]) != null and std.mem.find(u8, line, numbers[shown]) != null);
            shown += 1;
        }
        try t.expectEqual(labels.len, shown);
    }
}

test "batch bash group child flow advances one column after a delayed frame while its timer follows the clock" {
    const t = std.testing;
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.clock_ms = 5000;
    ui.busy = true;
    try emitToolUi(&ui, .{ .assistant_committed = &.{.{ .tool_call = .{ .id = "b", .name = "bash", .arguments = "{\"commands\":[{\"command\":\"abcd\"}]}" } }} });
    try emitToolUi(&ui, .{ .tool_started = .{ .id = 42, .name = "bash", .started_ms = 5000 } });
    try emitToolUi(&ui, .{ .batch_progress = .{ .id = 42, .index = 0, .command = "abcd", .total = 1, .phase = .running, .started_ms = 5000 } });
    const frames = [_]struct { clock: u64, step: u64, body: []const u8 }{
        .{ .clock = 5000, .step = 0, .body = theme.flow_band[0] ++ "a" ++ theme.muted ++ "bcd" ++ theme.duration ++ " 0ms" },
        .{ .clock = 5240, .step = 1, .body = theme.flow_band[1] ++ "a" ++ theme.flow_band[0] ++ "b" ++ theme.muted ++ "cd" ++ theme.duration ++ " 240ms" },
        .{ .clock = 5280, .step = 2, .body = theme.flow_band[2] ++ "a" ++ theme.flow_band[1] ++ "b" ++ theme.flow_band[0] ++ "c" ++ theme.muted ++ "d" ++ theme.duration ++ " 280ms" },
    };
    for (frames) |frame| {
        ui.clock_ms = frame.clock;
        ui.animate();
        try t.expectEqual(frame.step, ui.fast_step);
        try ui.draw();
        const expected = try std.fmt.allocPrint(t.allocator, "{s}• {s}", .{ theme.runningDot(.dark, frame.clock - 5000).tone, frame.body });
        defer t.allocator.free(expected);
        try t.expect(std.mem.find(u8, ui.frame, expected) != null);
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
    try t.expect(screen.count("#01 ") == 0 and screen.count("#02 ") == 1 and screen.count("#03 ") == 1 and screen.count("#04 ~ batch_bash  137ms") == 1);
    var next: usize = 0;
    for (screen.grid[0..screen.rows]) |line| {
        const i = std.mem.find(u8, &line, "child ") orelse continue;
        try t.expectEqual(@as(u8, 'A') + @as(u8, @intCast(next)), line[i + 6]);
        if (next == 2) try t.expect(std.mem.find(u8, &line, "exit 19 37ms") != null);
        next += 1;
    }
    try t.expectEqual(@as(usize, 6), next);
    try emitToolUi(&ui, .{ .tool_result = .{ .id = 42, .name = "bash", .result = .{ .text = "clipped body", .is_error = true, .duration_ms = 161 } } });
    try t.expectEqual(@as(usize, 3), ui.stage_ordinary);
    const record_id = ui.stage_ids[2];
    const completed = &ui.records.items[ui.record_index.get(record_id).?];
    try t.expect(completed.tool_number == 4 and completed.batch.?.rows.len == 6 and completed.failure_reason == null);
    try completed.layout(t.allocator, 80);
    try t.expectEqual(@as(usize, 7), completed.lines.len);
    try t.expect(completed.batch.?.rows[2].phase == .failed and completed.batch.?.rows[2].exit_code == 19);
    for ([_][]const u8{ "later1", "later2" }) |label| try ui.toolCompleted(null, .{ .kind = .bash, .label = label }, .{ .text = "" }, false);
    try replayToolFrame(&ui, &screen);
    try t.expect(screen.count("batch_bash  failed  161ms") == 1 and screen.count("child ") == 6 and screen.count("later1") == 1 and screen.count("later2") == 1);
    try ui.toolCompleted(null, .{ .kind = .bash, .label = "later3" }, .{ .text = "" }, false);
    try replayToolFrame(&ui, &screen);
    try t.expect(screen.count("batch_bash") == 0 and screen.count("child ") == 0 and screen.count("#07 ") == 1);
    try ui.applyEvent(.{ .finished = .{ .status = .success } }, false, true);
    try replayToolFrame(&ui, &screen);
    try t.expect(ui.records.items[ui.record_index.get(record_id).?].output);
    try t.expect(screen.count("batch_bash") == 1 and screen.count("child ") == 6);
}

test "batch bash group pages on a short terminal and only full native delivery proves the completed group" {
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
    try t.expect(screen.visible("member-19") and !screen.visible("member-00"));
    const rec = &ui.records.items[0];
    try t.expect(!rec.delivery_complete and ui.batch_page != null);
    for (0..20) |_| {
        if (screen.visible("batch_bash")) break;
        try Ui.key(&ui, .page_up);
        try replayToolFrame(&ui, &screen);
    }
    try t.expect(screen.visible("member-00") and screen.visible("batch_bash") and !screen.visible("member-19"));
    try t.expect(!rec.delivery_complete);
    try ui.applyEvent(.{ .finished = .{ .status = .success } }, false, true);
    try ui.draw();
    ui.frame_offset = 1;
    ui.finishFrame();
    try t.expect(!rec.output and !rec.delivery_complete);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    try t.expect(rec.output and rec.delivery_complete and rec.lines.len == 21);
    for (0..20) |i| {
        var buf: [16]u8 = undefined;
        try t.expectEqual(@as(usize, 1), screen.count(try std.fmt.bufPrint(&buf, "member-{d:0>2}", .{i})));
    }
}

test "batch bash group mixed paging preserves the pinned result fence and overflowing task priority" {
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
    try t.expectEqual(@as(usize, 0), ui.batch_offset);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    try t.expect(ui.batch_page != null and screen.visible("member-19") and screen.visible("#1 helper"));
    for (0..20) |_| {
        if (screen.visible("batch_bash")) break;
        try Ui.key(&ui, .page_up);
        try replayToolFrame(&ui, &screen);
    }
    try t.expect(screen.visible("batch_bash") and screen.visible("member-00") and screen.visible("#1 helper"));
    try t.expect(ui.task_top == 0 and !ui.delivery_fences.items[0].proven);
    const offset = ui.batch_offset;
    fake.snapshot.tasks.rows = &tasks;
    try Ui.key(&ui, .page_down); // Old frame still shows only one task.
    try t.expect(ui.task_top == 0 and ui.batch_offset == offset);
    try replayToolFrame(&ui, &screen);
    try t.expect(ui.batch_page == null and ui.staged_band.shown < tasks.len);
    try Ui.key(&ui, .page_down);
    try t.expect(ui.task_top != 0 and ui.batch_offset == 0 and !ui.delivery_fences.items[0].proven);
}

test "batch bash group prepare rejection shows one numbered safety header and all children not started live and restored" {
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
            try t.expect(record.tool_number == 1 and record.lines.len == 4);
            try t.expect(std.mem.startsWith(u8, record.lines[0], "#01 " ++ theme.failure ++ "✗ "));
            const label: []const u8 = if (i == 0) "command 2 blocked for safety: sensitive path modification" else "blocked for safety: high-risk batch";
            try t.expect(std.mem.find(u8, record.lines[0], label) != null);
            if (i != 0) try t.expect(std.mem.find(u8, record.lines[0], "command ") == null);
            for (record.lines[1..], 1..) |line, slot| {
                var buf: [16]u8 = undefined;
                try t.expect(std.mem.find(u8, line, try std.fmt.bufPrint(&buf, "↳ {d}. ", .{slot})) != null);
                try t.expect(std.mem.find(u8, line, " not started") != null);
            }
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
            try t.expect(record.lines.len == 3 and std.mem.find(u8, record.lines[0], row[1]) != null);
            for (record.lines[1..]) |line| try t.expect(std.mem.find(u8, line, row[2]) != null);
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
        try t.expect(std.mem.find(u8, record.lines[1], case.label) != null);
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
        try t.expectEqual(@as(usize, 2), batch.lines.len);
        for (batch.lines) |line| try t.expect(std.unicode.utf8ValidateSlice(line));
    }
}

test "rolling tool stage separates all failures from three nonfailed rows until seal" {
    const t = std.testing;
    const Screen = @import("../tests/regular_screen.zig").Screen;
    const Check = struct {
        fn rows(screen: *const Screen, numbers: []const []const u8) !void {
            var next: usize = 0;
            var previous: ?usize = null;
            for (screen.grid[0..screen.rows], 0..) |line, row| {
                if (std.mem.find(u8, &line, "#0") == null) continue;
                try t.expect(next < numbers.len);
                try t.expect(std.mem.find(u8, &line, numbers[next]) != null);
                try t.expectEqual(@as(usize, 1), screen.count(numbers[next]));
                if (previous) |prior| try t.expectEqual(prior + 1, row);
                const failed = std.mem.eql(u8, numbers[next], "#04") or std.mem.eql(u8, numbers[next], "#05") or std.mem.eql(u8, numbers[next], "#06");
                if (failed) {
                    try t.expect(row + 1 < screen.rows and std.mem.startsWith(u8, &screen.grid[row + 1], "  ~ IsDir"));
                }
                previous = row + @intFromBool(failed);
                next += 1;
            }
            try t.expectEqual(numbers.len, next);
        }
    };
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.size.columns = 28;
    var screen: Screen = .{ .columns = 28 };
    const caption: presentation.Caption = .{ .kind = .read, .label = "a-long-target-to-clip" };
    for (0..3) |_| try ui.toolCompleted(null, caption, .{ .text = "" }, false);
    try replayToolFrame(&ui, &screen);
    try Check.rows(&screen, &.{ "#01", "#02", "#03" });
    try ui.toolCompleted(null, caption, .{ .text = "IsDir", .is_error = true }, false);
    try replayToolFrame(&ui, &screen);
    try Check.rows(&screen, &.{ "#04", "#01", "#02", "#03" });
    for (0..2) |_| try ui.toolCompleted(null, caption, .{ .text = "IsDir", .is_error = true }, false);
    try replayToolFrame(&ui, &screen);
    try Check.rows(&screen, &.{ "#04", "#05", "#06", "#01", "#02", "#03" });
    // Denial displaces only the oldest ordinary row, never a failure.
    try ui.toolCompleted(null, caption, .{ .text = "", .denied = true }, false);
    try replayToolFrame(&ui, &screen);
    try Check.rows(&screen, &.{ "#04", "#05", "#06", "#02", "#03", "#07" });
    try ui.applyEvent(.{ .finished = .{ .status = .success } }, false, true);
    try replayToolFrame(&ui, &screen);
    try t.expectEqual(@as(usize, 0), ui.stageCount());
    try Check.rows(&screen, &.{ "#02", "#03", "#04", "#05", "#06", "#07" });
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
        try expectBlankBetween(&screen, command.label(), "#01");
        try expectAdjacentRows(&screen, "#01", "#02");
        try ui.applyEvent(.{ .finished = .{ .status = .success } }, false, true);
        try replayToolFrame(&ui, &screen);
        try expectBlankBetween(&screen, command.label(), "#01");
        try expectAdjacentRows(&screen, "#01", "#02");
    };
}

test "rolling tool stage retains separated failures across long success runs" {
    const t = std.testing;
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    for (1..13) |number| {
        const failed = number == 1 or number == 7;
        try ui.toolCompleted(null, .{ .kind = .read, .label = "target" }, .{ .text = "", .is_error = failed }, false);
        try replayToolFrame(&ui, &screen);
    }
    const expected = [_][]const u8{ "#01 ", "#07 ", "#10 ", "#11 ", "#12 " };
    var count: usize = 0;
    for (screen.grid[0..screen.rows]) |line| {
        if (std.mem.find(u8, &line, "read_file") == null) continue;
        try t.expect(count < expected.len);
        try t.expect(std.mem.find(u8, &line, expected[count]) != null);
        try t.expectEqual(@as(usize, 1), screen.count(expected[count]));
        count += 1;
    }
    try t.expectEqual(expected.len, count);
    try t.expectEqual(expected.len, ui.records.items.len);
}

test "rolling tool stage only lays out the visible failure page while preserving context and input" {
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
    for (0..3) |_| try ui.toolCompleted(null, caption, .{ .text = "" }, false);
    const before = ui.draw_record_visits;
    try ui.draw();
    try t.expect(ui.frame_records.len <= ui.size.rows);
    try t.expect(ui.draw_record_visits - before <= ui.size.rows);
    for (ui.records.items[1..121]) |record| try t.expect(record.cache == null);
    const newest = &ui.records.items[120];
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
    try t.expect(newest.delivery_complete and !ui.records.items[1].delivery_complete);
    // Existing three-cell badges render 120..123 as +20..+23.
    try t.expect(screen.visible("+20 ") and screen.visible("+21 ") and screen.visible("+22 ") and screen.visible("+23 "));
    try t.expect(!screen.visible("#01 ") and screen.visible("prior-context") and screen.visible("keep-input"));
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

test "cleanup failure survives cancellation and stays visible after later successes" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    try ui.toolCompleted(null, .{ .kind = .bash, .label = "original" }, .{ .text = "private", .is_error = true, .canceled = true, .cleanup_failed = true }, false);
    for (0..4) |_| try ui.toolCompleted(null, .{ .kind = .read, .label = "next" }, .{ .text = "" }, false);
    try std.testing.expectEqual(@as(usize, 4), ui.stageCount());
    try std.testing.expectEqual(ui.records.items[0].id, ui.stage_failures.items[0]);
    try std.testing.expectEqualStrings("cleanup failed", ui.records.items[0].failure_reason.?);
}

test "rolling tool stage pins failure across six calls and freezes once across text and cancellation" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try ui.applyEvent(.{ .assistant_committed = &.{.{ .text = "phase-intro" }} }, false, true);
    for ([_][]const u8{ "first.txt", "failed.txt", "third.txt", "fourth.txt", "fifth.txt", "sixth.txt" }, 0..) |path, i| {
        const caption: presentation.Caption = .{ .kind = .read, .label = path };
        try ui.toolCompleted(null, caption, .{ .text = if (i == 1) "FileNotFound" else "private result", .is_error = i == 1 }, false);
        try replayToolFrame(&ui, &screen);
        try std.testing.expectEqual(@min(i + 1, 4), ui.stageCount());
        try std.testing.expectEqual(1 + ui.stageCount(), ui.records.items.len);
        try std.testing.expect(!ui.records.items[ui.records.items.len - 1].output);
        try std.testing.expect(!screen.visible("private result"));
    }
    try std.testing.expect(screen.visible("failed.txt") and screen.visible("FileNotFound"));
    try std.testing.expect(!screen.visible("third.txt") and screen.visible("fourth.txt") and screen.visible("fifth.txt") and screen.visible("sixth.txt"));
    try ui.applyEvent(.{ .tool_started = .{ .id = 7, .name = "running_tool" } }, false, true);
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(screen.visible("running_tool") and screen.visible("failed.txt") and screen.visible("sixth.txt"));
    try std.testing.expect(!screen.visible("fourth.txt") and screen.visible("fifth.txt"));
    try ui.applyEvent(.{ .tool_result = .{ .id = 7, .name = "running_tool", .result = .{ .text = "private result" } } }, false, true);
    try ui.applyEvent(.{ .text = "next" }, false, true);
    try ui.applyEvent(.{ .text = " phase" }, false, true);
    try ui.applyEvent(.{ .assistant_committed = &.{.{ .text = "next phase" }} }, false, true);
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(@as(usize, 6), ui.records.items.len);
    try std.testing.expectEqual(@as(usize, 0), ui.stageCount());
    for (ui.records.items[1..5]) |row| try std.testing.expect(row.output);
    try ui.toolCompleted(null, .{ .kind = .read, .label = "last.txt" }, .{ .text = "", .canceled = true }, false);
    try ui.applyEvent(.{ .finished = .{ .status = .canceled } }, false, true);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "failed.txt") == null);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(usize, 1), screen.count("last.txt"));
    try std.testing.expectEqual(@as(usize, 1), screen.count("failed.txt"));
    try std.testing.expectEqual(@as(usize, 0), ui.stageCount());
    try std.testing.expect(ui.records.items[6].output);
}
test "sequential tools stay contiguous and the final reply starts after one blank" {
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
    try ui.replaceCommitted(&.{.{ .text = "answer-body" }}, false, true);
    try ui.draw();
    try screen.replay(ui.frame);
    const first = for (screen.grid, 0..) |line, row| {
        if (std.mem.find(u8, &line, "one.txt") != null) break row;
    } else return error.MissingRowPrefix;
    try std.testing.expect(std.mem.find(u8, &screen.grid[first + 1], "two.txt") != null);
    try std.testing.expect(std.mem.find(u8, &screen.grid[first + 2], "three.txt") != null);
    try std.testing.expectEqualStrings("", std.mem.trimEnd(u8, &screen.grid[first + 3], " "));
    try std.testing.expectEqualStrings("answer-body", std.mem.trimEnd(u8, &screen.grid[first + 4], " "));
    try std.testing.expect(std.mem.find(u8, ui.frame, theme.answer ++ "answer-body") != null);
    testAcknowledgeFullFrame(&ui);
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expectEqual(@as(usize, 1), screen.count("answer-body"));
    for ([_][]const u8{ "one.txt", "two.txt", "three.txt" }) |path| try std.testing.expectEqual(@as(usize, 1), screen.count(path));
    testAcknowledgeFullFrame(&ui);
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
    try std.testing.expect(count >= 3);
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
