test "stream rows publish only after ACK and matching canonical text is not duplicated" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    try seedShiftDraft(&ui);
    const index = ui.draft.?;
    const stream = ui.records.items[index].stream.?;
    try ui.draw();
    const capacity = stream.arena.queryCapacity();
    const base = stream.base;
    try std.testing.expect(capacity > 0 and stream.pinned and !stream.finished);
    stream.releaseDrainedRender();
    try std.testing.expectEqual(capacity, stream.arena.queryCapacity());
    try std.testing.expectEqual(base, stream.base);
    // The active body keeps no full styled prefix copy; only unwritten rows.
    try std.testing.expect(ui.records.items[index].flow_prefix == null);
    try std.testing.expect(ui.records.items[index].pending_stream_rows != 0);
    try std.testing.expect(!ui.records.items[index].output and !ui.records.items[index].pending_output);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try screen.replay(ui.frame);
    // Content arriving mid-frame cannot invalidate the delivery in flight.
    try ui.appendDraft(.assistant, "```");
    testAcknowledgeFullFrame(&ui);
    try std.testing.expect(ui.records.items[index].stream_written != 0);
    try std.testing.expect(stream.arena.queryCapacity() > 0);
    const unfinished_base = stream.base;
    const unfinished_window = stream.windowBytes();
    const unfinished_capacity = stream.arena.queryCapacity();
    stream.releaseDrainedRender();
    try std.testing.expectEqual(unfinished_capacity, stream.arena.queryCapacity());
    try std.testing.expectEqual(unfinished_base, stream.base);
    try std.testing.expectEqual(unfinished_window, stream.windowBytes());
    const body = try std.testing.allocator.dupe(u8, ui.records.items[index].body.items);
    defer std.testing.allocator.free(body);
    try ui.replaceCommitted(&.{.{ .text = body }}, false, true);
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(ui.records.items[index].output);
    try std.testing.expect(ui.records.items[index].flow_prefix == null);
    try std.testing.expectEqual(@as(usize, 35), screen.count("stream-row-"));
    try std.testing.expectEqual(@as(usize, 0), screen.count("Response revised"));
    try std.testing.expectEqual(@as(usize, 1), screen.count("stream-row-000"));
    try std.testing.expectEqual(@as(usize, 1), screen.count("stream-row-034"));
}
test "ACKed stream rows are not rewritten by ordinary repaints" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    try seedShiftDraft(&ui);
    const index = ui.draft.?;
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    const written = ui.records.items[index].stream_written;
    try std.testing.expect(written != 0);
    try ui.draw();
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(written, ui.records.items[index].stream_written);
    try std.testing.expectEqual(@as(usize, 0), screen.count("Response revised"));
    try std.testing.expect(screen.count("stream-row-000") <= 1);
}
test "width changes re-render only the retained window without duplicate rows" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    try seedShiftDraft(&ui);
    const index = ui.draft.?;
    const body = ui.records.items[index].stream.?;
    try std.testing.expectEqual(@as(usize, 80), body.columnCount());
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try ui.draw();
    try std.testing.expectEqual(@as(usize, 79), body.columnCount());
    try screen.replay(ui.frame);
    try std.testing.expectEqual(@as(usize, 1), screen.count("stream-row-000"));
    testAcknowledgeFullFrame(&ui);
    const written = ui.records.items[index].stream_written;
    // A width ABA re-analyzes only the retained window; frozen rows are never
    // replayed.
    ui.resize(.{ .columns = 40, .rows = 12 });
    try ui.draw();
    try std.testing.expectEqual(@as(usize, 39), body.columnCount());
    testAcknowledgeFullFrame(&ui);
    ui.resize(.{ .columns = 80, .rows = 24 });
    try ui.draw();
    try std.testing.expectEqual(@as(usize, 79), body.columnCount());
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expect(ui.records.items[index].stream_written >= written);
    try std.testing.expect(screen.count("stream-row-000") <= 1);
}
test "new stream text releases each row exactly once" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    try seedShiftDraft(&ui);
    const index = ui.draft.?;
    try ui.draw();
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    const old_written = ui.records.items[index].stream_written;
    try ui.appendDraft(.assistant, "stream-row-035 abcdefghijklmnopqrstuvwxyz abcdefghijklmnop\n");
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(ui.records.items[index].stream_written > old_written);
    try std.testing.expectEqual(@as(usize, 1), screen.count("stream-row-035"));
    try std.testing.expectEqual(@as(usize, 1), screen.count("stream-row-000"));
}
test "late ACK commits pinned rows and does not lose mid-frame content" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    try seedShiftDraft(&ui);
    const index = ui.draft.?;
    try ui.draw();
    const staged = ui.records.items[index].pending_stream_rows;
    try std.testing.expect(staged != 0);
    // Content arrives after staging but before the frame is acknowledged.
    try ui.appendDraft(.assistant, "stream-row-035 abcdefghijklmnopqrstuvwxyz abcdefghijklmnop\n");
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(staged, ui.records.items[index].stream_written);
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(@as(usize, 1), screen.count("stream-row-035"));
    try std.testing.expectEqual(@as(usize, 1), screen.count("stream-row-000"));
}
test "withdrawn streamed text is explained without clearing native scrollback" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    try seedShiftDraft(&ui);
    try ui.draw();
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    try ui.replaceCommitted(&.{}, false, true);
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(screen.count("stream-row-") > 0);
    try std.testing.expectEqual(@as(usize, 1), screen.count("Stream preview withdrawn"));
}
test "complete canonical retains body beyond large reasoning without synthetic clipping" {
    var cancel = p.Cancellation{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    try ui.appendDraft(.assistant, "BODY-NOT-YET-ACKED");
    const id = ui.records.items[ui.draft.?].id;
    const thought = try std.testing.allocator.alloc(u8, 70 * 1024);
    defer std.testing.allocator.free(thought);
    @memset(thought, 'r');
    const host = bridge.host();
    try host.emit_fn(host.context, .{ .assistant_committed = &.{ .{ .reasoning = thought }, .{ .text = "BODY-NOT-YET-ACKED" } } }, &cancel);
    var item = bridge.pop().?;
    defer item.deinit();
    try std.testing.expect(!item.display_truncated and item.canonical_complete);
    try std.testing.expectEqualSlices(u8, thought, item.event.assistant_committed[0].reasoning);
    try std.testing.expectEqualStrings("BODY-NOT-YET-ACKED", item.event.assistant_committed[1].text);
    try ui.event(item);
    const index = ui.record_index.get(id).?;
    try std.testing.expectEqualStrings("BODY-NOT-YET-ACKED", ui.records.items[index].body.items);
    try std.testing.expect(!ui.records.items[index].clipped);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(@as(usize, 1), screen.count("BODY-NOT-YET-ACKED"));
}
test "complete empty canonical withdraws an unacknowledged streamed body" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    try ui.appendDraft(.assistant, "withdraw-me");
    const id = ui.records.items[ui.draft.?].id;
    try ui.replaceCommitted(&.{}, false, true);
    try std.testing.expect(ui.record_index.get(id) == null);
}
test "clipped canonical never replaces a complete displayed stream" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    try seedShiftDraft(&ui);
    const index = ui.draft.?;
    try ui.draw();
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    const preview = try std.testing.allocator.dupe(u8, ui.records.items[index].body.items);
    defer std.testing.allocator.free(preview);
    // display_truncated canonical is not a complete body: the long preview and
    // its rows must survive, with an explicit notice instead of a rewrite.
    try ui.replaceCommitted(&.{.{ .text = "cropped final" }}, true, true);
    try std.testing.expect(ui.records.items[index].clipped);
    try std.testing.expectEqualStrings(preview, ui.records.items[index].body.items);
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(@as(usize, 1), screen.count("stream-row-034"));
    try std.testing.expectEqual(@as(usize, 0), screen.count("cropped final"));
    try std.testing.expectEqual(@as(usize, 1), screen.count("truncated for display"));
}
test "native history viewport stays stable during streaming and revisions are explicit" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    _ = try ui.add(.user, "stream-goal");
    try seedShiftDraft(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try replayToolFrame(&ui, &screen);
    // A native viewport is an absolute slice of scrollback+screen, NOT Ui.scroll.
    // Pin an observer eight rows above the current bottom; send no wheel input.
    try std.testing.expect(screen.history_len >= 8);
    const view_top = screen.history_len - 8;
    var pinned: [24]@TypeOf(screen.grid[0]) = undefined;
    for (&pinned, 0..) |*line, index| @memcpy(line, nativeLine(&screen, view_top + index));
    const history = screen.history_len;
    for (35..43) |row_index| {
        var buffer: [96]u8 = undefined;
        const line = try std.fmt.bufPrint(&buffer, "stream-row-{d:0>3} abcdefghijklmnopqrstuvwxyz abcdefghijklmnop\n", .{row_index});
        try ui.appendDraft(.assistant, line);
        try ui.draw();
        try std.testing.expect(ui.frame_sparse);
        try std.testing.expect(std.mem.find(u8, ui.frame, "\x1b[1M") == null);
        try std.testing.expect(std.mem.find(u8, ui.frame, "\n") != null);
        try std.testing.expect(std.mem.find(u8, ui.frame, "stream-row-020") == null);
        try screen.replay(ui.frame);
        try std.testing.expect(screen.history_len > history);
        for (&pinned, 0..) |*line_, index| try std.testing.expectEqualSlices(u8, line_, nativeLine(&screen, view_top + index));
        try std.testing.expectEqual(@as(usize, 23), screen.row);
        try std.testing.expect(screen.visible(line[0..14]));
        testAcknowledgeFullFrame(&ui);
    }
    try ui.replaceCommitted(&.{.{ .text = "final-canonical-only" }}, false, true);
    try ui.draw();
    try std.testing.expect(!ui.frame_sparse);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    try replayToolFrame(&ui, &screen);
    // Already-visible previews remain identifiable, not silently erased or
    // presented as the corrected canonical answer.
    try std.testing.expect(screen.count("stream-row-") > 0);
    try std.testing.expectEqual(@as(usize, 1), screen.count("Response revised"));
    try std.testing.expectEqual(@as(usize, 1), screen.count("final-canonical-only"));
    try std.testing.expectEqual(@as(usize, 1), screen.count("stream-goal"));
}
test "tail snapshots publish only on full ACK and own bytes after record invalidation" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    try ui.appendDraft(.assistant, "stable-body-A");
    try ui.draw();
    try std.testing.expect(ui.tail_snapshot == null and ui.frame_tail_snapshot != null);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expect(std.mem.find(u8, ui.tail_snapshot.?.rows[0], "stable-body-A") != null);
    // appendDraft invalidates/frees Record.lines; the acknowledged copy stays valid.
    try ui.appendDraft(.assistant, "-extended");
    try std.testing.expect(std.mem.find(u8, ui.tail_snapshot.?.rows[0], "stable-body-A") != null);
    try ui.draw();
    try std.testing.expect(ui.frame_sparse);
    try std.testing.expect(std.mem.find(u8, ui.tail_snapshot.?.rows[0], "extended") == null);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expect(std.mem.find(u8, ui.tail_snapshot.?.rows[0], "extended") != null);
    try ui.draw();
    try std.testing.expect(ui.frame_sparse);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, ui.frame, "\x1b[K"));
    try screen.replay(ui.frame);
    try std.testing.expect(screen.visible("stable-body-A-extended"));
    try std.testing.expectEqual(screen.rows - 1, screen.row);
    testAcknowledgeFullFrame(&ui);
}
test "resize defers idle and busy screens during live geometry changes but input may resume early" {
    for ([_]bool{ false, true }) |busy| {
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        ui.busy = busy;
        _ = try ui.add(.assistant, "stable resize body");
        try ui.draw();
        testAcknowledgeFullFrame(&ui);
        for ([_]terminal_module.Size{ .{ .columns = 40, .rows = 24 }, .{ .columns = 40, .rows = 12 }, .{ .columns = 80, .rows = 24 } }) |size| {
            ui.resize(size);
            try std.testing.expect(ui.resize_waiting and !ui.dirty and !ui.drawReady());
            try std.testing.expect(ui.frame.len == 0 and ui.resize_rescue.len == 0);
            try std.testing.expect(ui.tail_snapshot == null and !ui.frame_fresh);
            // Arbitrarily advanced time with only resize reports and animation
            // pulses never produces a frame: no timer, no automatic repair.
            for (0..20) |_| {
                ui.clock_ms += 20;
                ui.resize(size);
                ui.animate();
                try std.testing.expect(!ui.drawReady() and !ui.dirty);
                try std.testing.expect(ui.frame.len == 0 and ui.resize_rescue.len == 0);
            }
        }
        try Ui.key(&ui, .{ .text = .{ .value = "x", .pasted = false } });
        try std.testing.expect(ui.drawReady() and !ui.resize_waiting);
        try std.testing.expectEqualStrings("x", ui.editor.bytes.items);
        try ui.draw();
        try std.testing.expect(ui.frame_fresh and !ui.display_changed);
        testAcknowledgeFullFrame(&ui);
        try std.testing.expect(ui.tail_snapshot != null);
    }
}
test "resize alone never draws and the next real input draws once at the new size" {
    try text.initLocale();
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .columns = 80, .rows = 24 };
    try Ui.key(&ui, .{ .text = .{ .value = "visible draft", .pasted = false } });
    try replayToolFrame(&ui, &screen);
    const size: terminal_module.Size = .{ .columns = 60, .rows = 12 };
    ui.resize(size);
    // The new dimensions are current, and every old authority/bottom proof is gone.
    try std.testing.expectEqual(size.columns, ui.size.columns);
    try std.testing.expectEqual(size.rows, ui.size.rows);
    try std.testing.expect(ui.resize_waiting and !ui.dirty and !ui.drawReady());
    try std.testing.expect(ui.tail_snapshot == null and !ui.tail_bottom and ui.abandon_tail);
    // No autonomous payload, however far the clock advances.
    for (0..20) |_| {
        ui.clock_ms += 80;
        ui.resize(size);
        ui.animate();
        try std.testing.expect(!ui.drawReady() and !ui.dirty);
        try std.testing.expect(ui.frame.len == 0 and ui.resize_rescue.len == 0);
    }
    // The next real input establishes one fresh bottom-anchored frame at the
    // new width without replaying history.
    try Ui.key(&ui, .{ .text = .{ .value = "!", .pasted = false } });
    try std.testing.expect(ui.drawReady() and !ui.resize_waiting);
    try ui.draw();
    try std.testing.expectEqual(size.columns, ui.frame_size.columns);
    try std.testing.expectEqual(size.rows, ui.frame_size.rows);
    try std.testing.expect(std.mem.find(u8, ui.frame, "visible draft!") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "\x1b[999B") == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "\x1b[2J") == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "\x1b[0J") == null);
    try std.testing.expect(std.mem.startsWith(u8, ui.frame, terminal_module.sync_begin ++ "\x1b[?25l\r"));
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expect(ui.tail_snapshot != null);
    try std.testing.expectEqualStrings("visible draft!", ui.editor.bytes.items);
}
test "terminal tab switches replace the busy prompt and queued preview exactly once" {
    try text.initLocale();
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.natural_flow = true;
    ui.busy = true;
    const original = ui.size;
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .columns = 80, .rows = 24 };
    _ = try ui.add(.user, "keep-history");
    try replayToolFrame(&ui, &screen);
    _ = try ui.inbox.enqueue(std.testing.allocator, .follow_up, "queue-marker");
    _ = try ui.editor.insert("pending-draft");
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(ui.menu_history.?.borrowed.len == 0 and screen.visible("keep-history"));
    for ([_]terminal_module.Size{ .{ .columns = 80, .rows = 23 }, .{ .columns = 74, .rows = 24 } }, 0..) |size, i| {
        for ("\x1b[O") |byte| try ui.feedInput(&.{byte});
        ui.resize(size);
        ui.resize(original);
        try ui.feedInput("\x1b[I");
        try std.testing.expect(!ui.editor.paste_lossy and ui.resize_waiting);
        try std.testing.expect(!ui.tail_relative and ui.tail_snapshot == null);
        _ = try ui.add(.assistant, if (i == 0) "result-a" else "result-b");
        try replayToolFrame(&ui, &screen);
        for ([_][]const u8{ "keep-history", "result-a", "queue-marker", "pending-draft", "fixture@" }) |marker|
            try std.testing.expectEqual(@as(usize, 1), screen.count(marker));
        try std.testing.expect(ui.tail_relative and ui.resize_rows == 0);
    }
    try std.testing.expect(screen.visible("result-b"));
}
test "resizing a queued task preserves the user row right up to the input margin" {
    try text.initLocale();
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.natural_flow = true;
    ui.busy = true;
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .columns = 80, .rows = 24 };
    const question = "question-" ++ @as([60]u8, @splat('x'));
    _ = try ui.add(.user, question);
    try replayToolFrame(&ui, &screen);
    _ = try ui.inbox.enqueue(std.testing.allocator, .follow_up, "queue-marker");
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(screen.visible(question));
    screen.columns = question.len + 1;
    ui.resize(.{ .columns = screen.columns, .rows = screen.rows });
    _ = try ui.add(.assistant, "task-result");
    try replayToolFrame(&ui, &screen);
    for ([_][]const u8{ question, "task-result", "queue-marker", "fixture@" }) |marker|
        try std.testing.expectEqual(@as(usize, 1), screen.count(marker));
}
test "resize drops the relative repaint on wrap or an interrupted write" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.natural_flow = true;
    const original = ui.size;
    _ = try ui.editor.insert("input-longer-than-narrow-tab");
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    ui.resize(.{ .columns = 16, .rows = 24 });
    ui.resize(original);
    try std.testing.expect(ui.resize_rows == 0);
    try ui.draw();
    try std.testing.expect(std.mem.startsWith(u8, ui.frame, terminal_module.sync_begin ++ "\x1b[?25l\r\r\n"));
    testAcknowledgeFullFrame(&ui);
    ui.resize(.{ .columns = 78, .rows = 24 });
    try std.testing.expect(ui.resize_rows != 0);
    try ui.draw();
    ui.frame_offset = 1;
    ui.resize(original);
    try std.testing.expect(ui.resize_rows == 0 and ui.resize_rescue.len != 0);
}
test "resize revokes approval across ABA and only a complete new frame acknowledges" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.permission = .{ .id = 42, .description = try std.testing.allocator.dupe(u8, "settled resize approval"), .clipped = false };
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    ui.clock_ms = 1000;
    ui.resize(.{ .columns = 60, .rows = 12 });
    ui.clock_ms = 1100;
    const restored: terminal_module.Size = .{ .columns = 80, .rows = 24 };
    ui.resize(restored);
    ui.resize(restored); // A repeated report of the restored size is not an ACK.
    try std.testing.expect(!ui.drawReady() and ui.displayed_permission == null);
    // ABA plus arbitrarily advanced time still cannot revive the authority or
    // produce an autonomous frame.
    ui.clock_ms = 1250;
    ui.resize(restored);
    ui.clock_ms = 4000;
    ui.resize(restored);
    ui.animate();
    try std.testing.expect(!ui.drawReady() and !ui.dirty);
    try std.testing.expect(ui.frame.len == 0 and ui.resize_rescue.len == 0);
    // Only genuine input/content resumes drawing, and the approval still needs a
    // complete fresh frame at the current geometry before Enter may confirm it.
    ui.requestDraw();
    try std.testing.expect(ui.drawReady() and ui.displayed_permission == null);
    try ui.draw();
    try std.testing.expect(ui.frame_permission == 42 and ui.displayed_permission == null);
    // A partial frame interrupted by another resize may publish nothing, but the
    // genuine content it carried keeps its draw obligation: only the old ACK dies.
    ui.frame_offset = 1;
    ui.resize(.{ .columns = 70, .rows = 20 });
    ui.finishFrame();
    try std.testing.expect(ui.displayed_permission == null and !ui.resize_waiting and ui.dirty);
    // Interrupted-write controls must drain first and never acknowledge anything.
    try std.testing.expect(ui.resize_rescue.len != 0 and !ui.drawReady());
    ui.resize_rescue = ""; // Controls-only cleanup cannot publish an ACK.
    // The surviving obligation is ordinary work: no new input, timer or resize is
    // needed to become drawable, and only a complete current-geometry frame ACKs.
    ui.clock_ms += 5000;
    ui.resize(ui.size);
    ui.animate();
    try std.testing.expect(ui.dirty and ui.drawReady() and ui.displayed_permission == null);
    try ui.draw();
    try std.testing.expect(ui.frame_permission == 42 and ui.displayed_permission == null);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(?u64, 42), ui.displayed_permission);
}
test "resize requeues unfinished content but discards animation frames without payload replay" {
    for ([_]bool{ false, true }) |changed| {
        for ([_]usize{ 0, 1 }) |sent| {
            var cancel: p.Cancellation = .{};
            var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
            defer bridge.deinit();
            var ui = fixtureUi(&bridge, &cancel);
            defer ui.deinit();
            ui.busy = true;
            try ui.draw();
            testAcknowledgeFullFrame(&ui);
            ui.clock_ms = 160;
            ui.animate();
            if (changed) {
                const host = bridge.host();
                try host.emit_fn(host.context, .{ .text = "new resize content" }, &cancel);
                var item = bridge.pop().?;
                defer item.deinit();
                try ui.event(item);
            }
            try ui.draw();
            try std.testing.expectEqual(changed, ui.frame_changed);
            ui.frame_offset = sent;
            ui.resize(.{ .columns = 40, .rows = 12 });
            try std.testing.expect(ui.frame.len == 0 and ui.frame_arena == null);
            try std.testing.expect(ui.frame_tail_snapshot == null and ui.tail_snapshot == null);
            try std.testing.expectEqual(!changed, ui.resize_waiting);
            try std.testing.expectEqualStrings(if (sent == 0) "" else "\x18\x1b[0m" ++ terminal_module.sync_end ++ "\x1b[?25h", ui.resize_rescue);
            try std.testing.expect(std.mem.indexOfAny(u8, ui.resize_rescue, "\r\n") == null);
            ui.finishFrame();
            try std.testing.expect(!ui.frame_fresh and ui.tail_snapshot == null);
            ui.resize_rescue = ""; // Controls-only flush is not a display ACK.
            if (!changed) {
                // A pure animation pulse is not resurrected by an advanced clock.
                for (0..20) |_| {
                    ui.clock_ms += 80;
                    ui.resize(.{ .columns = 40, .rows = 12 });
                    ui.animate();
                    try std.testing.expect(!ui.drawReady());
                }
            }
            try std.testing.expectEqual(changed, ui.drawReady());
            if (changed) {
                try ui.draw();
                try std.testing.expect(std.mem.indexOf(u8, ui.frame, "new resize content") != null);
                // A real update establishes a bounded new bottom anchor.
                try std.testing.expect(std.mem.find(u8, ui.frame, "\x1b[999B") == null);
                try std.testing.expect(std.mem.startsWith(u8, ui.frame, terminal_module.sync_begin ++ "\x1b[?25l\r\x1b[12B"));
                testAcknowledgeFullFrame(&ui);
            }
        }
    }
}
test "resize preserves real input updates not yet staged" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try Ui.key(&ui, .{ .text = .{ .value = "pending draft", .pasted = false } });
    ui.resize(.{ .columns = 40, .rows = 24 });
    try std.testing.expect(ui.drawReady() and !ui.resize_waiting);
    try std.testing.expectEqualStrings("pending draft", ui.editor.bytes.items);
}
test "resize invalidates acknowledged approval until fresh input and frame" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.permission = .{ .id = 42, .description = try std.testing.allocator.dupe(u8, "safe resize approval"), .clipped = false };
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(?u64, 42), ui.displayed_permission);
    ui.resize(.{ .columns = 70, .rows = 20 });
    try std.testing.expect(ui.resize_waiting and ui.displayed_permission == null and !ui.dirty);
    try Ui.key(&ui, .enter);
    try std.testing.expect(ui.permission != null and ui.displayed_permission == null and ui.drawReady());
    try ui.draw();
    try std.testing.expect(ui.displayed_permission == null);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(?u64, 42), ui.displayed_permission);
}
test "resize at every sparse frame byte drops stale relative edits and cannot republish ownership" {
    for ([_]bool{ false, true }) |shifted| {
        var length: usize = 1;
        var offset: usize = 0;
        while (offset < length) : (offset += 1) {
            var harness: UiFixture = .{};
            var ui = harness.init(null);
            defer harness.deinit(&ui);
            if (shifted) try seedShiftDraft(&ui) else try ui.appendDraft(.assistant, "owned body");
            try ui.draw();
            testAcknowledgeFullFrame(&ui);
            try ui.appendDraft(.assistant, if (shifted) "stream-row-035 abcdefghijklmnopqrstuvwxyz abcdefghijklmnop\n" else " extended");
            try ui.draw();
            try std.testing.expect(ui.frame_sparse);
            const old_prefix = if (ui.draft) |index| if (ui.records.items[index].flow_prefix) |prefix| prefix.rowCount() else 0 else 0;
            if (shifted) {
                try std.testing.expect(std.mem.find(u8, ui.frame, "\x1b[1M") == null);
                try std.testing.expect(std.mem.find(u8, ui.frame, "\n") != null);
            }
            for (ui.frame) |byte| try std.testing.expect(byte < 128);
            length = ui.frame.len;
            var captured: Io.Writer.Allocating = .init(std.testing.allocator);
            defer captured.deinit();
            try captured.writer.writeAll(ui.frame[0..offset]);
            ui.frame_offset = offset;
            ui.resize(.{ .columns = 40, .rows = 12 });
            try std.testing.expect(!ui.frame_sparse and !ui.frame_fresh);
            try std.testing.expect(ui.tail_snapshot == null);
            try std.testing.expectEqual(@as(usize, 0), ui.frame_offset);
            try std.testing.expect(ui.frame.len == 0 and ui.frame_arena == null);
            try std.testing.expectEqualStrings(if (offset == 0) "" else "\x18\x1b[0m" ++ terminal_module.sync_end ++ "\x1b[?25h", ui.resize_rescue);
            try std.testing.expect(std.mem.indexOfAny(u8, ui.resize_rescue, "\r\n") == null);
            try captured.writer.writeAll(ui.resize_rescue);
            var screen: @import("../tests/regular_screen.zig").Screen = .{};
            // Syntax/escape cancellation only, not a physical resize/reflow oracle.
            try screen.replay(captured.written());
            if (offset != 0) try std.testing.expect(std.mem.endsWith(u8, captured.written(), terminal_module.sync_end ++ "\x1b[?25h"));
            // Even returning to old dimensions does not revive the old ACK/cache.
            ui.resize(.{ .columns = 80, .rows = 24 });
            ui.finishFrame(); // No old-width payload survives to acknowledge.
            try std.testing.expect(ui.tail_snapshot == null);
            try std.testing.expect(ui.displayed_permission == null and ui.displayed_menu.model_epoch == null);
            if (ui.draft) |index| {
                const record = &ui.records.items[index];
                try std.testing.expectEqual(old_prefix, if (record.flow_prefix) |prefix| prefix.rowCount() else 0);
                try std.testing.expect(record.pending_flow_prefix == null);
            }
            try std.testing.expect(ui.abandon_tail);
        }
    }
}
test "tail snapshot construction and resize release all allocations under OOM" {
    try text.initLocale();
    var backing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    for ([_]bool{ false, true }) |native| try std.testing.checkAllAllocationFailures(backing.allocator(), tailAllocationScenario, .{native});
    try std.testing.expectEqual(backing.allocated_bytes, backing.freed_bytes);
}
test "reasoning tail allocation failures release every owned tail and record" {
    try text.initLocale();
    var backing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(backing.allocator(), reasoningTailAllocationScenario, .{});
    try std.testing.expectEqual(backing.allocated_bytes, backing.freed_bytes);
}
test "usage events update the occupancy estimate without a reported usage footer" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    ui.display.seed(.{ .tokens = 0, .limit = 1000000 });
    ui.connection.current_fn = FixtureConnection.reportedCurrent;
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(!screen.visible("Context:"));
    const Case = struct {
        purpose: p.Purpose,
        usage: p.Usage,
        estimate: ?u128,
    };
    const host = bridge.host();
    for ([_]Case{
        .{ .purpose = .normal, .usage = .{ .input_tokens = 12000, .output_tokens = 1000, .cached_input_tokens = 10000, .reasoning_tokens = 300 }, .estimate = 13 },
        .{ .purpose = .summary, .usage = .{ .total_tokens = 1000 }, .estimate = 1 },
        // A partial report is unknown, not zero. Keep the prior estimate.
        .{ .purpose = .normal, .usage = .{ .input_tokens = 12 }, .estimate = 1 },
        .{ .purpose = .normal, .usage = .{ .total_tokens = 0 }, .estimate = null },
    }) |case| {
        try host.emit_fn(host.context, .{ .usage = .{ .purpose = case.purpose, .protocol = .chat, .value = case.usage } }, &cancel);
        var item = bridge.pop().?;
        try ui.event(item);
        item.deinit();
        try replayToolFrame(&ui, &screen);
        try std.testing.expect(!screen.visible("Context:"));
        const prompt = if (case.estimate == 13) "fixture@?   1% > " else "fixture@?   0% > ";
        try std.testing.expect(std.mem.startsWith(u8, &screen.grid[screen.row], prompt));
        try std.testing.expectEqual(case.estimate, shared.state.estimateRatio(ui.display.context.?));
    }
}
test "terminal details publish once in conversation and never own the footer" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    ui.setNotice(.quiet, "Ready");
    var result: r.Terminal = .{ .status = .paused, .detail = error.OutputLimitReached, .model_failure = .output_limit };
    result.setFailureText("incomplete_details.reason: max_output_tokens");
    ui.last_terminal = result;
    ui.setNotice(.quiet, Ui.terminalNotice(result));
    ui.queueTerminalNotice(result);
    try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
    const record = ui.records.items[0];
    try std.testing.expectEqual(NoticeLevel.failure, record.notice_level);
    try std.testing.expect(std.mem.find(u8, record.body.items, "incomplete_details.reason: max_output_tokens") != null);
    try std.testing.expect(std.mem.find(u8, record.body.items, "provider output limit") == null);
    try std.testing.expect(std.mem.find(u8, record.body.items, "limits.max_output_tokens") == null);
    const hint = try ui.hint(arena.allocator(), ui.connection.current());
    try std.testing.expect(std.mem.find(u8, hint, "OutputLimitReached") == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, hint, '\x1b') == null);
}

test "staggered tab resizes keep the queue when only the tool line wraps" {
    try text.initLocale();
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.natural_flow = true;
    ui.busy = true;
    const original = ui.size;
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .columns = 80, .rows = 24 };
    try ui.toolCompleted(null, .{ .kind = .read, .label = "a-long-filename-in-a-long-directory-in-the-current-project.md" }, .{ .text = "" }, false);
    _ = try ui.inbox.enqueue(std.testing.allocator, .follow_up, "short-queue");
    try replayToolFrame(&ui, &screen);
    ui.resize(.{ .columns = 80, .rows = 23 });
    ui.resize(.{ .columns = 56, .rows = 23 });
    ui.resize(original);
    try ui.feedInput("new draft");
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(@as(usize, 1), screen.count("short-queue"));
    try std.testing.expectEqual(@as(usize, 1), screen.count("fixture@"));
    try std.testing.expect(screen.visible("new draft"));
}
