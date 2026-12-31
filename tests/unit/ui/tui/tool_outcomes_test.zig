fn expectInterruptedToolRow(record: *Record, number: u64, caption: []const u8) !void {
    const t = std.testing;
    try t.expectEqual(number, record.tool_number);
    try t.expectEqual(@as(usize, 1), record.command_spans.items.len);
    try t.expectEqual(.canceled, record.command_spans.items[0].outcome);
    try record.layout(t.allocator, 80);
    try t.expect(std.mem.find(u8, record.lines[0], theme.muted ++ "–") != null);
    try t.expect(std.mem.find(u8, record.body.items, caption) != null);
}

test "steering skip shows an unstarted write and batch without a failure live and on replay" {
    const t = std.testing;
    const calls = [_]p.Block{
        .{ .tool_call = .{ .id = "w", .name = "write_file", .arguments =
        \\{"path":"plan.md","content":"private"}
        } },
        .{ .tool_call = .{ .id = "b", .name = "bash", .arguments =
        \\{"commands":[{"command":"echo one"},{"command":"echo two"}]}
        } },
    };
    const body = p.ToolResult.steering_skip;
    for ([_]bool{ false, true }) |restored| {
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        if (restored) {
            const projected = try @import("../util/batch_display.zig").project(t.allocator, body);
            defer t.allocator.free(projected);
            try replayMessages(&ui, t.allocator, &.{
                .{ .role = .assistant, .blocks = &calls },
                .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "w", .text = body, .is_error = true } }} },
                .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "b", .text = projected, .is_error = true } }} },
            });
        } else {
            try emitToolUi(&ui, .{ .assistant_committed = &calls });
            for (calls, 1..) |call, id| try emitToolUi(&ui, .{ .tool_result = .{
                .id = id,
                .name = call.tool_call.name,
                .result = .{ .text = body, .is_error = true },
            } });
        }
        try t.expectEqual(@as(usize, 2), ui.records.items.len);
        try t.expect(ui.stageCount() <= tool_window);
        const write = &ui.records.items[0];
        try t.expectEqual(.skipped, write.command_spans.items[0].outcome);
        try t.expectEqualStrings("- write_file [skipped after new input] plan.md", write.body.items);
        try t.expect(write.failure_reason == null and write.duration_ms == null);
        try write.layout(t.allocator, 32);
        try t.expect(write.lines.len == 1 and std.mem.find(u8, write.lines[0], "skipped") != null);
        const batch = &ui.records.items[1];
        try batch.layout(t.allocator, 80);
        try t.expect(std.mem.find(u8, batch.lines[0], "skipped after new input") != null);
        for (batch.batch.?.rows) |row| try t.expect(row.phase == .skipped and row.duration_ms == null);
    }
}

test "tool diagnostics preserve uncertain writes and distinguish pending calls on replay" {
    const t = std.testing;
    for ([_]bool{ false, true }) |canceled| {
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        try replayMessages(&ui, t.allocator, &.{
            .{ .role = .assistant, .blocks = &.{
                .{ .tool_call = .{ .id = "one", .name = "write_file", .arguments = "{\"path\":\"first.md\",\"content\":\"private\"}" } },
                .{ .tool_call = .{ .id = "two", .name = "write_file", .arguments = "{\"path\":\"second.md\",\"content\":\"private\"}" } },
            } },
            .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "one", .text = p.ToolResult.result_unknown, .is_error = true, .canceled = canceled } }} },
            .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "two", .text = p.ToolResult.not_started, .is_error = true, .canceled = canceled } }} },
        });
        try t.expectEqual(@as(usize, 2), ui.records.items.len);
        const first = &ui.records.items[0];
        const second = &ui.records.items[1];
        try t.expectEqual(.unknown, first.command_spans.items[0].outcome);
        try t.expectEqualStrings("? write_file [result unknown, check before retrying] first.md", first.body.items);
        try t.expectEqual(.not_started, second.command_spans.items[0].outcome);
        try t.expectEqualStrings("- write_file [not started] second.md", second.body.items);
        try t.expect(first.failure_reason == null and second.failure_reason == null);
        try first.layout(t.allocator, 80);
        try t.expect(std.mem.find(u8, first.lines[0], theme.warning ++ "?") != null);
        try ui.applyEvent(.{ .finished = .{ .status = if (canceled) .canceled else .failed } }, false, true);
        try t.expectEqual(0, ui.stageCount());
        try t.expectEqual(1, ui.records.items.len);
        try t.expectEqual(.unknown, ui.records.items[0].command_spans.items[0].outcome);
        try t.expect(std.mem.find(u8, ui.records.items[0].body.items, "first.md") != null);
    }
}

test "tool diagnostics retain only the latest error when a later call succeeds" {
    const t = std.testing;
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    try ui.toolCompleted(null, .{ .kind = .bash, .label = "first" }, .{ .text = "{\"exit_code\":2}", .is_error = true }, false);
    try ui.toolCompleted(null, .{ .kind = .bash, .label = "second" }, .{ .text = "{\"exit_code\":17}", .is_error = true }, false);
    try ui.toolCompleted(null, .{ .kind = .bash, .label = "last" }, .{ .text = "" }, false);
    try ui.applyEvent(.{ .finished = .{ .status = .failed } }, false, true);
    try t.expectEqual(0, ui.stageCount());
    try t.expectEqual(1, ui.records.items.len);
    try t.expectEqualStrings("exit 17", ui.records.items[0].failure_reason.?);
    try t.expectEqual(0, ui.record_index.get(ui.records.items[0].id).?);
}

test "tool diagnostics preserve bash status beyond the display budget without echoing output" {
    const t = std.testing;
    const data = try t.allocator.alloc(u8, bridge_module.item_budget + 8);
    defer t.allocator.free(data);
    @memset(data, 'x');
    for ([_][]const u8{ "\"exit_code\":17", "\"signal\":15", "\"timed_out\":true,\"signal\":15" }, [_][]const u8{ "exit 17", "Command stopped · SIGTERM (15)", "timed out" }) |fields, expected| {
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        const wire = try std.mem.concat(t.allocator, u8, &.{ "{\"stdout\":\"", data, "\",\"stderr\":\"private\",", fields, "}" });
        defer t.allocator.free(wire);
        const host = ui.bridge.host();
        try host.emit_fn(host.context, .{ .tool_result = .{ .id = 1, .name = "bash", .result = .{ .text = wire, .is_error = true } } }, ui.cancel);
        var item = ui.bridge.pop().?;
        defer item.deinit();
        const projected = item.event.tool_result.result.text;
        try t.expect(item.display_truncated and projected.len < 128 and std.mem.find(u8, projected, "private") == null);
        try ui.event(item);
        try t.expectEqualStrings(expected, ui.records.items[0].failure_reason.?);
        try ui.applyEvent(.{ .tool_result = .{ .id = 2, .name = "bash", .result = .{ .text = wire, .is_error = true } } }, false, true);
        try t.expectEqualStrings(expected, ui.records.items[1].failure_reason.?);
    }
}

test "tool diagnostics label failed background queries and subtask operations" {
    const t = std.testing;
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    for ([_][3][]const u8{
        .{ "background", "{\"error\":\"unknown background id\",\"id\":\"abc-9\"}", "unknown background id" },
        .{ "background", "InvalidBackgroundQuery", "invalid background query" },
        .{ "subagent_status", "UnknownSubagentId", "unknown subtask ID" },
        .{ "send_subagent_message", "SubagentFinished", "subtask no longer accepts messages" },
        .{ "cancel_subagent", "InvalidSubagentId", "invalid subtask ID" },
        .{ "subagent_status", "{\"report\":\"private\"}", "tool failed" },
    }, 1..) |row, id| {
        try emitToolUi(&ui, .{ .tool_result = .{ .id = id, .name = row[0], .result = .{ .text = row[1], .is_error = true } } });
        try t.expectEqualStrings(row[2], ui.records.items[ui.records.items.len - 1].failure_reason.?);
    }
    try t.expectEqualStrings("✗ subtask status", ui.records.items[2].body.items);
    try t.expectEqualStrings("✗ message subtask", ui.records.items[0].body.items);
    try t.expectEqualStrings("✗ cancel subtask", ui.records.items[1].body.items);
    try emitToolUi(&ui, .{ .tool_result = .{ .id = 7, .name = "subagent", .result = .{ .text = "InvalidSubagentTask", .is_error = true } } });
    try t.expectEqualStrings("Subtask launch failed · invalid task description", ui.records.items[0].body.items);
    try emitToolUi(&ui, .{ .tool_result = .{ .id = 8, .name = "get_subagent_result", .result = .{ .text = "UnknownSubagentId", .is_error = true } } });
    try t.expectEqualStrings("Subtask collection failed · unknown subtask ID", ui.records.items[1].body.items);
}

test "tool diagnostics reject clipped reasons in task panels and command rows" {
    const t = std.testing;
    for ([_]bool{ true, false }) |clipped| {
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        for ([_][]const u8{ "get_subagent_result", "subagent_status" }, 1..) |name, id| {
            try ui.applyEvent(.{ .tool_result = .{
                .id = id,
                .name = name,
                .result = .{ .text = p.ToolResult.steering_skip, .is_error = true, .truncated = !clipped },
            } }, clipped, true);
        }
        try t.expectEqualStrings("Subtask collection failed · result truncated", ui.records.items[0].body.items);
        try t.expectEqualStrings("result truncated", ui.records.items[1].failure_reason.?);
        try t.expectEqual(.failed, ui.records.items[1].command_spans.items[0].outcome);
    }
}

test "canceled terminal settles an active tool once unless its real result already arrived" {
    const t = std.testing;
    for ([_]bool{ false, true }) |got_result| {
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        try ui.applyEvent(.{ .tool_result = .{ .id = 4, .name = "first", .result = .{ .text = "ok" } } }, false, true);
        try ui.applyEvent(.{ .tool_started = .{ .id = 7, .name = "second" } }, false, true);
        const number = ui.active_tool.?.tool_number;
        if (got_result) {
            ui.requestCancel();
            try ui.applyEvent(.{ .tool_result = .{ .id = 7, .name = "second", .result = .{ .text = "ok" } } }, false, true);
        }
        for (0..2) |_| {
            try ui.applyEvent(.{ .finished = .{ .status = .canceled } }, false, true);
            try t.expectEqual(@as(usize, @intFromBool(!got_result)), ui.records.items.len);
            if (!got_result) try expectInterruptedToolRow(&ui.records.items[0], number, "second");
        }
    }
}

test "remote terminal keeps only a provisional tool discarded during cancellation" {
    const t = std.testing;
    const Case = enum { canceled, withdrawn, discarded_before_cancel, success, real_result };
    for ([_]Case{ .canceled, .withdrawn, .discarded_before_cancel, .success, .real_result }) |case| {
        var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .busy = true, .control_epoch = 1 } };
        var harness: UiFixture = .{};
        var ui = harness.init(&fake);
        defer harness.deinit(&ui);
        const key: p.ToolDisplayKey = .{ .generation = 8, .index = 5 };
        try pumpStageEvent(&ui, &fake, 1, .{ .tool_views = .{ .generation = key.generation, .phase = .begin } });
        try pumpStageEvent(&ui, &fake, 2, .{ .tool_view = .{ .key = key, .name = "read_file", .fields = .{ .path = .{ .text = "preview.txt" } } } });
        const number = ui.tool_views.get(key).?.tool_number;
        try ui.draw();
        testAcknowledgeFullFrame(&ui);
        if (case != .discarded_before_cancel) ui.requestCancel();
        try pumpStageEvent(&ui, &fake, 3, if (case == .withdrawn)
            .{ .tool_view = .{ .key = key, .name = "" } }
        else
            .{ .tool_views = .{ .generation = key.generation, .phase = .discard } });
        if (case == .discarded_before_cancel) ui.requestCancel();
        try t.expectEqual(@as(usize, 1), fake.cancels);
        if (case == .real_result) try pumpStageEvent(&ui, &fake, 4, .{ .tool_result = .{ .id = 7, .display_key = key, .name = "read_file", .result = .{ .text = "ok" } } });
        fake.snapshot.busy = false;
        try pumpStageEvent(&ui, &fake, if (case == .real_result) 5 else 4, .{ .finished = .{ .status = if (case == .success) .success else .canceled } });
        try ui.pumpDisplay(); // Remote terminals are delivered out of band through the Bridge.
        try t.expectEqual(if (case == .success) r.Status.success else .canceled, ui.last_terminal.?.status);
        var count: usize = 0;
        for (ui.records.items) |*row| {
            if (row.kind != .tool) continue;
            count += 1;
            if (case == .real_result) {
                try t.expectEqual(number, row.tool_number);
                try t.expectEqual(.success, row.command_spans.items[0].outcome);
            } else try expectInterruptedToolRow(row, number, "preview.txt");
        }
        try t.expectEqual(@as(usize, @intFromBool(case == .canceled)), count);
    }
}

test "cancel freezes the last actually acknowledged caption across a newer partial frame" {
    const t = std.testing;
    for ([_]bool{ false, true }) |discard| {
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        const first: p.ToolDisplayKey = .{ .generation = 9, .index = 0 };
        try ui.applyEvent(.{ .tool_views = .{ .generation = 9, .phase = .begin } }, false, true);
        try ui.applyEvent(.{ .tool_view = .{ .key = first, .name = "read_file", .fields = .{ .path = .{ .text = "painted.txt" } } } }, false, true);
        try ui.draw();
        testAcknowledgeFullFrame(&ui);
        try ui.applyEvent(.{ .tool_view = .{ .key = first, .name = "read_file", .fields = .{ .path = .{ .text = "renamed.txt" } } } }, false, true);
        try ui.applyEvent(.{ .tool_view = .{ .key = .{ .generation = 9, .index = 1 }, .name = "write_file" } }, false, true);
        try ui.draw();
        ui.frame_offset = ui.frame.len - 1;
        ui.finishFrame();
        ui.requestCancel();
        testAcknowledgeFullFrame(&ui); // Late ACK cannot replace the key or title selected by Esc.
        if (discard) try ui.applyEvent(.{ .tool_views = .{ .generation = 9, .phase = .discard } }, false, true);
        try ui.applyEvent(.{ .finished = .{ .status = .canceled } }, false, true);
        try t.expectEqual(@as(usize, 1), ui.records.items.len);
        try expectInterruptedToolRow(&ui.records.items[0], 1, "painted.txt");
        try t.expect(std.mem.find(u8, ui.records.items[0].body.items, "preview interrupted") != null);
    }
}

test "cancel before any complete visible preview frame does not invent a tool record" {
    for ([_]bool{ false, true }) |resize| {
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        try ui.applyEvent(.{ .tool_views = .{ .generation = 9, .phase = .begin } }, false, true);
        try ui.applyEvent(.{ .tool_view = .{ .key = .{ .generation = 9, .index = 0 }, .name = "read_file" } }, false, true);
        try ui.draw();
        if (resize) {
            testAcknowledgeFullFrame(&ui);
            ui.resize(.{ .rows = 6, .columns = 80 });
            try ui.draw();
            testAcknowledgeFullFrame(&ui); // Resize-only surface: no pending call was painted.
        } else {
            ui.frame_offset = 1;
            ui.finishFrame();
        }
        ui.requestCancel();
        try ui.applyEvent(.{ .finished = .{ .status = .canceled } }, false, true);
        try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);
    }
}

test "compact batch leaves the newer pending request visible for cancellation" {
    const t = std.testing;
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.size.rows = 7;
    try ui.applyEvent(.{ .tool_views = .{ .generation = 3, .phase = .begin } }, false, true);
    try ui.applyEvent(.{ .assistant_committed = &.{
        .{ .tool_call = .{ .id = "group", .name = "bash", .arguments = "{\"commands\":[{\"command\":\"one\"},{\"command\":\"two\"},{\"command\":\"three\"},{\"command\":\"four\"},{\"command\":\"five\"},{\"command\":\"six\"}]}" } },
        .{ .tool_call = .{ .id = "newer", .name = "read_file", .arguments = "{}" } },
    } }, false, true);
    for ([_][]const u8{ "bash", "read_file" }, 0..) |name, index| {
        try ui.applyEvent(.{ .tool_view = .{ .key = .{ .generation = 3, .index = index }, .name = name, .ready = true } }, false, true);
    }
    try ui.applyEvent(.{ .tool_views = .{ .generation = 3, .phase = .commit } }, false, true);
    try ui.draw();
    try t.expect(std.mem.find(u8, ui.frame, "batch_bash") != null);
    try t.expect(std.mem.find(u8, ui.frame, "one") != null);
    try t.expect(std.mem.find(u8, ui.frame, "read_file") != null);
    testAcknowledgeFullFrame(&ui);
    ui.requestCancel();
    try ui.applyEvent(.{ .tool_views = .{ .generation = 3, .phase = .discard } }, false, true);
    ui.clearToolCaptions(); // Not borrowed from either the view or canonical FIFO.
    try ui.applyEvent(.{ .finished = .{ .status = .canceled } }, false, true);
    const record = &ui.records.items[ui.records.items.len - 1];
    // Both calls fit. The last visible pending request owns cancellation.
    try expectInterruptedToolRow(record, 2, "request interrupted");
    try t.expect(std.mem.find(u8, record.lines[0], "read_file") != null);
}

test "interrupted running batch preserves measured children and does not call the rest skipped" {
    const t = std.testing;
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    try ui.applyEvent(.{ .tool_started = .{ .id = 7, .name = "bash" } }, false, true);
    try ui.applyEvent(.{ .batch_progress = .{ .id = 7, .index = 0, .total = 2, .command = "first", .phase = .succeeded, .duration_ms = 50, .exit_code = 0 } }, false, true);
    try ui.applyEvent(.{ .batch_progress = .{ .id = 7, .index = 1, .total = 2, .command = "second", .phase = .running, .started_ms = 100 } }, false, true);
    ui.requestCancel();
    try ui.applyEvent(.{ .finished = .{ .status = .canceled } }, false, true);
    const record = &ui.records.items[0];
    try record.layout(t.allocator, 80);
    try t.expect(!record.batch_not_started and std.mem.find(u8, record.lines[0], "canceled") != null);
    const rows = record.batch.?.rows;
    try t.expect(rows[0].phase == .succeeded and rows[0].duration_ms == 50 and rows[0].exit_code == 0);
    try t.expect(rows[1].phase == null and rows[1].duration_ms == null and rows[1].exit_code == null);
}

test "confirmed stop and Escape share ticket scoped cancel candidates" {
    const t = std.testing;
    const Outcome = enum { accepted, rejected, obsolete, takeover };
    const Order = enum { receipt_first, terminal_first, terminal_while_busy };
    for ([_]bool{ false, true }) |stop| for (std.meta.tags(Outcome)) |outcome| for (std.meta.tags(Order)) |order| {
        var fake = FakeRemote{};
        fake.snapshot.busy = true;
        var actions = FakeAsync{};
        defer actions.deinit();
        var cancel: p.Cancellation = .{};
        var bridge = bridge_module.Bridge.init(t.allocator, t.io, &cancel);
        defer bridge.deinit();
        var ui = remoteUi(&fake, &bridge, &cancel);
        defer ui.deinit();
        ui.connection.async_actions = actions.channel();
        try ui.applyEvent(.{ .tool_views = .{ .generation = 4, .phase = .begin } }, false, true);
        try ui.applyEvent(.{ .tool_view = .{ .key = .{ .generation = 4, .index = 0 }, .name = "read_file", .fields = .{ .path = .{ .text = "waiting.txt" } } } }, false, true);
        if (stop) {
            ui.activateStop();
            ui.stopKey(.right);
        }
        try ui.draw();
        testAcknowledgeFullFrame(&ui);
        if (stop) ui.stopKey(.enter) else ui.requestCancel();
        try t.expectEqual(@as(usize, 1), actions.next);
        try t.expect(if (stop) actions.requests[0].?.action == .cancel_clear else actions.requests[0].?.action == .cancel);
        try ui.applyEvent(.{ .tool_views = .{ .generation = 4, .phase = .discard } }, false, true);
        fake.snapshot.busy = order == .terminal_while_busy;
        const host = bridge.host();
        try host.emit_fn(host.context, .{ .finished = .{ .status = .canceled, .duration_ms = 42 } }, &cancel);
        if (order != .receipt_first) {
            try ui.finishReadyTask();
            ui.retryTerminalNotice();
            try t.expect(ui.busy == fake.snapshot.busy and ui.last_terminal.?.status == .canceled);
            for (ui.records.items) |row| try t.expect(row.kind != .tool); // No speculative receipt.
        }
        if (outcome == .takeover) fake.snapshot.control_epoch += 1; // Before the UI adopts its next snapshot.
        actions.complete(.none, if (outcome == .rejected) error.Rejected else null, outcome == .obsolete);
        ui.pumpAsync();
        if (order == .receipt_first) try ui.finishReadyTask();
        ui.retryTerminalNotice();
        try t.expect(ui.terminal_notice_pending == null);
        var calls: usize = 0;
        var notice_count: usize = 0;
        for (ui.records.items) |*row| {
            if (row.kind == .notice and std.mem.eql(u8, row.body.items, canceled_notice)) notice_count += 1;
            if (row.kind != .tool) continue;
            try t.expectEqual(0, notice_count);
            try expectInterruptedToolRow(row, 1, "waiting.txt");
            calls += 1;
        }
        try t.expectEqual(1, notice_count);
        try t.expectEqual(@as(usize, @intFromBool(outcome == .accepted)), calls);
    };
}

test "cancel decoration OOM still finishes the draft and publishes the actual terminal" {
    const t = std.testing;
    var fake = FakeRemote{};
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(t.allocator, t.io, &cancel);
    defer bridge.deinit();
    var fault = t.FailingAllocator.init(t.allocator, .{});
    var ui = remoteUi(&fake, &bridge, &cancel);
    defer ui.deinit();
    ui.allocator = fault.allocator();
    try ui.applyEvent(.{ .text = "unfinished assistant answer" }, false, true);
    const draft = ui.draft.?;
    try ui.applyEvent(.{ .tool_started = .{ .id = 3, .name = "bash" } }, false, true);
    try t.expect(try ui.editor.insert("my unsent input"));
    const host = bridge.host();
    try host.emit_fn(host.context, .{ .finished = .{ .status = .canceled, .detail = error.Canceled, .duration_ms = 456 } }, &cancel);
    fault.fail_index = fault.alloc_index;
    try ui.finishReadyTask();
    try t.expect(fault.has_induced_failure and ui.last_terminal.?.status == .canceled);
    try t.expect(!ui.busy and ui.mode == null and ui.active_tool == null and ui.draft == null);
    try t.expect(ui.records.items[draft].interrupted and ui.records.items[draft].stream.?.finished);
    try t.expectEqualStrings("my unsent input", ui.editor.bytes.items);
    fault.fail_index = std.math.maxInt(usize);
    ui.retryTerminalNotice();
    const notice = ui.records.items[ui.records.items.len - 1];
    try t.expect(notice.kind == .notice and notice.notice_duration_ms == 456);
    try t.expectEqualStrings(canceled_notice, notice.body.items);
    for (ui.records.items) |record| try t.expect(record.kind != .tool);
}

test "a narrow tool row shows a complete ordinal or leaves room for the command" {
    var row = Record{ .kind = .tool, .tool_number = 101 };
    defer row.deinit(std.testing.allocator);
    try row.setCommand(std.testing.allocator, .{ .kind = .bash, .label = "a command" }, .success, 350);
    for (1..24) |width| {
        try row.layout(std.testing.allocator, width);
        try std.testing.expect(text.styledWidth(row.lines[0]) <= width);
        if (width >= 13) {
            try std.testing.expect(std.mem.startsWith(u8, row.lines[0], "#101 "));
        } else try std.testing.expect(std.mem.findAny(u8, row.lines[0], "#+") == null);
        const available = if (width >= 13) width - "#101 ".len else width;
        if (available >= 4 + "  350ms".len) {
            try std.testing.expect(std.mem.endsWith(u8, row.lines[0], "  350ms" ++ theme.reset));
        } else try std.testing.expect(std.mem.find(u8, row.lines[0], theme.duration) == null);
    }
}

test "task tool numbering follows the display key into running and frozen rows, not execution rank" {
    const a = std.testing.allocator;
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    const first: p.ToolDisplayKey = .{ .generation = 27, .index = 9 };
    const other: p.ToolDisplayKey = .{ .generation = 27, .index = 1 };
    try emitToolUi(&ui, .{ .tool_views = .{ .generation = 27, .phase = .begin } });
    for ([_]p.ToolDisplayKey{ first, other }) |k| try emitToolUi(&ui, .{ .tool_view = .{ .key = k, .name = "bash" } });
    const waiting = try ui.waitingCommand(a, ui.tool_views.get(first).?.*, 30, null);
    defer a.free(waiting);
    try std.testing.expect(std.mem.startsWith(u8, waiting, "#1 "));
    for ([_]p.ToolDisplayKey{ other, first }) |k| try emitToolUi(&ui, .{ .tool_view = .{ .key = k, .name = "bash", .ready = true } });
    try emitToolUi(&ui, .{ .tool_views = .{ .generation = 27, .phase = .commit } });
    try emitToolUi(&ui, .{ .tool_started = .{ .id = 47, .name = "bash", .display_key = other } });
    const running = try ui.pendingCommand(a, 30);
    defer a.free(running);
    try std.testing.expect(std.mem.startsWith(u8, running, "#2 "));
    try emitToolUi(&ui, .{ .tool_result = .{ .id = 47, .name = "bash", .display_key = other, .result = .{ .text = "ok" } } });
    try emitToolUi(&ui, .{ .tool_result = .{ .id = 48, .name = "bash", .display_key = first, .result = .{ .text = "denied", .denied = true, .is_error = true } } });
    try std.testing.expectEqual(@as(u64, 2), ui.records.items[0].tool_number);
    try std.testing.expectEqual(@as(u64, 1), ui.records.items[1].tool_number);
    for (ui.records.items[0..2], [_][]const u8{ "#2 ", "#1 " }) |*row, prefix| {
        try row.layout(a, 30);
        try std.testing.expect(std.mem.startsWith(u8, row.lines[0], prefix));
    }
    try emitToolUi(&ui, .{ .assistant_committed = &.{.{ .text = "next phase" }} });
    try std.testing.expectEqual(@as(usize, 0), ui.stageCount());
    try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
    // A live steering message does not start a new worker task. Missing keys
    // (including historical result-only calls) never collapse by tool name.
    try emitToolUi(&ui, .{ .user_committed = .{ .id = 4, .text = "steer" } });
    const result: r.Event = .{ .tool_result = .{ .id = 49, .name = "bash", .result = .{ .text = "ok" } } };
    try emitToolUi(&ui, result);
    try std.testing.expectEqual(@as(u64, 3), ui.tool_views.last_number);
    try std.testing.expectEqual(@as(u64, 1), ui.records.items[ui.records.items.len - 1].tool_number);
    try ui.applyEvent(.{ .finished = .{ .status = .success } }, false, true);
    try emitToolUi(&ui, .{ .user_committed = .{ .id = 5, .text = "follow up" } });
    try emitToolUi(&ui, result);
    try std.testing.expectEqual(@as(u64, 1), ui.records.items[ui.records.items.len - 1].tool_number);
    try replayItem(&ui, a, .{ .user_committed = .{ .id = 6, .text = "restored turn" } });
    try replayItem(&ui, a, result);
    try std.testing.expectEqual(@as(u64, 1), ui.records.items[ui.records.items.len - 1].tool_number);
}
test "owner tool ordinals survive replay, absent begin, steering and canonical-only fallback" {
    const a = std.testing.allocator;
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    const key: p.ToolDisplayKey = .{ .generation = 5, .index = 0 };
    const result: r.Event = .{ .tool_result = .{ .id = 44, .name = "bash", .display_key = key, .result = .{ .text = "ok" } } };
    var item = session_client.Item{ .event = result, .tool_ordinal = 3, .history_replay = true, .storage = &.{}, .allocator = a };
    try ui.applyHistoryItem(&item);
    try std.testing.expectEqual(@as(u64, 3), ui.records.items[0].tool_number);
    item.event = .{ .user_committed = .{ .id = 7, .text = "steer" } };
    item.tool_ordinal = 7;
    try ui.applyHistoryItem(&item);
    try std.testing.expectEqual(@as(u64, 7), ui.tool_views.last_number);
    // The stream's begin/earlier preview were ACKed before this view attached.
    try ui.applyNumberedEvent(.{ .tool_view = .{ .key = key, .name = "bash", .ready = true } }, false, true, 8);
    try std.testing.expectEqual(@as(u64, 8), ui.tool_views.get(key).?.tool_number);
    try ui.applyNumberedEvent(.{ .tool_started = .{ .id = 44, .name = "bash", .display_key = key } }, false, true, 8);
    try std.testing.expectEqual(@as(u64, 8), ui.active_tool.?.tool_number);
    try ui.applyNumberedEvent(result, false, true, 8);
    try std.testing.expectEqual(@as(u64, 8), ui.records.items[ui.records.items.len - 1].tool_number);
    // Old archives have no owner ordinal. Reconstruct by retained result order
    // per canonical user row, not by the previous task's last known number.
    item.tool_ordinal = null;
    try ui.applyHistoryItem(&item);
    for (1..3) |expected| {
        try replayItem(&ui, a, result);
        try std.testing.expectEqual(@as(u64, expected), ui.records.items[ui.records.items.len - 1].tool_number);
    }
}

test "canonical caption keeps valid detail omitted by conservative preview extraction" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    const identity: p.ToolDisplayKey = .{ .generation = 30, .index = 0 };
    try emitToolUi(&ui, .{ .tool_views = .{ .generation = 30, .phase = .begin } });
    try emitToolUi(&ui, .{ .assistant_committed = &.{.{ .tool_call = .{ .id = "memory-list", .name = "memory", .arguments = "{\"action\":\"list\",\"topic\":null}" } }} });
    try emitToolUi(&ui, .{ .tool_view = .{ .key = identity, .name = "memory", .ready = true } });
    try emitToolUi(&ui, .{ .tool_started = .{ .id = 1, .name = "memory", .display_key = identity } });
    try std.testing.expectEqualStrings("list core/index", ui.active_tool.?.caption.label);
    try std.testing.expectEqual(ui.tool_calls.items.items.len, ui.tool_calls.cursor);
}
test "bounded tool window keeps the first actual execution visible in a full batch" {
    const a = std.testing.allocator;
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.size.rows = 10;
    ui.mode = .calling_model;
    const screen = try a.create(@import("../tests/regular_screen.zig").Screen);
    defer a.destroy(screen);
    screen.* = .{ .rows = 10 };
    try emitToolUi(&ui, .{ .tool_views = .{ .generation = 31, .phase = .begin } });
    for (0..64) |i| try emitToolUi(&ui, .{ .tool_view = .{
        .key = .{ .generation = 31, .index = i },
        .name = "bash",
        .fields = .{ .command = .{ .text = if (i == 0) "FIRST_ACTIVE_TOOL" else "queued" } },
        .ready = true,
    } });
    try emitToolUi(&ui, .{ .tool_views = .{ .generation = 31, .phase = .commit } });
    try emitToolUi(&ui, .{ .tool_started = .{ .id = 1, .name = "bash", .display_key = .{ .generation = 31, .index = 0 } } });
    try replayToolFrame(&ui, screen);
    try std.testing.expectEqual(screen.rows - 1, screen.row + ui.tail_cursor_rows_up);
    try std.testing.expect(screen.visible("FIRST_ACTIVE_TOOL"));
    try std.testing.expectEqual(@as(usize, 1), screen.count("FIRST_ACTIVE_TOOL"));
    try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);
}
test "raw write deltas alone never display JSON or invent execution" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    ui.mode = .calling_model;
    const host = bridge.host();
    const previews = [_]r.Event{
        .{ .tool_preview = .{ .index = 2, .arguments = "", .write_file = true, .argument_bytes = 0 } },
        .{ .tool_preview = .{ .index = 2, .arguments = "RAW_WRITE_BYTES", .write_file = true, .argument_bytes = 4096 } },
    };
    for (previews) |event_| {
        try host.emit_fn(host.context, event_, &cancel);
        var item = bridge.pop().?;
        defer item.deinit();
        try ui.event(item);
        try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);
        try std.testing.expect(ui.active_tool == null);
        try ui.draw();
        try std.testing.expect(std.mem.find(u8, ui.frame, "Preparing write") == null);
        try std.testing.expect(std.mem.find(u8, ui.frame, "receiving arguments") == null);
        try std.testing.expect(std.mem.find(u8, ui.frame, "received") == null);
        try std.testing.expect(std.mem.find(u8, ui.frame, "RAW_WRITE_BYTES") == null);
        try std.testing.expect(std.mem.find(u8, ui.frame, "+3") == null);
        testAcknowledgeFullFrame(&ui);
    }
    const events = [_]r.Event{
        .{ .assistant_committed = &.{.{ .tool_call = .{ .id = "write-2", .name = "write_file", .arguments = "{\"path\":\"preview.txt\"}" } }} },
        .{ .tool_started = .{ .id = 7, .name = "write_file" } },
        .{ .tool_result = .{ .id = 7, .name = "write_file", .result = .{ .text = "written", .file_stats = .{ .changes = .{ .added = 3, .removed = 2 } } } } },
    };
    for (events, 0..) |event_, index| {
        try host.emit_fn(host.context, event_, &cancel);
        var item = bridge.pop().?;
        defer item.deinit();
        try ui.event(item);
        if (index < 2) try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);
        try ui.draw();
        try std.testing.expect(std.mem.find(u8, ui.frame, "Preparing write") == null);
        try std.testing.expect(std.mem.find(u8, ui.frame, "receiving arguments") == null);
        if (index == 0) {
            try std.testing.expect(ui.active_tool == null);
            try std.testing.expect(std.mem.find(u8, ui.frame, "preview.txt") == null);
        } else if (index == 1) {
            try std.testing.expect(ui.active_tool != null);
            const flow_prefix = (comptime theme.runningDot(.dark, 0).tone) ++ "•" ++ theme.tool_name ++ " write_file " ++ theme.flow_band[0] ++ "p";
            try std.testing.expect(std.mem.find(u8, ui.frame, flow_prefix) != null);
            try std.testing.expect(std.mem.find(u8, ui.frame, "+3") == null);
        } else {
            try std.testing.expect(ui.active_tool == null);
            try std.testing.expect(std.mem.find(u8, ui.frame, "preview.txt") != null);
            try std.testing.expect(std.mem.find(u8, ui.frame, "+3") != null);
        }
        testAcknowledgeFullFrame(&ui);
    }
    try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
    try std.testing.expect(std.mem.find(u8, ui.records.items[0].body.items, "+3") != null);
    try std.testing.expect(std.mem.find(u8, ui.records.items[0].body.items, "-2") != null);
    const pause_result: r.Terminal = .{ .status = .paused, .detail = error.RoundLimit };
    ui.last_terminal = pause_result;
    ui.setNotice(.quiet, Ui.terminalNotice(pause_result));
    ui.queueTerminalNotice(pause_result);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const notice = try ui.hint(arena.allocator(), ui.connection.current());
    try std.testing.expectEqualStrings("Use /login to sign in to the selected provider.", notice);
    for ([_][]const u8{ "Paused", "round limit", "RoundLimit", "preview.txt", "RAW_WRITE_BYTES" }) |forbidden|
        try std.testing.expect(std.mem.find(u8, notice, forbidden) == null);
    try std.testing.expectEqual(NoticeLevel.failure, ui.records.items[ui.records.items.len - 1].notice_level);
    try std.testing.expectEqualStrings(Ui.terminalNotice(pause_result), ui.records.items[ui.records.items.len - 1].body.items);
    try std.testing.expect(std.mem.find(u8, ui.records.items[ui.records.items.len - 1].body.items, "RoundLimit") == null);
}
test "tool animation is transient and raw tool JSON never enters displayed records" {
    for ([_][]const u8{ "memory", "bash", "read_file", "write_file" }) |name| {
        var cancel: p.Cancellation = .{};
        var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
        defer bridge.deinit();
        var ui = fixtureUi(&bridge, &cancel);
        defer ui.deinit();
        ui.mode = .executing_tool;
        const host = bridge.host();
        const arguments = if (std.mem.eql(u8, name, "bash")) "{\"command\":\"date\"}" else if (std.mem.eql(u8, name, "memory")) "{\"action\":\"read\",\"topic\":\"core\"}" else "{\"path\":\"src/example.zig\"}";
        try ui.captureToolCaptions(&.{.{ .tool_call = .{ .id = "fixture-call", .name = name, .arguments = arguments } }});
        try host.emit_fn(host.context, .{ .tool_started = .{ .id = 7, .name = name } }, &cancel);
        var item = bridge.pop().?;
        try ui.event(item);
        item.deinit();
        try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);
        try ui.draw();
        try std.testing.expect(std.mem.find(u8, ui.frame, activity.spinner(0)) != null);
        const command_tail = if (std.mem.eql(u8, name, "bash")) "ate" else if (std.mem.eql(u8, name, "memory")) "ead core" else "rc/example.zig";
        try std.testing.expect(std.mem.find(u8, ui.frame, command_tail) != null);
        const tool_prefix = (comptime theme.runningDot(.dark, 0).tone) ++ "•" ++ theme.tool_name;
        try std.testing.expect(std.mem.find(u8, ui.frame, tool_prefix) != null);
        try std.testing.expect(std.mem.find(u8, ui.frame, "#7") == null);
        try std.testing.expect(std.mem.find(u8, ui.frame, "Running memory") == null);
        try std.testing.expect(std.mem.find(u8, ui.frame, "Running bash") == null);
        testAcknowledgeFullFrame(&ui);
        ui.clock_ms = 120;
        try ui.draw();
        try std.testing.expect(std.mem.find(u8, ui.frame, activity.spinner(120)) != null);
        testAcknowledgeFullFrame(&ui);
        try host.emit_fn(host.context, .{ .tool_preview = .{ .index = 0, .arguments = "{\"hidden-tool-argument\":1}" } }, &cancel);
        item = bridge.pop().?;
        try ui.event(item);
        item.deinit();
        try host.emit_fn(host.context, .{ .tool_result = .{ .id = 7, .name = name, .result = .{ .text = "{\"hidden-tool-output\":1}" } } }, &cancel);
        item = bridge.pop().?;
        try ui.event(item);
        item.deinit();
        try std.testing.expect(ui.active_tool == null);
        try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
        try ui.replaceCommitted(&.{.{ .text = "{\"requested-answer\":1}" }}, false, true);
        try ui.draw();
        try std.testing.expect(std.mem.find(u8, ui.frame, "hidden-tool-") == null);
        try std.testing.expect(std.mem.find(u8, ui.frame, "requested-answer") != null);
        try std.testing.expect(std.mem.find(u8, ui.frame, "completed") == null);
        testAcknowledgeFullFrame(&ui);
    }
}
test "one blank precedes the first pending tool and tools stay contiguous" {
    for ([_][]const u8{ "bash", "read_file", "write_file", "memory" }) |name| {
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        var screen: @import("../tests/regular_screen.zig").Screen = .{};
        _ = try ui.add(.user, "tool-user-end");
        try replayToolFrame(&ui, &screen);
        const args = if (std.mem.eql(u8, name, "bash")) "{\"command\":\"target-one\"}" else if (std.mem.eql(u8, name, "memory")) "{\"action\":\"read\",\"topic\":\"target-one\"}" else "{\"path\":\"target-one\"}";
        try ui.captureToolCaptions(&.{.{ .tool_call = .{ .id = "gap-one", .name = name, .arguments = args } }});
        ui.active_tool = .{ .id = 1, .tool_number = ui.tool_views.takeNumber(), .caption = try ui.executionCaption(name, null), .started_ms = 0 };
        try ui.draw();
        try screen.replay(ui.frame);
        try expectBlankBetween(&screen, "tool-user-end", "target-one");
        try std.testing.expectEqual(screen.rows - 1, screen.row);
        testAcknowledgeFullFrame(&ui);
        try ui.toolCompleted(ui.active_tool.?.tool_number, ui.active_tool.?.caption, .{ .text = "{}" }, false);
        ui.clearActiveTool();
        try ui.draw();
        try screen.replay(ui.frame);
        try expectBlankBetween(&screen, "tool-user-end", "target-one");
        testAcknowledgeFullFrame(&ui);
        const second: presentation.Caption = .{ .kind = .read, .label = "target-two" };
        ui.active_tool = .{ .id = 2, .tool_number = ui.tool_views.takeNumber(), .caption = .{ .kind = .read, .label = try std.testing.allocator.dupe(u8, second.label) }, .started_ms = 0 };
        try ui.draw();
        try screen.replay(ui.frame);
        var first_row: ?usize = null;
        var second_row: ?usize = null;
        for (screen.grid, 0..) |line, row| {
            if (std.mem.indexOf(u8, &line, "target-one") != null) first_row = row;
            if (std.mem.indexOf(u8, &line, "target-two") != null) second_row = row;
        }
        try std.testing.expect(first_row != null and second_row != null);
        try std.testing.expectEqual(first_row.? + 1, second_row.?);
        // Two released tool rows above the one-row tool body and hinted footer.
        try std.testing.expectEqual(screen.rows - 1, screen.row);
        testAcknowledgeFullFrame(&ui);
    }
}
test "same batch bash calls own contiguous pending and result rows with FIFO labels" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    const host = bridge.host();
    try host.emit_fn(host.context, .{ .assistant_committed = &.{
        .{ .tool_call = .{ .id = "one", .name = "bash", .arguments = "{\"command\":\"date\"}" } },
        .{ .tool_call = .{ .id = "two", .name = "bash", .arguments = "{\"command\":\"pwd\"}" } },
    } }, &cancel);
    var item = bridge.pop().?;
    try ui.event(item);
    item.deinit();
    // A preparation failure without started consumes only its own caption.
    try host.emit_fn(host.context, .{ .tool_result = .{ .id = 1, .name = "bash", .result = .{ .text = "hidden-error-json", .is_error = true } } }, &cancel);
    item = bridge.pop().?;
    try ui.event(item);
    item.deinit();
    try host.emit_fn(host.context, .{ .tool_started = .{ .id = 2, .name = "bash" } }, &cancel);
    item = bridge.pop().?;
    try ui.event(item);
    item.deinit();
    try std.testing.expectEqualStrings("pwd", ui.active_tool.?.caption.label);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try ui.draw();
    try screen.replay(ui.frame);
    var failed_row: ?usize = null;
    var pending_row: ?usize = null;
    // The screen fixture renders non-ASCII glyphs as `~`, so the failed row is
    // located by its ASCII frame rather than by the `✗` marker itself.
    for (screen.grid, 0..) |line, row| {
        if (std.mem.find(u8, &line, "date") != null) failed_row = row;
        if (std.mem.find(u8, &line, "pwd") != null) pending_row = row;
    }
    try std.testing.expect(failed_row != null and pending_row != null);
    try std.testing.expectEqual(failed_row.? + 2, pending_row.?);
    try std.testing.expect(std.mem.startsWith(u8, &screen.grid[failed_row.? + 1], "  ~ command failed"));
    try std.testing.expectEqual(screen.rows - 1, screen.row);
    testAcknowledgeFullFrame(&ui);
    try host.emit_fn(host.context, .{ .tool_result = .{ .id = 2, .name = "bash", .result = .{ .text = "hidden-output-json" } } }, &cancel);
    item = bridge.pop().?;
    try ui.event(item);
    item.deinit();
    try std.testing.expectEqual(@as(usize, 2), ui.records.items.len);
    try std.testing.expectEqualStrings("✗ bash date", ui.records.items[0].body.items);
    try std.testing.expectEqualStrings("command failed", ui.records.items[0].failure_reason.?);
    try std.testing.expectEqualStrings("✓ bash pwd", ui.records.items[1].body.items);
    try ui.draw();
    try std.testing.expect(!ui.records.items[0].output);
    try std.testing.expect(!ui.records.items[0].pending_output);
    try std.testing.expect(!ui.records.items[1].pending_output);
    try std.testing.expectEqual(@as(usize, 2), ui.records.items[0].lines.len);
    try std.testing.expectEqual(@as(usize, 1), ui.records.items[1].lines.len);
    try std.testing.expect(std.mem.find(u8, ui.frame, " date ✗") == null); // The previous result is not rewritten.
    try std.testing.expect(std.mem.find(u8, ui.frame, theme.reset ++ theme.muted ++ "✓" ++ theme.muted ++ " bash " ++ theme.muted ++ "pwd") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "hidden-") == null);
    try screen.replay(ui.frame);
    failed_row = null;
    pending_row = null;
    for (screen.grid, 0..) |line, row| {
        if (std.mem.find(u8, &line, "date") != null) failed_row = row;
        if (std.mem.find(u8, &line, "pwd") != null) pending_row = row;
    }
    try std.testing.expect(failed_row != null and pending_row != null);
    try std.testing.expectEqual(failed_row.? + 2, pending_row.?);
    try std.testing.expect(std.mem.startsWith(u8, &screen.grid[failed_row.? + 1], "  ~ command failed"));
    // The detail stays with the first call; the second caption is the
    // last body row, directly followed by the hint and composer.
    try std.testing.expectEqual(pending_row.? + 3, screen.row);
    testAcknowledgeFullFrame(&ui);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, " date ✗") == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, " pwd") == null);
}
