test "replayed image and unknown calls keep their names and targets" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.applying_history = true;
    try ui.applyEvent(.{ .assistant_committed = &.{
        .{ .tool_call = .{ .id = "img", .name = "read_image", .arguments = "{\"path\":\"shots/a.png\",\"question\":\"private\"}" } },
        .{ .tool_call = .{ .id = "odd", .name = "frobnicate", .arguments = "{\"command\":\"ls\",\"token\":\"secret\"}" } },
    } }, false, true);
    try ui.applyEvent(.{ .tool_result = .{ .id = 1, .name = "read_image", .result = .{ .text = "{}" } } }, false, true);
    try ui.applyEvent(.{ .tool_result = .{ .id = 2, .name = "frobnicate", .result = .{ .text = "{}" } } }, false, true);
    ui.applying_history = false;
    try std.testing.expectEqual(@as(usize, 2), ui.records.items.len);
    try std.testing.expectEqualStrings("✓ read_image shots/a.png", ui.records.items[0].body.items);
    try std.testing.expectEqualStrings("✓ frobnicate ls", ui.records.items[1].body.items);
    try std.testing.expect(std.mem.indexOf(u8, ui.records.items[1].body.items, "secret") == null);
}
test "failed tool rows keep the bounded reason while the target clips" {
    const a = std.testing.allocator;
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    try ui.applyEvent(.{ .assistant_committed = &.{
        .{ .tool_call = .{ .id = "call-1", .name = "write_file", .arguments = "{\"path\":\"tests/unit/app/session_host_test.zig\",\"content\":\"x\"}" } },
    } }, false, true);
    try ui.applyEvent(.{ .tool_result = .{ .id = 1, .name = "write_file", .result = .{ .text = "AccessDenied", .is_error = true, .duration_ms = 45 } } }, false, true);
    const record = &ui.records.items[ui.records.items.len - 1];
    try std.testing.expect(record.command_row);
    try std.testing.expect(std.mem.startsWith(u8, record.body.items, "✗ write_file "));
    try std.testing.expect(std.mem.indexOf(u8, record.body.items, "AccessDenied") == null);
    try std.testing.expectEqualStrings("AccessDenied", record.failure_reason.?);
    try record.layout(a, 40);
    try std.testing.expectEqual(@as(usize, 2), record.lines.len);
    try std.testing.expect(std.mem.startsWith(u8, record.lines[0], "#01 " ++ theme.reset ++ theme.failure ++ "✗"));
    try std.testing.expect(std.mem.indexOf(u8, record.lines[0], "...") != null);
    try std.testing.expect(std.mem.find(u8, record.lines[0], "45ms") == null);
    try std.testing.expectEqualStrings(theme.failure ++ "  ↳ AccessDenied" ++ theme.reset, record.lines[1]);
    const output = @import("markdown_writer.zig");
    try std.testing.expect(output.displayWidth(record.lines[0]) <= 40);
    for ([_]usize{ 1, 2, 3, 4, 5, 6, 11, 12, 200 }) |columns| {
        try record.layout(a, columns);
        try std.testing.expectEqual(@as(usize, 2), record.lines.len);
        for (record.lines) |line| {
            try std.testing.expect(std.unicode.utf8ValidateSlice(line));
            try std.testing.expect(output.displayWidth(line) <= columns);
        }
        try std.testing.expect(std.mem.indexOf(u8, record.lines[0], "AccessDenied") == null);
        if (columns == 12) try std.testing.expectEqualStrings(theme.failure ++ "  ↳ Acces..." ++ theme.reset, record.lines[1]);
        if (columns == 200) {
            try std.testing.expect(std.mem.indexOf(u8, record.lines[0], "tests/unit/app/session_host_test.zig") != null);
            try std.testing.expectEqualStrings(theme.failure ++ "  ↳ AccessDenied" ++ theme.reset, record.lines[1]);
        }
    }
}
test "replayed history keeps file counters and local command output rows" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.applying_history = true;
    try ui.applyEvent(.{ .assistant_committed = &.{
        .{ .tool_call = .{ .id = "call-1", .name = "write_file", .arguments = "{\"path\":\"src/main.zig\",\"content\":\"x\"}" } },
    } }, false, true);
    try ui.applyEvent(.{ .tool_result = .{ .id = 1, .name = "write_file", .result = .{ .text = "written", .file_stats = .{ .changes = .{ .modified = 1, .added = 12, .removed = 3 } } } } }, false, true);
    // A saved !command restores its own tool row plus the bounded output row.
    try ui.applyEvent(.{ .assistant_committed = &.{
        .{ .tool_call = .{ .id = "local_command_7", .name = "bash", .arguments = "{\"command\":\"printf hi\"}" } },
    } }, false, true);
    try ui.applyEvent(.{ .tool_result = .{ .id = 2, .name = "bash", .local = true, .result = .{ .text = "{\"stdout\":\"hi\"}" } } }, false, true);
    ui.applying_history = false;
    var write_rows: usize = 0;
    var output_rows: usize = 0;
    for (ui.records.items) |record| {
        if (record.kind != .tool) continue;
        if (record.command_row) {
            if (std.mem.indexOf(u8, record.body.items, "~1 +12 -3 lines")) |_| write_rows += 1;
        } else if (std.mem.indexOf(u8, record.body.items, "hi") != null) output_rows += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), write_rows);
    try std.testing.expectEqual(@as(usize, 1), output_rows);
}
test "thinking keeps Markdown syntax literal while assistant answers still render it" {
    const a = std.testing.allocator;
    var thinking_record: Record = .{ .kind = .reasoning };
    defer thinking_record.deinit(a);
    try thinking_record.append(a, "# **plan** - `step` | a | b |");
    try thinking_record.layout(a, 80);
    const thinking_lines = thinking_record.lines;
    try std.testing.expectEqual(@as(usize, 1), thinking_lines.len);
    for (thinking_lines, [_][]const u8{"# **plan** - `step` | a | b |"}) |line, literal| {
        try std.testing.expect(std.mem.find(u8, line, literal) != null);
        try std.testing.expect(std.mem.startsWith(u8, line, theme.reset ++ theme.thinking));
        for ([_][]const u8{ theme.heading, theme.inline_code, theme.code, theme.link, theme.strong, theme.muted, theme.success, theme.failure, theme.caution }) |style|
            try std.testing.expect(std.mem.find(u8, line, style) == null);
    }
    var answer: Record = .{ .kind = .assistant };
    defer answer.deinit(a);
    try answer.append(a, "# plan");
    try answer.layout(a, 80);
    const answer_lines = answer.lines;
    try std.testing.expectEqual(@as(usize, 1), answer_lines.len);
    try std.testing.expect(std.mem.find(u8, answer_lines[0], "plan") != null);
    try std.testing.expect(std.mem.find(u8, answer_lines[0], "# plan") == null);
}
test "live row replaces thinking with colored prose then streams normal Markdown" {
    const t = std.testing;
    try text.initLocale();
    for ([_]bool{ false, true }) |natural| {
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        var screen: @import("../tests/regular_screen.zig").Screen = .{};
        ui.natural_flow = natural;
        if (natural) {
            screen.row = 2;
            ui.entry_origin = .{ .size = ui.size, .row = screen.row };
        }
        ui.mode = .calling_model;
        _ = try ui.add(.user, "live-task");
        try emitToolUi(&ui, .{ .reasoning = "thinking-now" });
        try ui.draw();
        try t.expect(std.mem.find(u8, ui.frame, theme.thinking ++ "thinking-now") != null);
        try screen.replay(ui.frame);
        testAcknowledgeFullFrame(&ui);
        const slot = for (screen.grid[0..screen.rows], 0..) |line, row| {
            if (std.mem.find(u8, &line, "thinking-now") != null) break row;
        } else return error.MissingThinking;
        try emitToolUi(&ui, .{ .text = "checking-now" });
        try ui.draw();
        try t.expect(!std.mem.eql(u8, theme.thinking, theme.live_text));
        try t.expect(std.mem.find(u8, ui.frame, theme.live_text ++ "checking-now") != null);
        try screen.replay(ui.frame);
        testAcknowledgeFullFrame(&ui);
        try t.expect(std.mem.find(u8, &screen.grid[slot], "checking-now") != null);
        try t.expectEqual(@as(usize, 0), screen.count("thinking-now"));
        try emitToolUi(&ui, .{ .text = "\n# Next step\n" });
        try ui.draw();
        try t.expect(std.mem.find(u8, ui.frame, theme.live_text) == null);
        try t.expect(std.mem.find(u8, ui.frame, theme.heading) != null);
        try screen.replay(ui.frame);
        testAcknowledgeFullFrame(&ui);
        try t.expectEqual(@as(usize, 1), screen.count("checking-now"));
        try t.expect(screen.visible("Next step") and !screen.visible("# Next step"));
    }
}
test "waiting tool motion follows interleaved previews and stops during approval" {
    const t = std.testing;
    var fake = FakeRemote{ .snapshot = .{ .available = true, .busy = true, .control_epoch = 1 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    ui.mode = .calling_model;
    ui.clock_ms = 900;
    try emitToolUi(&ui, .{ .tool_views = .{ .generation = 1, .phase = .begin } });
    try emitToolUi(&ui, .{ .tool_preview = .{ .index = 0, .arguments = "private-argument" } });
    try ui.draw();
    try t.expect(std.mem.find(u8, ui.frame, theme.preview_band[0]) != null);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    try t.expect(screen.visible("Tool~") and !screen.visible("private-argument"));
    try t.expect(screen.visible("Waiting for response") and !screen.visible("#01"));

    const first: r.ToolView = .{ .key = .{ .generation = 1, .index = 0 }, .name = "read_file", .fields = .{ .path = .{ .text = "first.txt" } } };
    const second: r.ToolView = .{ .key = .{ .generation = 1, .index = 1 }, .name = "read_file", .fields = .{ .path = .{ .text = "second.txt" } } };
    try emitToolUi(&ui, .{ .tool_view = first });
    try emitToolUi(&ui, .{ .tool_view = second });
    const pulse = theme.reset ++ (comptime theme.neutralPulse(900, 0)) ++ "·" ++ theme.tool_name;
    const still = theme.reset ++ theme.muted ++ "·" ++ theme.tool_name ++ " read_file ";
    try ui.draw();
    try t.expect(std.mem.find(u8, ui.frame, still) != null);
    try t.expect(std.mem.find(u8, ui.frame, pulse) != null);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    const cursor = screen.row;
    try emitToolUi(&ui, .{ .tool_view = first });
    try ui.draw();
    try t.expect(std.mem.find(u8, ui.frame, pulse) != null);
    try t.expect(std.mem.find(u8, ui.frame, still) != null);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    try t.expectEqual(cursor, screen.row);
    try t.expect(screen.visible("~ read_file  first.txt") and screen.visible("~ read_file  second.txt"));
    try t.expect(ui.active_tool == null);

    ui.mode = .awaiting_permission;
    try ui.draw();
    try t.expect(std.mem.find(u8, ui.frame, still) != null);
    try t.expect(std.mem.find(u8, ui.frame, theme.preview_band[0]) == null);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    try t.expect(screen.visible("Approval required"));
}
test "live row goes from thinking through an incomplete tool name to one result" {
    const t = std.testing;
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    ui.mode = .calling_model;
    _ = try ui.add(.user, "live-task");
    const key: p.ToolDisplayKey = .{ .generation = 1, .index = 0 };
    try emitToolUi(&ui, .{ .tool_views = .{ .generation = 1, .phase = .begin } });
    try emitToolUi(&ui, .{ .reasoning = "thinking-now" });
    try replayToolFrame(&ui, &screen);
    const slot = for (screen.grid[0..screen.rows], 0..) |line, row| {
        if (std.mem.find(u8, &line, "thinking-now") != null) break row;
    } else return error.MissingThinking;
    try emitToolUi(&ui, .{ .text = " " });
    try emitToolUi(&ui, .{ .tool_preview = .{ .index = 0, .arguments = "private-argument" } });
    try replayToolFrame(&ui, &screen);
    try t.expect(std.mem.find(u8, &screen.grid[slot], "Tool") != null);
    try t.expect(!screen.visible("thinking-now") and !screen.visible("private-argument") and !screen.visible("#01"));
    try t.expect(ui.active_tool == null and ui.draft == null);
    try emitToolUi(&ui, .{ .tool_view = .{ .key = key, .name = "read_file", .fields = .{ .path = .{ .text = "slot.txt" } } } });
    try replayToolFrame(&ui, &screen);
    try t.expect(std.mem.find(u8, &screen.grid[slot], "slot.txt") != null);
    try t.expect(!screen.visible("Tool"));
    try emitToolUi(&ui, .{ .assistant_committed = &.{ .{ .text = " " }, .{ .tool_call = .{ .id = "read", .name = "read_file", .arguments = "{\"path\":\"slot.txt\"}" } } } });
    try emitToolUi(&ui, .{ .tool_view = .{ .key = key, .name = "read_file", .ready = true } });
    try emitToolUi(&ui, .{ .tool_views = .{ .generation = 1, .phase = .commit } });
    try emitToolUi(&ui, .{ .tool_started = .{ .id = 1, .name = "read_file", .display_key = key } });
    try replayToolFrame(&ui, &screen);
    try t.expect(std.mem.find(u8, &screen.grid[slot], "slot.txt") != null);
    try emitToolUi(&ui, .{ .tool_result = .{ .id = 1, .name = "read_file", .display_key = key, .result = .{ .text = "{}", .file_stats = .{ .read = 1 } } } });
    try replayToolFrame(&ui, &screen);
    try t.expect(std.mem.find(u8, &screen.grid[slot], "slot.txt") != null);
    try t.expectEqual(@as(usize, 1), screen.count("slot.txt"));
    try t.expectEqual(@as(usize, 2), ui.records.items.len);
}
test "a full tool window keeps the editor fixed from thinking to preview and result" {
    const t = std.testing;
    for ([_]bool{ false, true }) |natural| {
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        var screen: @import("../tests/regular_screen.zig").Screen = .{};
        ui.natural_flow = natural;
        if (natural) {
            screen.row = 2;
            ui.entry_origin = .{ .size = ui.size, .row = screen.row };
        }
        ui.busy = true;
        _ = try ui.editor.insert("draft");
        _ = try ui.add(.user, "roll-task");
        for ([_][]const u8{ "one.txt", "two.txt", "three.txt" }) |label| {
            try ui.toolCompleted(null, .{ .kind = .read, .label = label }, .{ .text = "" }, false);
        }
        try replayToolFrame(&ui, &screen);
        try expectBlankBetween(&screen, "roll-task", "one.txt");
        const cursor = screen.row;
        const height = ui.tail_height;
        try emitToolUi(&ui, .{ .tool_views = .{ .generation = 1, .phase = .begin } });
        try emitToolUi(&ui, .{ .reasoning = "before-four" });
        try replayToolFrame(&ui, &screen);
        try t.expectEqual(cursor, screen.row);
        try expectAdjacentRows(&screen, "three.txt", "before-four");
        try emitToolUi(&ui, .{ .tool_preview = .{ .index = 0, .arguments = "" } });
        try replayToolFrame(&ui, &screen);
        try t.expectEqual(cursor, screen.row);
        try t.expectEqual(height, ui.tail_height);
        try t.expect(!screen.visible("before-four") and !screen.visible("one.txt"));
        try expectBlankBetween(&screen, "roll-task", "two.txt");
        try expectAdjacentRows(&screen, "two.txt", "three.txt");
        try expectAdjacentRows(&screen, "three.txt", "Tool");
        try emitToolUi(&ui, .{ .tool_started = .{ .id = 4, .name = "read_file" } });
        try replayToolFrame(&ui, &screen);
        try t.expectEqual(cursor, screen.row);
        try emitToolUi(&ui, .{ .tool_result = .{ .id = 4, .name = "read_file", .result = .{ .text = "{}" } } });
        try replayToolFrame(&ui, &screen);
        try t.expectEqual(cursor, screen.row);
        try t.expectEqual(height, ui.tail_height);
        try t.expect(std.mem.indexOf(u8, &screen.grid[cursor], "draft") != null);
    }
}
test "live row discards unnamed tools on retry and cancel without consuming an ordinal" {
    const t = std.testing;
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    ui.mode = .calling_model;
    for (1..3) |generation| {
        try emitToolUi(&ui, .{ .tool_views = .{ .generation = generation, .phase = .begin } });
        try emitToolUi(&ui, .{ .reasoning = "new-attempt" });
        try replayToolFrame(&ui, &screen);
        try t.expect(screen.visible("new-attempt"));
        try emitToolUi(&ui, .{ .tool_preview = .{ .index = 0, .arguments = "" } });
        try emitToolUi(&ui, .{ .reasoning = "late-thinking" });
        try replayToolFrame(&ui, &screen);
        try t.expect(screen.visible("Tool") and !screen.visible("late-thinking"));
        if (generation == 1) {
            try emitToolUi(&ui, .{ .tool_views = .{ .generation = generation, .phase = .discard } });
        } else {
            try ui.applyEvent(.{ .finished = .{ .status = .canceled } }, false, true);
        }
        try replayToolFrame(&ui, &screen);
        try t.expectEqual(@as(usize, 0), screen.count("Tool"));
        try t.expect(!ui.toolsPending() and ui.tool_views.last_number == 0 and ui.records.items.len == 0);
    }
}
test "thinking scrolls in one row and body replaces it without retaining reasoning" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try ui.appendDraft(.reasoning, "think-one\nthink-two\nthink-three\nthink-four");
    try ui.draw();
    try screen.replay(ui.frame);
    for ([_][]const u8{ "think-one", "think-two", "think-three" }) |marker| try std.testing.expect(!screen.visible(marker));
    try std.testing.expect(screen.visible("think-four"));
    // The reasoning row sits above the gap, fixture notice and composer.
    try std.testing.expectEqual(screen.rows - 1, screen.row);
    try std.testing.expectEqual(@as(usize, 4), ui.frame_height);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expect(!ui.records.items[0].output);
    try ui.appendDraft(.reasoning, "\nthink-five\nthink-six");
    try ui.draw();
    try screen.replay(ui.frame);
    for ([_][]const u8{ "think-two", "think-three", "think-four", "think-five" }) |marker| try std.testing.expect(!screen.visible(marker));
    try std.testing.expect(screen.visible("think-six"));
    for (screen.history[0..screen.history_len]) |line| try std.testing.expect(std.mem.find(u8, &line, "think-") == null);
    testAcknowledgeFullFrame(&ui);

    try ui.appendDraft(.assistant, "partial-answer\x1b[2J");
    try ui.appendDraft(.reasoning, "late-reasoning");
    try std.testing.expect(ui.reasoning == null);
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expect(!screen.visible("Thinking"));
    try std.testing.expectEqual(@as(usize, 0), screen.count("think-"));
    try std.testing.expectEqual(@as(usize, 0), screen.count("late-reasoning"));
    try std.testing.expect(std.mem.find(u8, ui.frame, "\x1b[2J") == null);
    testAcknowledgeFullFrame(&ui);
    const draft = ui.draft.?;
    try std.testing.expect(!ui.records.items[draft].output);
    // Cancellation keeps only the unfinished visible answer, explicitly marked.
    ui.records.items[draft].interrupted = true;
    ui.draft = null;
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expect(screen.visible("Interrupted response"));
    testAcknowledgeFullFrame(&ui);
    // PageUp is terminal-native history: it must not regroup completed records
    // or repaint reasoning into this frame.
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("\x1b[5~", sink);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "History preview") == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "think-") == null);
    testAcknowledgeFullFrame(&ui);
}
test "one reasoning row to short answers keeps the composer at its screen row" {
    try text.initLocale();
    for ([_][]const u8{ "answer-one", "answer-one\nanswer-two", "answer-one\nanswer-two\nanswer-three" }) |answer| {
        for ([_]bool{ false, true }) |natural| {
            var harness: UiFixture = .{};
            var ui = harness.init(null);
            defer harness.deinit(&ui);
            var screen: @import("../tests/regular_screen.zig").Screen = .{};
            ui.natural_flow = natural;
            if (natural) {
                screen.row = 2;
                ui.entry_origin = .{ .size = ui.size, .row = screen.row };
            }
            _ = try ui.add(.user, "short-task");
            _ = try ui.editor.insert("composer-marker");
            ui.mode = .calling_model;
            try replayToolFrame(&ui, &screen);
            var composer_row = screen.row;
            if (natural) try std.testing.expect(composer_row < screen.rows - 1) else try std.testing.expectEqual(screen.rows - 1, composer_row);
            try std.testing.expect(std.mem.indexOf(u8, &screen.grid[composer_row], "composer-marker") != null);
            try ui.appendDraft(.reasoning, "short-thinking");
            try ui.draw();
            try screen.replay(ui.frame);
            try std.testing.expect(screen.row >= composer_row);
            if (!natural) try std.testing.expectEqual(composer_row, screen.row);
            composer_row = screen.row;
            try std.testing.expect(std.mem.indexOf(u8, &screen.grid[composer_row], "composer-marker") != null);
            try std.testing.expect(screen.visible("short-thinking"));
            testAcknowledgeFullFrame(&ui);
            try ui.appendDraft(.assistant, answer);
            try ui.draw();
            try screen.replay(ui.frame);
            try std.testing.expect(screen.row >= composer_row);
            if (!natural) try std.testing.expectEqual(composer_row, screen.row);
            composer_row = screen.row;
            try std.testing.expect(std.mem.indexOf(u8, &screen.grid[composer_row], "composer-marker") != null);
            try std.testing.expect(screen.visible("answer-one") and !screen.visible("short-thinking"));
            if (std.mem.indexOf(u8, answer, "answer-two") != null) try std.testing.expect(screen.visible("answer-two"));
            if (std.mem.indexOf(u8, answer, "answer-three") != null) try std.testing.expect(screen.visible("answer-three"));
            testAcknowledgeFullFrame(&ui);
            ui.mode = null;
            ui.draft = null;
            try ui.draw();
            try screen.replay(ui.frame);
            try std.testing.expect(screen.row >= composer_row);
            if (!natural) try std.testing.expectEqual(composer_row, screen.row);
            try std.testing.expect(std.mem.indexOf(u8, &screen.grid[screen.row], "composer-marker") != null);
            try std.testing.expectEqual(@as(usize, 0), screen.count("short-thinking"));
            testAcknowledgeFullFrame(&ui);
        }
    }
}
test "reasoning grows from a small acknowledged tail and hides reversibly" {
    try text.initLocale();
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try replayToolFrame(&ui, &screen);
    const small_tail = ui.tail_height;
    try std.testing.expect(small_tail != 0 and small_tail < 6);
    try ui.appendDraft(.reasoning, "think-a\nthink-b\nthink-c");
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expect(!screen.visible("think-a") and !screen.visible("think-b"));
    try std.testing.expectEqual(@as(usize, 1), screen.count("think-c"));
    try std.testing.expect(ui.frame_height > small_tail); // Growth, not a hidden reasoning row.
    testAcknowledgeFullFrame(&ui);
    // There was no ACKed row above the small tail to borrow, so every new row
    // grew naturally and no reasoning row entered native history.
    try std.testing.expectEqual(@as(usize, 0), ui.menu_history.?.borrowed.len);
    for (screen.history[0..screen.history_len]) |line| try std.testing.expect(std.mem.find(u8, &line, "think-") == null);
    ui.show_reasoning = false;
    try ui.draw();
    try screen.replay(ui.frame);
    for ([_][]const u8{ "think-a", "think-b", "think-c" }) |marker| try std.testing.expect(!screen.visible(marker));
    testAcknowledgeFullFrame(&ui);
    ui.show_reasoning = true;
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expect(!screen.visible("think-a") and !screen.visible("think-b"));
    try std.testing.expectEqual(@as(usize, 1), screen.count("think-c"));
    testAcknowledgeFullFrame(&ui);
}
test "rolling thinking keeps a bounded incremental tail and can be hidden" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    const large = try std.testing.allocator.alloc(u8, 3 * (canonical_mirror_limit / 3 + 10));
    defer std.testing.allocator.free(large);
    for (0..large.len / 3) |i| @memcpy(large[i * 3 ..][0..3], "你");
    try ui.appendDraft(.reasoning, large);
    try ui.appendDraft(.reasoning, "\nnewest-thinking");
    const record = &ui.records.items[ui.reasoning.?];
    const tail = record.tail.?;
    // The record never retains the stream body; the tail owns a bounded window.
    try std.testing.expectEqual(@as(usize, 0), record.body.items.len);
    try std.testing.expectEqual(reasoning_tail_rows, tail.keepRows());
    try std.testing.expectEqual(plain_tail.Limit.none, tail.limitState());
    try std.testing.expect(tail.retainedBytes() <= reasoning_tail_bytes);
    try std.testing.expect(tail.ownedBytes() <= tail.ownedBound());
    try std.testing.expect(tail.retainedSource().len <= reasoning_tail_bytes);
    try std.testing.expect(tail.retainedBytes() < large.len);
    try std.testing.expect(std.mem.endsWith(u8, tail.retainedSource(), "newest-thinking"));
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expect(screen.visible("newest-thinking"));
    testAcknowledgeFullFrame(&ui);
    // A redraw/layout never re-consumes or extends the retained source. Sparse
    // diffs may omit unchanged glyphs, so assert the replayed screen instead of
    // raw frame bytes.
    const source_len = tail.retainedSource().len;
    const retained = tail.retainedBytes();
    record.invalidate();
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expect(screen.visible("newest-thinking"));
    try std.testing.expectEqual(source_len, tail.retainedSource().len);
    try std.testing.expectEqual(retained, tail.retainedBytes());
    testAcknowledgeFullFrame(&ui);
    ui.show_reasoning = false;
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expect(!screen.visible("newest-thinking"));
    testAcknowledgeFullFrame(&ui);
    ui.show_reasoning = true;
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expect(screen.visible("newest-thinking"));
    testAcknowledgeFullFrame(&ui);
    // The bounded/source invariants above were proven on the live owner while
    // it still existed. Cancellation deinitializes that tail, so the proof after
    // the discard must be about ownership, never about dereferencing `tail`.
    ui.discardReasoning(); // Same cancellation cleanup as complete.
    try std.testing.expect(ui.reasoning == null);
    // The fixture holds no other Record, so removal left no reasoning owner and
    // no draft: every retained reasoning byte was released with its tail.
    try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);
    try std.testing.expect(ui.draft == null);
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expect(!screen.visible("newest-thinking"));
    testAcknowledgeFullFrame(&ui);
}
test "live reasoning tail is created at the drawing width before its first layout" {
    try text.initLocale();
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    // draw() never uses the raw terminal width: it reserves one column so the
    // terminal cannot autowrap.
    const draw_columns = @max(1, ui.size.columns -| 1);
    try std.testing.expect(draw_columns != ui.size.columns);
    // One long payload without a newline: at a stale width its first draw would
    // have to reflow rows that were already admitted at the wrong width and
    // could discard them, so the width must be right before any layout.
    var payload: [400]u8 = undefined;
    for (&payload, 0..) |*byte, i| byte.* = 'a' + @as(u8, @intCast(i % 26));
    try ui.appendDraft(.reasoning, &payload);
    const record = &ui.records.items[ui.reasoning.?];
    const tail = record.tail.?;
    try std.testing.expectEqual(draw_columns, tail.columns());
    try expectTailMatchesPlain(tail, draw_columns, &payload);
    const retained = tail.retainedBytes();
    const source_len = tail.retainedSource().len;
    try ui.draw();
    // The first draw agrees instead of resizing the already-admitted rows.
    try std.testing.expectEqual(draw_columns, tail.columns());
    try std.testing.expectEqual(retained, tail.retainedBytes());
    try std.testing.expectEqual(source_len, tail.retainedSource().len);
    try std.testing.expectEqual(draw_columns, record.columns);
    try expectTailMatchesPlain(tail, draw_columns, &payload);
    testAcknowledgeFullFrame(&ui);
}
test "reasoning tail splits UTF8 chunks, wraps, and never resurrects old rows" {
    try text.initLocale();
    const a = std.testing.allocator;
    var record: Record = .{ .kind = .reasoning };
    defer record.deinit(a);
    const body = "forgotten-old-row\none\ntwo\nthree-has-wrap ab中文👍🏽cd";
    const emoji = std.mem.indexOf(u8, body, "👍🏽").?;
    // Split inside the four-byte emoji so the incremental carry must finish it.
    try record.append(a, body[0 .. emoji + 2]);
    try record.append(a, body[emoji + 2 ..]);
    try record.layout(a, 6);
    const tail = record.tail.?;
    try std.testing.expectEqual(@as(usize, 6), tail.columns());
    try std.testing.expect(record.lines.len <= reasoning_tail_rows);
    try std.testing.expectEqual(@as(usize, 1), record.lines.len); // only the last wrapped row
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(a);
    for (record.lines) |line| try joined.appendSlice(a, line);
    try std.testing.expect(std.mem.indexOf(u8, joined.items, "👍🏽") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined.items, "\u{fffd}") == null);
    try std.testing.expect(std.mem.indexOf(u8, joined.items, "forgotten-old-row") == null);
    // Reflow only the retained window: the forgotten row cannot come back.
    try record.layout(a, 20);
    try std.testing.expectEqual(@as(usize, 20), tail.columns());
    var reflowed: std.ArrayList(u8) = .empty;
    defer reflowed.deinit(a);
    for (record.lines) |line| try reflowed.appendSlice(a, line);
    try std.testing.expect(std.mem.indexOf(u8, reflowed.items, "forgotten") == null);
    try std.testing.expect(std.mem.indexOf(u8, tail.retainedSource(), "forgotten") == null);
    try std.testing.expect(std.mem.indexOf(u8, reflowed.items, "👍🏽") != null);
}
test "thinking display limit marker is explicit and bounded" {
    try text.initLocale();
    const a = std.testing.allocator;
    var record: Record = .{ .kind = .reasoning };
    defer record.deinit(a);
    try record.append(a, "ok\na");
    for (0..5000) |_| try record.append(a, "\u{0301}");
    try record.layout(a, 80);
    const tail = record.tail.?;
    try std.testing.expectEqual(plain_tail.Limit.cluster, tail.limitState());
    try std.testing.expect(tail.retainedBytes() <= reasoning_tail_bytes);
    try std.testing.expect(record.lines.len <= reasoning_tail_rows + 1);
    const shown = record.lines[record.lines.len -| reasoning_tail_rows..];
    try std.testing.expect(std.mem.find(u8, shown[shown.len - 1], "thinking display limited: cluster; model history unchanged") != null);
}
test "typed tool row updates in place before execution and uses ready metadata after Bridge clipping" {
    const a = std.testing.allocator;
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    const screen = try a.create(@import("../tests/regular_screen.zig").Screen);
    defer a.destroy(screen);
    screen.* = .{};
    ui.mode = .calling_model;
    ui.clock_ms = 5000;
    try ui.appendDraft(.reasoning, "transient-reasoning");
    const key: p.ToolDisplayKey = .{ .generation = 9, .index = 3 };
    try emitToolUi(&ui, .{ .tool_views = .{ .generation = 9, .phase = .begin } });
    try emitToolUi(&ui, .{ .tool_view = .{ .key = key, .name = "write_file" } });
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, theme.reset ++ theme.muted ++ "·" ++ theme.tool_name ++ " write_file") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "transient-reasoning") == null);
    try std.testing.expect(ui.active_tool == null);
    const in_flight = try a.dupe(u8, ui.frame);
    defer a.free(in_flight);
    try emitToolUi(&ui, .{ .tool_view = .{ .key = key, .name = "write_file", .fields = .{ .path = .{ .text = "src/preview.zig" } } } });
    // Updating captions cannot mutate/release a partially written frame.
    try std.testing.expectEqualStrings(in_flight, ui.frame);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    for (0..3) |_| {
        try replayToolFrame(&ui, screen);
        try std.testing.expectEqual(@as(usize, 1), screen.count("src/preview.zig"));
        try std.testing.expectEqual(@as(usize, 1), screen.count("write_file"));
        try std.testing.expect(ui.active_tool == null);
    }
    // The preview replaces the old thinking row; it is not a completed tool record either.
    try std.testing.expect(ui.reasoning == null and ui.records.items.len == 0);
    const filler = try a.alloc(u8, 70 * 1024);
    defer a.free(filler);
    @memset(filler, 'x');
    const arguments = try std.fmt.allocPrint(a, "{{\"content\":\"PRIVATE_PAYLOAD{s}\",\"path\":\"src/preview.zig\"}}", .{filler});
    defer a.free(arguments);
    const blocks = [_]p.Block{.{ .tool_call = .{ .id = "canonical-write", .name = "write_file", .arguments = arguments } }};
    try emitToolUi(&ui, .{ .assistant_committed = &blocks });
    // The canonical display copy is clipped before path. A typed ready snapshot
    // must remain available without repairing that partial JSON.
    try emitToolUi(&ui, .{ .tool_view = .{ .key = key, .name = "write_file", .fields = .{ .path = .{ .text = "src/preview.zig" } }, .ready = true } });
    try emitToolUi(&ui, .{ .tool_views = .{ .generation = 9, .phase = .commit } });
    try replayToolFrame(&ui, screen);
    try std.testing.expect(ui.active_tool == null and ui.records.items.len == 0);
    try std.testing.expectEqual(@as(usize, 1), screen.count("src/preview.zig"));
    try std.testing.expectEqual(@as(usize, 0), screen.count("PRIVATE_PAYLOAD"));
    try emitToolUi(&ui, .{ .tool_started = .{ .id = 77, .name = "write_file", .started_ms = 5000, .display_key = key } });
    ui.clock_ms = 5400;
    try std.testing.expectEqualStrings("src/preview.zig", ui.active_tool.?.caption.label);
    try std.testing.expectEqual(@as(u64, 5000), ui.active_tool.?.started_ms);
    try replayToolFrame(&ui, screen);
    try std.testing.expectEqual(@as(usize, 1), screen.count("src/preview.zig"));
    try emitToolUi(&ui, .{ .tool_result = .{ .id = 77, .name = "write_file", .display_key = key, .result = .{ .text = "not display JSON", .duration_ms = 41, .file_stats = .{ .changes = .{ .added = 3, .removed = 2 } } } } });
    try replayToolFrame(&ui, screen);
    try std.testing.expect(ui.active_tool == null and ui.tool_views.entries.items.len == 0);
    try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
    try std.testing.expectEqual(@as(?u64, 41), ui.records.items[0].duration_ms);
    try std.testing.expectEqual(@as(usize, 1), screen.count("src/preview.zig"));
    try std.testing.expectEqual(@as(usize, 1), screen.count("+3"));
    try std.testing.expectEqual(@as(usize, 0), screen.count("file unavailable"));
    try std.testing.expectEqual(@as(usize, 0), screen.count("receiving arguments"));
    try std.testing.expectEqual(@as(usize, 0), screen.count("Preparing write"));
}
test "a report survives reasoning, blank deltas and final prose through completion" {
    for ([_]bool{ true, false }) |streamed| {
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        ui.natural_flow = true;
        ui.busy = true;
        var screen: @import("../tests/regular_screen.zig").Screen = .{};
        try ui.replaceCommitted(&.{
            .{ .text = "Checking settings." },
            .{ .tool_call = .{ .id = "plan", .name = "todo_write", .arguments = "{}" } },
        }, false, true);
        try ui.appendDraft(.reasoning, "considering");
        try replayToolFrame(&ui, &screen);
        try expectAdjacentRows(&screen, "Checking settings.", "considering");
        try ui.toolCompleted(null, .{ .kind = .read, .label = "settings.txt" }, .{ .text = "" }, false);
        try ui.appendDraft(.assistant, " ");
        try replayToolFrame(&ui, &screen);
        try expectAdjacentRows(&screen, "Checking settings.", "#01 ");
        if (streamed) try ui.appendDraft(.assistant, "Updated settings.");
        try ui.replaceCommitted(&.{.{ .text = " Updated settings." }}, false, true);
        try replayToolFrame(&ui, &screen);
        try std.testing.expectEqual(1, screen.count("Updated settings."));
        try std.testing.expect(screen.visible("Checking settings.") and screen.visible("settings.txt"));
        try ui.applyEvent(.{ .finished = .{ .status = .success } }, false, true);
        try replayToolFrame(&ui, &screen);
        try std.testing.expectEqual(1, screen.count("Updated settings."));
        try std.testing.expect(screen.count("Checking settings.") == 1 and !screen.visible("settings.txt"));
    }
}

test "fresh reasoning below a staged tool result rolls one line until body replaces it" {
    const t = std.testing;
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.mode = .calling_model;
    ui.size.rows = 10;
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .rows = 10 };
    const key: p.ToolDisplayKey = .{ .generation = 1, .index = 0 };
    const path = "stage.txt";
    try emitToolUi(&ui, .{ .tool_views = .{ .generation = 1, .phase = .begin } });
    try emitToolUi(&ui, .{ .reasoning = "before-read" });
    try replayToolFrame(&ui, &screen);
    try t.expect(screen.visible("before-read"));
    try emitToolUi(&ui, .{ .tool_view = .{ .key = key, .name = "read_file", .fields = .{ .path = .{ .text = path } } } });
    try replayToolFrame(&ui, &screen);
    try t.expect(screen.visible(path) and !screen.visible("before-read"));
    try emitToolUi(&ui, .{ .assistant_committed = &.{.{ .tool_call = .{ .id = "read", .name = "read_file", .arguments = "{\"path\":\"stage.txt\"}" } }} });
    try emitToolUi(&ui, .{ .tool_view = .{ .key = key, .name = "read_file", .ready = true } });
    try emitToolUi(&ui, .{ .tool_views = .{ .generation = 1, .phase = .commit } });
    try emitToolUi(&ui, .{ .tool_started = .{ .id = 1, .name = "read_file", .display_key = key } });
    try emitToolUi(&ui, .{ .reasoning = "while-running" });
    try replayToolFrame(&ui, &screen);
    try t.expect(screen.visible(path) and !screen.visible("before-read") and !screen.visible("while-running"));
    try emitToolUi(&ui, .{ .tool_result = .{ .id = 1, .name = "read_file", .display_key = key, .result = .{ .text = "private-result", .file_stats = .{ .read = 2 } } } });
    try emitToolUi(&ui, .{ .tool_views = .{ .generation = 2, .phase = .begin } });
    try replayToolFrame(&ui, &screen);
    try t.expect(screen.visible(path) and !screen.visible("private-result"));
    try t.expect(!screen.visible("before-read") and !screen.visible("while-running"));
    try t.expectEqual(@as(usize, 1), ui.stageCount());
    const result_id = ui.stage_ids[0];

    try emitToolUi(&ui, .{ .reasoning = "after-first" });
    try replayToolFrame(&ui, &screen);
    try t.expect(screen.visible("after-first"));
    try emitToolUi(&ui, .{ .reasoning = "\nafter-middle\nafter-last" });
    try replayToolFrame(&ui, &screen);
    try t.expectEqual(@as(usize, 1), ui.stageCount());
    try t.expectEqual(result_id, ui.stage_ids[0]); // Still in the rolling window, not frozen to history.
    try t.expectEqual(@as(usize, 1), screen.count(path));
    const tool_row = for (screen.grid[0..screen.rows], 0..) |line, row| {
        if (std.mem.find(u8, &line, path) != null) break row;
    } else return error.MissingToolRow;
    const thought_row = for (screen.grid[0..screen.rows], 0..) |line, row| {
        if (std.mem.find(u8, &line, "after-last") != null) break row;
    } else return error.MissingReasoningRow;
    try t.expectEqual(tool_row + 1, thought_row);
    for ([_][]const u8{ "before-read", "after-first", "after-middle" }) |old| try t.expectEqual(@as(usize, 0), screen.count(old));

    try emitToolUi(&ui, .{ .text = "final body" });
    try replayToolFrame(&ui, &screen);
    try t.expect(screen.visible("final body"));
    try t.expectEqual(@as(usize, 0), screen.count("after-last"));
    try t.expectEqual(@as(usize, 1), screen.count(path));
    try t.expectEqual(@as(usize, 1), ui.stageCount());
    try ui.applyEvent(.{ .finished = .{ .status = .success } }, false, true);
    try replayToolFrame(&ui, &screen);
    try t.expectEqual(0, screen.count(path));
    try t.expectEqual(0, ui.stageCount());
    try t.expect(!ui.record_index.contains(result_id));
}

test "same-name typed rows keep canonical order and denied calls do not consume another view" {
    const a = std.testing.allocator;
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    const screen = try a.create(@import("../tests/regular_screen.zig").Screen);
    defer a.destroy(screen);
    screen.* = .{};
    ui.mode = .calling_model;
    const first: p.ToolDisplayKey = .{ .generation = 21, .index = 7 };
    const second: p.ToolDisplayKey = .{ .generation = 21, .index = 2 };
    try emitToolUi(&ui, .{ .tool_views = .{ .generation = 21, .phase = .begin } });
    // Arrival/index order is not the final canonical execution order.
    try emitToolUi(&ui, .{ .tool_view = .{ .key = second, .name = "bash", .fields = .{ .command = .{ .text = "echo SECOND" } } } });
    try emitToolUi(&ui, .{ .tool_view = .{ .key = first, .name = "bash", .fields = .{ .command = .{ .text = "echo FIRST" } } } });
    const blocks = [_]p.Block{
        .{ .tool_call = .{ .id = "first", .name = "bash", .arguments = "{\"command\":\"echo FIRST\"}" } },
        .{ .tool_call = .{ .id = "second", .name = "bash", .arguments = "{\"command\":\"echo SECOND\"}" } },
    };
    try emitToolUi(&ui, .{ .assistant_committed = &blocks });
    try emitToolUi(&ui, .{ .tool_view = .{ .key = first, .name = "bash", .fields = .{ .command = .{ .text = "echo FIRST" } }, .ready = true } });
    try emitToolUi(&ui, .{ .tool_view = .{ .key = second, .name = "bash", .fields = .{ .command = .{ .text = "echo SECOND" } }, .ready = true } });
    try emitToolUi(&ui, .{ .tool_views = .{ .generation = 21, .phase = .commit } });
    try std.testing.expect(ui.tool_views.entries.items[0].key.eql(first));
    try replayToolFrame(&ui, screen);
    try std.testing.expect(ui.active_tool == null);
    try emitToolUi(&ui, .{ .tool_result = .{ .id = 80, .name = "bash", .display_key = first, .result = .{ .text = "Denied, not executed", .is_error = true } } });
    try std.testing.expect(ui.active_tool == null);
    try std.testing.expectEqual(@as(usize, 1), ui.tool_views.entries.items.len);
    try emitToolUi(&ui, .{ .tool_started = .{ .id = 81, .name = "bash", .display_key = second } });
    try std.testing.expectEqualStrings("echo SECOND", ui.active_tool.?.caption.label);
    try replayToolFrame(&ui, screen);
    try std.testing.expectEqual(@as(usize, 1), screen.count("echo FIRST"));
    try std.testing.expectEqual(@as(usize, 1), screen.count("echo SECOND"));
    try emitToolUi(&ui, .{ .tool_result = .{ .id = 81, .name = "bash", .display_key = second, .result = .{ .text = "done", .duration_ms = 7 } } });
    try replayToolFrame(&ui, screen);
    try std.testing.expectEqual(@as(usize, 2), ui.records.items.len);
    try std.testing.expect(ui.tool_views.entries.items.len == 0);
    try std.testing.expect(std.mem.find(u8, ui.records.items[0].body.items, "echo FIRST") != null);
    try std.testing.expect(std.mem.find(u8, ui.records.items[1].body.items, "echo SECOND") != null);
    const next: p.ToolDisplayKey = .{ .generation = 22, .index = 7 };
    try emitToolUi(&ui, .{ .tool_views = .{ .generation = 22, .phase = .begin } });
    try emitToolUi(&ui, .{ .tool_view = .{ .key = next, .name = "read_file", .fields = .{ .path = .{ .text = "canceled-preview.txt" } } } });
    try replayToolFrame(&ui, screen);
    try emitToolUi(&ui, .{ .tool_views = .{ .generation = 21, .phase = .discard } });
    try std.testing.expectEqual(@as(usize, 1), ui.tool_views.entries.items.len);
    try emitToolUi(&ui, .{ .tool_views = .{ .generation = 22, .phase = .discard } });
    try replayToolFrame(&ui, screen);
    try std.testing.expect(ui.tool_views.entries.items.len == 0 and ui.records.items.len == 2);
    try std.testing.expectEqual(@as(usize, 0), screen.count("canceled-preview.txt"));
}

test "legacy tool metadata adds no opening or count summary during live work or replay" {
    const t = std.testing;
    for ([_]bool{ false, true }) |history| {
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        ui.applying_history = history;
        if (!history) try emitToolUi(&ui, .{ .reasoning = "temporary" });
        for (1..7) |id| {
            const row: ?p.StageProgress = switch (id) {
                1 => .{ .chinese = true },
                6 => .{ .chinese = true, .commands = 4, .failed = 1 },
                else => null,
            };
            if (!history) {
                try emitToolUi(&ui, .{ .tool_started = .{ .id = id, .name = "bash", .progress = row } });
                try t.expect(ui.delivery_receipt == null);
            }
            try emitToolUi(&ui, .{ .tool_result = .{
                .id = id,
                .name = "bash",
                .result = .{ .text = if (id == 2) "{\"exit_code\":2}" else "private output", .is_error = id == 2, .progress = if (history) row else null },
            } });
            try t.expectEqual(ui.records.items[ui.records.items.len - 1].id, ui.delivery_receipt.?.id);
        }
        try t.expectEqual(tool_window, ui.stageCount());
        try t.expectEqual(ui.stageCount(), ui.records.items.len);
        try t.expect(ui.draft == null and ui.reasoning == null);
        for (ui.records.items, [_]u64{ 4, 5, 6 }) |record, number| {
            try t.expect(record.kind == .tool);
            try t.expectEqual(number, record.tool_number);
        }
    }
}

test "a tool-only commit can replace a line of live prose without moving the editor" {
    const t = std.testing;
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .row = 2 };
    ui.natural_flow = true;
    ui.entry_origin = .{ .size = ui.size, .row = screen.row };
    ui.busy = true;
    _ = try ui.add(.user, "probe");
    try emitToolUi(&ui, .{ .reasoning = "thinking-now" });
    try replayToolFrame(&ui, &screen);
    const cursor = screen.row;
    try emitToolUi(&ui, .{ .text = "transient-text" });
    try replayToolFrame(&ui, &screen);
    try expectBlankBetween(&screen, "probe", "transient-text");
    try t.expectEqual(cursor, screen.row);
    try emitToolUi(&ui, .{ .assistant_committed = &.{.{ .tool_call = .{ .id = "read", .name = "read_file", .arguments = "{}" } }} });
    try emitToolUi(&ui, .{ .tool_started = .{ .id = 1, .name = "read_file" } });
    try replayToolFrame(&ui, &screen);
    try t.expectEqual(cursor, screen.row);
    try expectBlankBetween(&screen, "probe", "read_file");
    try t.expect(!screen.visible("transient-text") and !screen.visible("thinking-now"));
}

test "intermittent reasoning keeps its input row and the recent calls stable" {
    const t = std.testing;
    for ([_]bool{ false, true }) |natural| {
        for (0..6) |calls| {
            var fixture: UiFixture = .{};
            var ui = fixture.init(null);
            defer fixture.deinit(&ui);
            var screen: @import("../tests/regular_screen.zig").Screen = .{};
            ui.natural_flow = natural;
            if (natural) {
                screen.row = 1;
                ui.entry_origin = .{ .size = ui.size, .row = screen.row };
            }
            ui.busy = true;
            ui.connection.current_fn = FixtureConnection.configuredCurrent;
            _ = try ui.editor.insert("anchored draft");
            _ = try ui.add(.user, "show progress");
            const files = [_][]const u8{ "one.txt", "two.txt", "three.txt", "four.txt", "five.txt" };
            for (files[0..calls]) |label| {
                try ui.toolCompleted(null, .{ .kind = .read, .label = label }, .{ .text = "", .file_stats = .{ .read = 1 } }, false);
            }
            try replayToolFrame(&ui, &screen);
            const cursor = screen.row;
            const height = ui.tail_height;
            const slot = try rowStartingWith(&screen, "Waiting for response");
            try t.expect(!screen.visible("Earlier"));
            for ([_]?[]const u8{ "first thought", null, "next thought", null }) |thought| {
                if (thought) |line| try emitToolUi(&ui, .{ .reasoning = line }) else ui.discardReasoning();
                try replayToolFrame(&ui, &screen);
                try t.expectEqual(cursor, screen.row);
                try t.expectEqual(height, ui.tail_height);
                try t.expectEqual(slot, try rowStartingWith(&screen, thought orelse "Waiting for response"));
                try t.expectEqual(thought == null, screen.visible("Waiting for response"));
                try t.expect(!screen.visible("Earlier"));
                try t.expect(std.mem.find(u8, &screen.grid[cursor], "anchored draft") != null);
                for (files[calls -| 3..calls]) |label| try t.expect(screen.visible(label));
            }
            try emitToolUi(&ui, .{ .text = "final answer" });
            try replayToolFrame(&ui, &screen);
            try t.expect(screen.visible("final answer") and !screen.visible("Waiting for response"));
            try t.expect(!screen.visible("thought") and screen.count("anchored draft") == 1);
            try t.expectEqual(cursor, screen.row);
        }
    }
}
