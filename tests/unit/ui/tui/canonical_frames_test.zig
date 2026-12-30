test "complete canonical tails beyond the old block cap remain temporary when a tool follows" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    const old_block_limit = 256;
    var blocks: [old_block_limit + 1]p.Block = @splat(.{ .text = "" });
    blocks[0] = .{ .text = "intermediate-body" };
    blocks[old_block_limit] = .{ .tool_call = .{ .id = "tail-tool", .name = "bash", .arguments = "{\"command\":\"pwd\"}" } };
    const host = bridge.host();
    try host.emit_fn(host.context, .{ .assistant_committed = &blocks }, &cancel);
    var item = bridge.pop().?;
    defer item.deinit();
    try std.testing.expect(!item.display_truncated and item.canonical_complete);
    try std.testing.expectEqual(blocks.len, item.event.assistant_committed.len);
    try std.testing.expectEqualStrings("tail-tool", item.event.assistant_committed[old_block_limit].tool_call.id);
    try ui.event(item);
    try std.testing.expect(ui.draft == null and ui.records.items.len == 0);
    try std.testing.expectEqualStrings("intermediate-body", ui.stage_reports.rows.getLast().label);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "intermediate-body") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "Final answer") == null);
    testAcknowledgeFullFrame(&ui);
}
test "tool only reasoning only and empty canonical bodies remove a previously visible draft" {
    for ([_]p.Block{
        .{ .tool_call = .{ .id = "id", .name = "bash", .arguments = "{}" } },
        .{ .reasoning = "not-visible-canonical" },
        .{ .text = "" },
    }) |block| {
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        _ = try ui.add(.user, "retained-user");
        try ui.appendDraft(.assistant, "provisional-body");
        try ui.draw();
        testAcknowledgeFullFrame(&ui);
        try ui.replaceCommitted(&.{block}, false, true);
        try std.testing.expect(ui.draft == null and ui.records.items.len == 1);
        try std.testing.expectEqual(Kind.user, ui.records.items[0].kind);
        try ui.draw();
        try std.testing.expect(std.mem.find(u8, ui.frame, "Final answer") == null);
        try std.testing.expect(std.mem.find(u8, ui.frame, "provisional-body") == null);
        testAcknowledgeFullFrame(&ui);
    }
}
test "file captions are contiguous but separated from final prose and percent context changes by value" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    const call = try shared.tools.Call.init(std.testing.allocator, "write_file", "{\"path\":\"src/main.zig\",\"content\":\"do-not-show-body\"}");
    defer call.deinit(std.testing.allocator);
    const cap = try presentation.fromCall(std.testing.allocator, call);
    defer cap.deinit(std.testing.allocator);
    try ui.toolCompleted(null, cap, .{ .text = "raw-json-must-stay-hidden", .file_stats = .{ .changes = .{ .modified = 1, .added = 2, .removed = 3 } } }, false);
    const host = bridge.host();
    try host.emit_fn(host.context, .{ .context_snapshot = .{ .tokens = 16384, .limit = 32768 } }, &cancel);
    var item = bridge.pop().?;
    try ui.event(item);
    item.deinit();
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, theme.muted ++ " write_file " ++ theme.muted ++ "src/main.zig") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, theme.muted ++ "  ~1 " ++ theme.diff_added ++ "+2" ++ theme.muted ++ " " ++ theme.diff_removed ++ "-3" ++ theme.muted ++ " lines") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "raw-json-must-stay-hidden") == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "do-not-show-body") == null);
    try std.testing.expectEqual(@as(?u128, 500), shared.state.occupancyRatio(ui.display.context.?));
    try std.testing.expect(std.mem.find(u8, ui.frame, "50.0%") == null);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    try ui.replaceCommitted(&.{.{ .text = "final-body-marker" }}, false, true);
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expect(!screen.visible("src/main.zig") and screen.visible("final-body-marker"));
    try std.testing.expect(!screen.visible("Final answer"));
    try std.testing.expectEqual(screen.rows - 1, screen.row);
    testAcknowledgeFullFrame(&ui);
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expectEqual(@as(usize, 0), screen.count("Final answer"));
    try std.testing.expectEqual(@as(usize, 1), screen.count("final-body-marker"));
    testAcknowledgeFullFrame(&ui);
}
test "committed large Markdown caches stay untouched across resize and PageUp" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var source: Io.Writer.Allocating = .init(std.testing.allocator);
    defer source.deinit();
    for ([_][]const u8{ "once-history-marker", "second-history-marker" }) |marker| {
        source.clearRetainingCapacity();
        try source.writer.print("{s}\n\n", .{marker});
        for (0..64) |_| try source.writer.writeAll("**wide paragraph** with enough words to wrap at the smaller preview width.\n\n");
        _ = try ui.add(.assistant, source.written());
    }
    try ui.draw();
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    while (!ui.records.items[1].output) try replayToolFrame(&ui, &screen);
    // Active bodies are incremental: acknowledged source is gone, so there is
    // no committed cache to preserve. What matters is that nothing is replayed.
    try std.testing.expectEqual(@as(usize, 0), ui.records.items[0].stream.?.windowBytes() -| ui.records.items[0].stream.?.pendingBytes());
    ui.resize(.{ .columns = 41, .rows = 24 });
    try ui.draw();
    inline for (0..2) |i| {
        const record = &ui.records.items[i];
        try std.testing.expect(record.output or record.stream != null);
    }
    try std.testing.expect(std.mem.find(u8, ui.frame, "history-marker") == null);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    // No program history preview path exists: committed records are never
    // re-laid out or replayed for a PageUp or a resize.
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    for (0..2) |_| try ui.parser.feed("\x1b[5~", sink);
    try ui.draw();
    inline for (0..2) |i| {
        try std.testing.expect(ui.records.items[i].stream != null);
    }
    try std.testing.expect(std.mem.find(u8, ui.frame, "history-marker") == null);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    // Screen is only a fixed-grid transcript counter, not a resize/reflow oracle.
    try std.testing.expectEqual(@as(usize, 1), screen.count("once-history-marker"));
    try std.testing.expectEqual(@as(usize, 1), screen.count("second-history-marker"));
}
test "growing and bulk committed frames synchronize before scrolling and release before cursor ACK" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var source: Io.Writer.Allocating = .init(std.testing.allocator);
    defer source.deinit();
    for (0..20) |_| try source.writer.writeAll("older-row\n");
    try source.writer.writeAll("last-older-row");
    _ = try ui.add(.assistant, source.written());
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(@as(usize, 3), ui.tail_height);

    try ui.appendDraft(.assistant, "growth-draft-marker\nsecond-draft-line");
    try ui.draw();
    try std.testing.expect(!ui.frame_sparse);
    try expectSynchronizedFrame(ui.frame);
    // This expansion scrolls two rows. Supporting terminals must not publish
    // the intermediate state where draft rows have overwritten the old footer.
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(usize, 5), ui.tail_height);

    source.clearRetainingCapacity();
    for (0..64) |i| try source.writer.print("committed-{d}\n\n", .{i});
    try ui.replaceCommitted(&.{.{ .text = source.written() }}, false, true);
    try ui.draw();
    try expectSynchronizedFrame(ui.frame);
    try screen.replay(ui.frame);
    try std.testing.expectEqual(@as(usize, 1), screen.count("committed-63"));
    try std.testing.expectEqual(@as(usize, 0), screen.count("growth-draft-marker"));
    try std.testing.expectEqual(@as(usize, 23), screen.row);
    testAcknowledgeFullFrame(&ui);

    try ui.draw();
    try std.testing.expect(ui.frame_sparse);
    try expectSynchronizedFrame(ui.frame);
    try std.testing.expect(std.mem.find(u8, ui.frame, "committed-") == null);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
}
test "bulk frames repaint before erasing stale line suffixes" {
    var out: Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    // Cover shrinking/empty rows as well as an almost-full-width replacement.
    const almost_full: [79]u8 = @splat('x');
    for ([_][]const u8{ "new", "", &almost_full, "\x1b[1mbold\x1b[0m" }) |line| {
        out.clearRetainingCapacity();
        try putStyled(&out.writer, 1, line);
        const bytes = out.written();
        const erase = std.mem.find(u8, bytes, "\x1b[K") orelse return error.MissingSuffixErase;
        try std.testing.expectEqual(@as(usize, 4 + line.len + 4), erase);
        var screen: @import("../tests/regular_screen.zig").Screen = .{};
        try screen.replay("previous long content\r");
        try screen.replay(bytes[0..erase]); // 正文先于擦除出现，行尾旧内容不提前消失。
        const replaced = screen.grid[0];
        const column = screen.col;
        try screen.replay(bytes[erase..]);
        try std.testing.expectEqualSlices(u8, replaced[0..column], screen.grid[0][0..column]);
        for (screen.grid[0][column..]) |cell| try std.testing.expectEqual(@as(u8, ' '), cell);
    }

    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.busy = true;
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try seedPriorBottom(&screen);
    for (0..32) |i| {
        var buffer: [128]u8 = undefined;
        const chunk = try std.fmt.bufPrint(&buffer, "bulk-{d} **changing body** with several words to fill the viewport.\n\n", .{i});
        try ui.appendDraft(.assistant, chunk);
        ui.clock_ms = @intCast(i * 33);
        try ui.draw();
        // Inspect the candidate before finishFrame releases it, including growth.
        try std.testing.expect(std.mem.find(u8, ui.frame, "\x1b[2K") == null);
        try screen.replay(ui.frame);
        try std.testing.expectEqual(@as(usize, 23), screen.row);
        testAcknowledgeFullFrame(&ui);
    }
    try std.testing.expect(screen.visible("bulk-31"));
}
test "stable large table body is not erased or reprinted for a footer animation tick" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.busy = true; // No worker: simulate only the renderer-owned pulse.
    _ = try ui.add(.user, "owned request");
    var source: Io.Writer.Allocating = .init(std.testing.allocator);
    defer source.deinit();
    try source.writer.writeAll("| Key | Description |\n| --- | --- |\n");
    for (0..64) |i| try source.writer.print("| row-{d} | bounded table cell |\n", .{i});
    try ui.appendDraft(.assistant, source.written());
    try ui.draw();
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    const before = screen.grid;
    ui.clock_ms = 80;
    try ui.draw();
    // Only the animated composer changed. A completed body must not disappear
    // in a separate blank pass or be rewritten solely for a footer pulse.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, ui.frame, "\x1b[K"));
    try std.testing.expect(std.mem.find(u8, ui.frame, "row-") == null);
    try screen.replay(ui.frame);
    for (0..23) |row| try std.testing.expectEqualSlices(u8, &before[row], &screen.grid[row]);
    try std.testing.expectEqual(@as(usize, 23), screen.row);
    testAcknowledgeFullFrame(&ui);
}
test "one-pass transcript separators erase acknowledged approval preview before committing records" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    _ = try ui.add(.user, "first request");
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try replayToolFrame(&ui, &screen);
    const host = bridge.host();
    try host.emit_fn(host.context, .{ .permission = .{ .id = 1, .tool_name = "bash", .description = "GHOST-preview-1\nGHOST-preview-2\nGHOST-preview-3\nGHOST-preview-4\nGHOST-preview-5\nGHOST-preview-6" } }, &cancel);
    var item = bridge.pop().?;
    try ui.event(item);
    item.deinit();
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(screen.visible("Allow once"));
    try std.testing.expect(ui.tail_snapshot == null);
    // The actual loop can answer and receive results before its next draw slot.
    ui.clearPermission();
    _ = try ui.add(.tool, "completed-tool-result");
    _ = try ui.add(.user, "next-user-record");
    _ = try ui.add(.assistant, "short-canonical-record");
    try ui.draw();
    try std.testing.expect(!ui.frame_sparse and ui.frame_tail_snapshot != null);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(usize, 0), screen.count("Allow once"));
    try std.testing.expectEqual(@as(usize, 0), screen.count("GHOST-preview"));
    try std.testing.expectEqual(@as(usize, 1), screen.count("completed-tool-result"));
    try std.testing.expectEqual(@as(usize, 1), screen.count("next-user-record"));
    try std.testing.expectEqual(@as(usize, 1), screen.count("short-canonical-record"));
    try std.testing.expectEqual(screen.rows - 1, screen.row);
}
test "long approval Escape restores acknowledged conversation without blank screen or replay" {
    try text.initLocale();
    for (0..4) |scenario| {
        const pending_canonical = scenario & 1 != 0;
        const cancel_during_frame = scenario & 2 != 0;
        var cancel: p.Cancellation = .{};
        var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
        defer bridge.deinit();
        var ui = fixtureUi(&bridge, &cancel);
        defer ui.deinit();
        _ = try ui.add(.user, "owned request before long approval");
        var body: Io.Writer.Allocating = .init(std.testing.allocator);
        defer body.deinit();
        for (0..18) |i| try body.writer.print("PRIOR-RESPONSE-{d:0>2}  \n", .{i});
        _ = try ui.add(.assistant, body.written());
        var screen: @import("../tests/regular_screen.zig").Screen = .{};
        try replayToolFrame(&ui, &screen);
        try std.testing.expect(screen.visible("PRIOR-RESPONSE-17"));
        const history_before = screen.history_len;
        const pending_index = ui.records.items.len;
        if (pending_canonical) {
            _ = try ui.add(.user, "new short request");
            _ = try ui.add(.assistant, "PENDING-CANONICAL-RESPONSE");
        }
        body.clearRetainingCapacity();
        for (0..64) |i| try body.writer.print("CANCEL-GHOST-PREVIEW-{d}: synthetic 中文\n", .{i});
        ui.busy = true;
        ui.mode = .awaiting_permission;
        const host = bridge.host();
        try host.emit_fn(host.context, .{ .permission = .{ .id = 14, .tool_name = "bash", .description = body.written() } }, &cancel);
        var item = bridge.pop().?;
        try ui.event(item);
        item.deinit();
        // Only the first forward-growing confirmation may scroll the native
        // history; repeated redraws must not replay any rows.
        const old_tail_height = ui.tail_height;
        var approval_history: usize = 0;
        for (0..8) |tick| {
            try ui.draw();
            const first_growth = ui.frame_height -| old_tail_height;
            if (cancel_during_frame and tick == 7) {
                const split = std.mem.indexOf(u8, ui.frame, "\r\n").? + 2;
                try screen.replay(ui.frame[0..split]);
                ui.requestCancel(); // Cancel while the last preview is in flight.
                try screen.replay(ui.frame[split..]);
            } else try screen.replay(ui.frame);
            if (!pending_canonical) {
                if (tick == 0) {
                    try std.testing.expectEqual(history_before + first_growth, screen.history_len);
                    approval_history = screen.history_len;
                } else try std.testing.expectEqual(approval_history, screen.history_len);
            }
            testAcknowledgeFullFrame(&ui);
        }
        try std.testing.expect(screen.visible("Allow once"));
        const record_count = ui.records.items.len;
        if (pending_canonical) try std.testing.expect(!ui.records.items[pending_index].output);
        if (!cancel_during_frame) ui.requestCancel(); // Empty-draft/no-queue Esc.
        try std.testing.expect(cancel.isRequested());
        try std.testing.expect(ui.permission == null);
        try replayToolFrame(&ui, &screen);
        if (!screen.visible("PRIOR-RESPONSE-17")) std.debug.print("APPROVAL_CANCEL pending_canonical={any} history_delta={d} retained_prior={d} prior_visible=false\n", .{ pending_canonical, screen.history_len -| history_before, screen.count("PRIOR-RESPONSE-") });
        try std.testing.expect(screen.visible("PRIOR-RESPONSE-17"));
        try std.testing.expectEqual(@as(usize, 18), screen.count("PRIOR-RESPONSE-"));
        for (0..18) |i| {
            var marker: [32]u8 = undefined;
            const value = try std.fmt.bufPrint(&marker, "PRIOR-RESPONSE-{d:0>2}", .{i});
            try std.testing.expectEqual(@as(usize, 1), screen.count(value));
        }
        try std.testing.expectEqual(@as(usize, 0), screen.count("Allow once"));
        try std.testing.expectEqual(@as(usize, 0), screen.count("CANCEL-GHOST-PREVIEW"));
        try std.testing.expectEqual(record_count, ui.records.items.len);
        if (pending_canonical) {
            try std.testing.expect(ui.records.items[pending_index].output);
            try std.testing.expect(screen.visible("PENDING-CANONICAL-RESPONSE"));
            try std.testing.expectEqual(@as(usize, 1), screen.count("PENDING-CANONICAL-RESPONSE"));
        } else try std.testing.expectEqual(approval_history, screen.history_len);
    }
}
test "inline approval never covers transcript by borrowing" {
    try text.initLocale();
    for (0..4) |scenario| {
        var cancel: p.Cancellation = .{};
        var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
        defer bridge.deinit();
        var ui = fixtureUi(&bridge, &cancel);
        defer ui.deinit();
        _ = try ui.add(.assistant, "owned-0\nowned-1\nowned-2\nowned-3\nowned-4\nowned-5");
        var screen: @import("../tests/regular_screen.zig").Screen = .{};
        try ui.draw();
        if (scenario == 0) try screen.replay(ui.frame);
        if (scenario == 1) ui.frame_fresh = false;
        testAcknowledgeFullFrame(&ui);
        if (scenario == 2) {
            ui.resize(.{ .columns = 79, .rows = 24 });
            ui.resize(.{ .columns = 80, .rows = 24 });
        }
        if (scenario == 3) ui.size.columns = 70;
        var description: Io.Writer.Allocating = .init(std.testing.allocator);
        defer description.deinit();
        for (0..32) |i| try description.writer.print("owned synthetic approval line {d}\n", .{i});
        const host = bridge.host();
        try host.emit_fn(host.context, .{ .permission = .{ .id = 14, .tool_name = "bash", .description = description.written() } }, &cancel);
        var item = bridge.pop().?;
        try ui.event(item);
        item.deinit();
        try ui.draw();
        try std.testing.expectEqual(@as(usize, 0), ui.frame_borrow_rows);
        try std.testing.expectEqual(@as(usize, 0), ui.frame_menu_history.?.borrowed.len);
        try std.testing.expect(ui.displayed_permission == null);
        if (scenario == 0) {
            try screen.replay(ui.frame);
            for ([_][]const u8{ "owned-0", "owned-1", "owned-2", "owned-3", "owned-4", "owned-5" }) |marker| {
                try std.testing.expect(screen.visible(marker));
                try std.testing.expectEqual(@as(usize, 1), screen.count(marker));
            }
        }
        testAcknowledgeFullFrame(&ui);
    }
}
test "approval waiting pulse never adds repeated prompts to native scrollback" {
    try text.initLocale();
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    ui.busy = true;
    ui.clock_ms = 80;
    ui.dirty = false;
    ui.animate();
    try std.testing.expect(ui.dirty); // Ordinary execution still animates.
    ui.mode = .awaiting_permission;
    _ = try ui.add(.user, "owned request before approval");
    _ = try ui.add(.assistant, "owned assistant before approval");
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try replayToolFrame(&ui, &screen);
    var source: Io.Writer.Allocating = .init(std.testing.allocator);
    defer source.deinit();
    for (0..125) |i| try source.writer.print("synthetic-step-{d}: Chinese 中文注释 only; abcdefghijklmnopqrstuvwxyz abcdefghijklmnopqrstuvwxyz\n", .{i});
    const host = bridge.host();
    try host.emit_fn(host.context, .{ .permission = .{ .id = 14, .tool_name = "bash", .description = source.written() } }, &cancel);
    var item = bridge.pop().?;
    try ui.event(item);
    item.deinit();
    try replayToolFrame(&ui, &screen);
    const history_before = screen.history_len;
    try std.testing.expect(screen.visible("Allow once"));
    ui.dirty = false;
    for (2..66) |tick| {
        ui.clock_ms = tick * 80;
        ui.animate();
        try std.testing.expect(!ui.dirty); // No key/event: no repeated preview.
        // Explicit redraws (input/events) must still preserve tail ownership.
        try replayToolFrame(&ui, &screen);
        try std.testing.expectEqual(history_before, screen.history_len);
        try std.testing.expectEqual(@as(usize, 1), screen.count("Allow once"));
        try std.testing.expectEqual(@as(usize, 23), screen.row);
        try std.testing.expectEqual(@as(?u64, 14), ui.displayed_permission);
    }
    ui.dirty = true;
    ui.clock_ms += 80;
    ui.animate();
    try std.testing.expect(ui.dirty); // Do not swallow a real event's repaint.
    ui.clearPermission();
    ui.dirty = false;
    ui.clock_ms += 80;
    ui.animate();
    try std.testing.expect(ui.dirty); // Animation resumes once approval ends.
    try std.testing.expect(!cancel.isRequested());
}
test "spinner follows wall time without waking a quiet or passively resized composer" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.dirty = false;
    ui.clock_ms = 59;
    try std.testing.expectEqual(idle_poll_ms, ui.baseWaitMs());
    ui.busy = true;
    try std.testing.expectEqual(@as(u16, 1), ui.nextWaitMs(false));
    try std.testing.expectEqualStrings("⠋", activity.spinner(ui.clock_ms));
    ui.animate();
    try std.testing.expect(!ui.dirty);
    ui.clock_ms = 60;
    ui.animate();
    try std.testing.expect(ui.dirty);
    try std.testing.expectEqualStrings("⠙", activity.spinner(ui.clock_ms));

    ui.last_draw_ms = ui.clock_ms;
    ui.busy = false;
    ui.dirty = false;
    ui.clock_ms = 419; // Missed several frames; no catch-up loop or replay.
    ui.animate();
    try std.testing.expect(!ui.dirty);
    try std.testing.expectEqual(idle_poll_ms, ui.baseWaitMs());
    ui.busy = true;
    ui.resize_waiting = true;
    ui.animate();
    try std.testing.expect(!ui.dirty);
    ui.resize_waiting = false;
    ui.animate();
    try std.testing.expect(ui.dirty);
    try std.testing.expectEqualStrings("⠦", activity.spinner(ui.clock_ms));
    // A busy glyph boundary that is not also a tint or tool-flow boundary.
    ui.last_draw_ms = ui.clock_ms;
    ui.dirty = false;
    ui.clock_ms = 420;
    ui.animate();
    try std.testing.expect(ui.dirty);
    try std.testing.expectEqualStrings("⠧", activity.spinner(ui.clock_ms));
    try std.testing.expectEqualStrings("⠋", activity.spinner(600));
}

test "idle poll sleeps longer but keeps escape and flash deadlines" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.dirty = false;
    ui.clock_ms = 1000;
    try std.testing.expectEqual(@as(u16, 100), ui.baseWaitMs());
    // A working task keeps the short poll for progress/completion.
    ui.busy = true;
    try std.testing.expectEqual(@as(u16, 16), ui.baseWaitMs());
    ui.busy = false;
    // A pending Escape ambiguity expires in 150ms, not after the idle window.
    ui.parser.escape_len = 1;
    ui.last_input_ms = 1000;
    try std.testing.expectEqual(@as(u16, 100), ui.baseWaitMs());
    ui.clock_ms = 1080;
    try std.testing.expectEqual(@as(u16, 70), ui.baseWaitMs());
    ui.parser.escape_len = 0;
    // The transient effort confirmation keeps its own deadline.
    ui.effort_flash = .{ .level = .high, .until_ms = 1090 };
    try std.testing.expectEqual(@as(u16, 10), ui.baseWaitMs());
}
test "ordinary redraws coalesce from the previous draw start while input stays urgent" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    // Nothing pending: no idle redraw and no cadence wake-up is requested.
    ui.dirty = false;
    try std.testing.expect(!ui.drawReady() and !ui.drawDue());

    // Keyboard input is urgent but still waits for an already-started frame.
    ui.clock_ms = 1000;
    ui.urgent_draw = true;
    ui.dirty = true;
    try std.testing.expect(ui.drawDue());
    ui.frame = "partial";
    try std.testing.expect(!ui.drawDue());
    ui.frame = "";
    try ui.draw();
    try std.testing.expectEqual(@as(u64, 1000), ui.last_draw_ms);
    // Only staging that fresh draw consumes the urgent bit; draw() itself keeps
    // it so a caller cannot lose input without writing a frame.
    try std.testing.expect(ui.urgent_draw);
    ui.urgent_draw = false;
    testAcknowledgeFullFrame(&ui);
    ui.dirty = false;

    // Ordinary work waits only for the rest of the interval, never a new one.
    ui.clock_ms = 1005;
    ui.dirty = true;
    try std.testing.expect(!ui.drawDue());
    try std.testing.expectEqual(@as(u16, 3), ui.cadenceWaitMs());
    ui.clock_ms = 1007;
    try std.testing.expect(!ui.drawDue());
    try std.testing.expectEqual(@as(u16, 1), ui.cadenceWaitMs());
    ui.clock_ms = 1008;
    try std.testing.expect(ui.drawDue());

    // Unproven geometry keeps its own inhibited state and never enters the
    // cadence by timer, even when input is urgent.
    ui.resize_waiting = true;
    ui.urgent_draw = true;
    try std.testing.expect(!ui.drawReady() and !ui.drawDue());
}
test "canonical stream commit drains long finalized paragraphs by complete prefix" {
    for ([_]u16{ 80, 187 }) |columns| for ([_]bool{ false, true }) |newline| for ([_]bool{ false, true }) |natural| {
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        var terminal: terminal_module.Terminal = .{ .fd = -1, .owned = false, .original = undefined, .original_flags = 0, .active = false };
        ui.terminal = &terminal;
        ui.size = .{ .columns = columns, .rows = 39 };
        ui.natural_flow = natural;
        const source = try testLongCanonicalSource(std.testing.allocator, newline);
        defer std.testing.allocator.free(source);
        const rendered = try markdown.render(std.testing.allocator, source, .{ .columns = columns - 1, .max_lines = 8192 });
        defer markdown.release(std.testing.allocator, rendered);
        try std.testing.expect(!rendered.truncated);
        var drawn: usize = 0;
        try ui.replaceCommitted(&.{.{ .text = source }}, false, true);
        const index = ui.records.items.len - 1;
        const body = ui.records.items[index].stream.?;
        var saw_preview = false;
        var frames: usize = 0;
        while (!ui.records.items[index].output and frames < 100) : (frames += 1) {
            const old_base = body.base;
            const old_written = ui.records.items[index].stream_written;
            try ui.draw();
            try std.testing.expect(body.arena.queryCapacity() > 0);
            const entry = ui.frame_records[0];
            const expected = body.releaseLimit(body.visibleRows().len);
            try std.testing.expectEqual(expected, entry.stream_rows);
            if (expected < body.visibleRows().len) {
                saw_preview = true;
                try std.testing.expect(!entry.visible_complete);
                try std.testing.expectEqual(body.visibleSourceEndForRows(expected), entry.visible_source_end);
            }
            try testNativePrefix(&ui, rendered.lines, &drawn);
            testAcknowledgeFullFrame(&ui);
            try std.testing.expectEqual(old_written + expected, ui.records.items[index].stream_written);
            try std.testing.expect(body.base >= old_base);
            try std.testing.expect(!std.mem.eql(u8, ui.notice.text, "Display commit incomplete; output retained"));
            if (!body.isDrained()) {
                try std.testing.expect(!ui.records.items[index].output);
                try std.testing.expect(body.arena.queryCapacity() > 0);
            }
        }
        try std.testing.expect(saw_preview);
        try std.testing.expect(frames > 1 and frames < 100);
        try std.testing.expect(body.isDrained());
        try std.testing.expectEqual(source.len, body.base);
        try std.testing.expectEqual(rendered.lines.len, drawn);
        try std.testing.expect(ui.records.items[index].output);
        try std.testing.expect(ui.records.items[index].delivery_complete);
        try std.testing.expectEqual(@as(usize, 0), body.arena.queryCapacity());
        try std.testing.expectEqual(@as(usize, 0), ui.records.items[index].lines.len);
        try std.testing.expect(ui.records.items[index].cache == null);
    };
}

fn replayAnswerFrame(ui: *Ui, screen: *@import("../tests/regular_screen.zig").Screen, expected_text: ?[]const u8) !void {
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expect(!screen.visible("Final answer") and !screen.visible("End of answer"));
    try std.testing.expect(std.mem.find(u8, ui.frame, theme.answer) == null);
    if (expected_text) |body| try std.testing.expect(screen.visible(body));
    testAcknowledgeFullFrame(ui);
}

test "phase reports and the complete reply survive quick answers" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    _ = try ui.add(.user, "inspect");
    try ui.toolCompleted(7, .{ .kind = .read, .label = "first.txt" }, .{ .text = "" }, false);
    try ui.replaceCommitted(&.{
        .{ .text = "One more check" },
        .{ .tool_call = .{ .id = "next", .name = "read_file", .arguments = "{}" } },
    }, false, true);
    try ui.toolCompleted(8, .{ .kind = .read, .label = "second.txt" }, .{ .text = "" }, false);
    _ = try ui.add(.quick, "side-question\nside-answer");
    try ui.appendDraft(.assistant, "Combined result");
    try replayAnswerFrame(&ui, &screen, null);
    try ui.replaceCommitted(&.{.{ .text = "Combined result" }}, false, true);
    try replayAnswerFrame(&ui, &screen, "Combined result");
    try std.testing.expectEqualStrings("Combined result", ui.records.items[ui.records.items.len - 1].body.items);
    _ = try ui.add(.user, "simple question");
    try ui.replaceCommitted(&.{.{ .text = "\n\nsimple reply" }}, false, true);
    try replayAnswerFrame(&ui, &screen, null);
    try expectBlankBetween(&screen, "simple question", "simple reply");
    try std.testing.expectEqual(@as(usize, 1), screen.count("side-answer"));
    try std.testing.expectEqual(@as(usize, 1), screen.count("One more check"));
}

test "a long streamed reply defers scrollback until its canonical commit" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    _ = try ui.add(.user, "inspect");
    try ui.toolCompleted(null, .{ .kind = .read, .label = "file.txt" }, .{ .text = "" }, false);
    var source: Io.Writer.Allocating = .init(std.testing.allocator);
    defer source.deinit();
    try source.writer.writeAll("\n\nresult-start\n");
    for (0..48) |_| try source.writer.writeAll("result-line\n");
    try source.writer.writeAll("result-end");
    const body = source.written();
    try ui.appendDraft(.assistant, body);
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(ui.records.items[ui.draft.?].stream_written > 0);
    try std.testing.expect(!screen.visible("file.txt") and screen.count("result-start") == 0);
    try ui.replaceCommitted(&.{.{ .text = body }}, false, true);
    try replayAnswerFrame(&ui, &screen, "result-end");
    try replayAnswerFrame(&ui, &screen, null);
    try std.testing.expect(!screen.visible("file.txt"));
    try std.testing.expectEqual(@as(usize, 1), screen.count("result-start"));
    try std.testing.expectEqual(@as(usize, 48), screen.count("result-line"));
    try std.testing.expectEqual(@as(usize, 1), screen.count("result-end"));
}

test "streaming immediately retires calls and keeps the answer gap at task end" {
    for ([_][]const u8{
        "final result",
        "\nfinal result",
        "\n\nfinal result",
        // The visible text fits, even though the two opening blanks would overflow.
        "\n\nfinal result\nline two\nline three",
    }) |reply| try checkStreamedReplyGap(reply);
}

fn checkStreamedReplyGap(reply: []const u8) !void {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.size.rows = 8;
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .rows = 8 };
    ui.busy = true;
    _ = try ui.add(.user, "inspect");
    try ui.toolCompleted(null, .{ .kind = .read, .label = "result.txt" }, .{ .text = "" }, false);
    try replayToolFrame(&ui, &screen);
    try ui.applyEvent(.{ .text = reply }, false, true);
    try replayAnswerFrame(&ui, &screen, null);
    try std.testing.expect(!screen.visible("result.txt") and screen.visible("final result"));
    try ui.applyEvent(.{ .assistant_committed = &.{.{ .text = reply }} }, false, true);
    try replayAnswerFrame(&ui, &screen, null);
    try std.testing.expect(!screen.visible("result.txt") and screen.visible("final result"));
    try ui.applyEvent(.{ .finished = .{ .status = .success } }, false, true);
    try replayAnswerFrame(&ui, &screen, "final result");
    try expectBlankBetween(&screen, "inspect", "final result");
    try std.testing.expectEqual(@as(usize, 1), screen.count("final result"));
}

test "steering keeps replies in order after the call window retires" {
    for ([_]r.Status{ .success, .canceled, .failed }) |status| {
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        ui.busy = true;
        var screen: @import("../tests/regular_screen.zig").Screen = .{};
        _ = try ui.add(.user, "inspect");
        try ui.toolCompleted(null, .{ .kind = .read, .label = "file.txt" }, .{ .text = "" }, false);
        try ui.applyEvent(.{ .assistant_committed = &.{.{ .text = "first result\nfirst tail" }} }, false, true);
        try replayAnswerFrame(&ui, &screen, null);
        try std.testing.expect(screen.visible("first result"));
        try ui.applyEvent(.{ .user_committed = .{ .id = 2, .text = "more detail" } }, false, true);
        try std.testing.expectEqual(0, ui.stageCount());
        try ui.applyEvent(.{ .text = "complete result" }, false, true);
        try ui.applyEvent(.{ .assistant_committed = &.{.{ .text = "complete result" }} }, false, true);
        try replayAnswerFrame(&ui, &screen, null);
        try std.testing.expect(screen.visible("complete result"));
        try ui.applyEvent(.{ .finished = .{ .status = status } }, false, true);
        try replayAnswerFrame(&ui, &screen, if (status == .success) "complete result" else null);
        try expectAdjacentRows(&screen, "first result", "first tail");
        try expectBlankBetween(&screen, "first tail", "more detail");
        try std.testing.expectEqual(@as(usize, 1), screen.count("first result"));
        try std.testing.expectEqual(@as(usize, 1), screen.count("complete result"));
    }
}

test "replayed steering preserves both replies with one task summary" {
    for ([_]bool{ true, false }) |history_page| {
        var fake = FakeRemote{ .snapshot = .{ .available = true } };
        var harness: UiFixture = .{};
        var ui = harness.init(&fake);
        defer harness.deinit(&ui);
        var screen: @import("../tests/regular_screen.zig").Screen = .{};
        const entries = [_]struct { r.Event, ?u64 }{
            .{ .{ .user_committed = .{ .id = 1, .text = "inspect" } }, 0 },
            .{ .{ .tool_result = .{ .id = 1, .name = "bash", .result = .{ .text = "ok" } } }, 1 },
            .{ .{ .assistant_committed = &.{.{ .text = "earlier result\nearlier tail" }} }, null },
            .{ .{ .user_committed = .{ .id = 2, .text = "more detail" } }, 1 },
            .{ .{ .assistant_committed = &.{.{ .text = "last result" }} }, null },
            .{ .{ .finished = .{ .status = .success, .archived_summary = true, .tool_calls = 1, .duration_ms = 123 } }, null },
        };
        for (entries) |entry| {
            if (history_page) {
                const item = session_client.Item{ .event = entry[0], .tool_ordinal = entry[1], .history_replay = true, .storage = &.{}, .allocator = std.testing.allocator };
                try ui.applyHistoryItem(&item);
            } else try ui.applyNumberedEvent(entry[0], false, true, entry[1]);
            try replayAnswerFrame(&ui, &screen, if (entry[0] == .finished) "last result" else null);
        }
        try expectAdjacentRows(&screen, "earlier result", "earlier tail");
        try expectBlankBetween(&screen, "earlier tail", "more detail");
        try std.testing.expectEqual(1, screen.count("1 tool call"));
        try std.testing.expectEqual(@as(usize, 1), screen.count("earlier result"));
        try std.testing.expectEqual(@as(usize, 1), screen.count("last result"));
    }
}

test "final reply keeps original Markdown and heading colors" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    _ = try ui.add(.user, "inspect");
    try ui.toolCompleted(null, .{ .kind = .read, .label = "file.txt" }, .{ .text = "" }, false);
    const body = "## Check complete\n\nDetails: `config.json` is valid.";
    try ui.replaceCommitted(&.{.{ .text = body }}, false, true);
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, ui.frame, theme.answer));
    try std.testing.expect(std.mem.find(u8, ui.frame, theme.heading ++ "Check complete") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, theme.inline_code ++ "config.json") != null);
    try std.testing.expectEqual(@as(usize, 1), screen.count("Check complete"));
    try std.testing.expectEqual(@as(usize, 1), screen.count("Details: config.json is valid."));
    try std.testing.expectEqualStrings(body, ui.records.items[ui.records.items.len - 1].body.items);
    testAcknowledgeFullFrame(&ui);
}

test "long progress keeps one row per phase and the final answer drains before its summary" {
    const t = std.testing;
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.busy = true;
    ui.size = .{ .columns = 52, .rows = 9 };
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .columns = 52, .rows = 9 };
    _ = try ui.add(.user, "inspect this");
    var source: Io.Writer.Allocating = .init(t.allocator);
    defer source.deinit();
    for (0..70) |_| try source.writer.writeAll("interim-row\n");
    try source.writer.writeAll("interim-end");
    const progress = source.written();
    try ui.appendDraft(.assistant, progress);
    try replayToolFrame(&ui, &screen);
    try t.expect(screen.visible("interim-end"));
    try t.expect(screen.count("interim-row") < ui.size.rows);
    try ui.applyEvent(.{ .assistant_committed = &.{
        .{ .text = progress },
        .{ .tool_call = .{ .id = "first", .name = "bash", .arguments = "{}" } },
    } }, false, true);
    try ui.toolCompleted(null, .{ .kind = .bash, .label = "temporary-call" }, .{ .text = "" }, false);
    try replayToolFrame(&ui, &screen);
    try t.expect(screen.visible("temporary-call") and screen.visible("interim-row"));
    try ui.applyEvent(.{ .assistant_committed = &.{
        .{ .text = "new update" },
        .{ .tool_call = .{ .id = "next", .name = "bash", .arguments = "{}" } },
    } }, false, true);
    try replayToolFrame(&ui, &screen);
    try t.expect(screen.visible("new update"));
    try t.expect(screen.visible("interim-row"));
    try t.expectEqual(0, screen.count("temporary-call"));
    source.clearRetainingCapacity();
    try source.writer.writeAll("answer-start\n");
    for (0..210) |_| try source.writer.writeAll("answer-part abcdefghijklmnopqrstuvwxyz\n");
    try source.writer.writeAll("answer-end");
    const reply = source.written();
    try ui.appendDraft(.assistant, reply);
    try replayToolFrame(&ui, &screen);
    try t.expect(!screen.visible("new update") and screen.visible("answer-part"));
    try ui.applyEvent(.{ .assistant_committed = &.{.{ .text = reply }} }, false, true);
    const terminal: r.Terminal = .{ .status = .success, .duration_ms = 4321, .tool_calls = 2 };
    try ui.applyEvent(.{ .finished = terminal }, false, true);
    ui.queueTerminalNotice(terminal);
    for (0..32) |_| {
        try replayToolFrame(&ui, &screen);
        if (screen.visible("2 tool calls")) break;
    } else return error.MissingSummary;
    try expectAdjacentRows(&screen, "interim-row", "new update");
    try expectBlankBetween(&screen, "new update", "answer-start");
    try t.expectEqual(0, screen.count("interim-end"));
    try t.expectEqual(0, screen.count("temporary-call"));
    try t.expectEqual(1, screen.count("new update"));
    try t.expectEqual(1, screen.count("answer-start"));
    try t.expectEqual(210, screen.count("answer-part"));
    try t.expectEqual(1, screen.count("answer-end"));
    try t.expectEqual(1, screen.count("2 tool calls"));
    try expectBlankBetween(&screen, "answer-end", "2 tool calls");
    try t.expectEqual(0, ui.records.items[2].stream.?.source.capacity);
}

test "empty stream updates do not withdraw the pending final answer" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.busy = true;
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try ui.applyEvent(.{ .assistant_committed = &.{.{ .text = "delivered answer" }} }, false, true);
    try ui.applyEvent(.{ .text = "" }, false, true);
    try ui.applyEvent(.{ .reasoning = "" }, false, true);
    try ui.applyEvent(.{ .finished = .{ .status = .success } }, false, true);
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(1, screen.count("delivered answer"));
}

test "a partial commit followed by another round leaves no premature truncation notice" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.busy = true;
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try ui.appendDraft(.assistant, "step in progress");
    try ui.applyEvent(.{ .assistant_committed = &.{} }, true, false);
    try replayToolFrame(&ui, &screen);
    try ui.applyEvent(.{ .state = .calling_model }, false, true);
    try std.testing.expectEqual(ui.clock_ms, ui.response_wait_started_ms.?);
    try ui.applyEvent(.{ .assistant_committed = &.{.{ .text = "final result" }} }, false, true);
    try std.testing.expect(ui.response_wait_started_ms == null);
    try ui.applyEvent(.{ .finished = .{ .status = .success } }, false, true);
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(1, screen.count("step in progress"));
    try std.testing.expectEqual(0, screen.count("truncated"));
    try std.testing.expectEqual(1, screen.count("final result"));
}
