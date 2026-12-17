test "large history restore retains all records and identities" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var messages: [100]p.Message = undefined;
    var blocks: [100]p.Block = undefined;
    var labels: [100][32]u8 = undefined;
    for (&messages, 0..) |*message, i| {
        blocks[i] = .{ .text = try std.fmt.bufPrint(&labels[i], "restored-{d:0>3}", .{i}) };
        message.* = .{ .role = .user, .blocks = blocks[i .. i + 1] };
    }
    try replayMessages(&ui, std.testing.allocator, &messages);
    try std.testing.expectEqual(@as(usize, 100), ui.records.items.len);
    for (ui.records.items, 0..) |record, i| {
        try std.testing.expectEqual(Kind.user, record.kind);
        try std.testing.expectEqualStrings(blocks[i].text, record.body.items);
        try std.testing.expectEqual(i, ui.record_index.get(record.id).?);
    }
}
test "restore mixed long multi-block assistants retains all bytes" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    const chunk = try std.testing.allocator.alloc(u8, 64 * 1024);
    defer std.testing.allocator.free(chunk);
    @memset(chunk, 'x');
    const blocks = [_]p.Block{ .{ .text = chunk }, .{ .text = chunk } };
    var messages: [24]p.Message = undefined;
    var short_blocks: [24]p.Block = undefined;
    var labels: [24][32]u8 = undefined;
    for (&messages, 0..) |*message, i| {
        if (i % 2 == 0) {
            message.* = .{ .role = .assistant, .blocks = &blocks };
        } else {
            short_blocks[i] = .{ .text = try std.fmt.bufPrint(&labels[i], "short-{d:0>3}", .{i}) };
            message.* = .{ .role = .user, .blocks = short_blocks[i .. i + 1] };
        }
    }
    try replayMessages(&ui, std.testing.allocator, &messages);
    var bytes: usize = 0;
    var assistants: usize = 0;
    for (ui.records.items) |record| {
        bytes += record.body.items.len;
        if (record.kind == .assistant) assistants += 1;
    }
    try std.testing.expect(bytes > 1024 * 1024);
    try std.testing.expectEqual(messages.len, ui.records.items.len);
    try std.testing.expectEqual(@as(usize, 12), assistants);
    try std.testing.expectEqual(Kind.user, ui.records.items[ui.records.items.len - 1].kind);
    try std.testing.expectEqualStrings("short-023", ui.records.items[ui.records.items.len - 1].body.items);
}
test "normal admission never evicts unprinted records" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    const first = try ui.add(.user, "oldest-pending");
    const first_id = ui.records.items[first].id;
    for (1..100) |_| _ = try ui.add(.user, "pending");
    _ = try ui.add(.user, "overflow");
    try std.testing.expectEqual(@as(usize, 101), ui.records.items.len);
    try std.testing.expect(!ui.displayBackpressured());
    try std.testing.expectEqual(first_id, ui.records.items[0].id);
    try std.testing.expectEqualStrings("oldest-pending", ui.records.items[0].body.items);
    try std.testing.expectEqualStrings("pending", ui.records.items[63].body.items);
    for (ui.records.items) |record| try std.testing.expect(!record.output);
}
test "real frame ignores a record removed before ack" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    const first = try ui.add(.user, "old pending");
    try ui.draw();
    const id = ui.records.items[first].id;
    ui.removeRecord(first);
    const second = try ui.add(.user, "new pending");
    try std.testing.expect(ui.records.items[second].id != id);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expect(!ui.records.items[second].output);
}
test "frame descriptor keeps its checkpoint across stream append" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.size = .{ .columns = 80, .rows = 7 };
    const index = try ui.add(.assistant, "one\n\ntwo\n\nthree\n\nfour\n\nfive\n\nsix\n\nseven\n\n");
    ui.draft = index;
    try ui.draw();
    try std.testing.expectEqual(@as(usize, 1), ui.frame_records.len);
    const checkpoint = ui.frame_records[0].stream_rows;
    try std.testing.expect(checkpoint != 0);
    const generation = ui.frame_records[0].generation;
    try ui.records.items[index].append(std.testing.allocator, "later\n");
    try std.testing.expectEqual(checkpoint, ui.frame_records[0].stream_rows);
    try std.testing.expectEqual(generation, ui.records.items[index].stream_generation);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(checkpoint, ui.records.items[index].stream_written);
    try std.testing.expect(!ui.records.items[index].output);
}
test "frame descriptors ignore removed and replaced records" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    const index = try ui.add(.assistant, "first");
    const id = ui.records.items[index].id;
    var entries = [_]FrameRecord{.{ .record_id = id, .generation = ui.records.items[index].stream_generation, .output_candidate = true }};
    try ui.records.items[index].resetStream();
    ui.frame_records = &entries;
    ui.frame = "x";
    ui.frame_fresh = true;
    testAcknowledgeFullFrame(&ui);
    try std.testing.expect(!ui.records.items[index].output);
    ui.removeRecord(index);
    try std.testing.expect(ui.record_index.get(id) == null);
    entries[0] = .{ .record_id = id, .generation = 0, .output_candidate = true };
    ui.frame_records = &entries;
    ui.frame = "x";
    testAcknowledgeFullFrame(&ui);
}
test "resize ABA discards frame checkpoint and fresh draw can commit" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.size = .{ .columns = 80, .rows = 24 };
    const index = try ui.add(.user, "resize pending");
    try ui.draw();
    ui.resize(.{ .columns = 70, .rows = 24 });
    ui.resize(.{ .columns = 80, .rows = 24 });
    try std.testing.expect(!ui.records.items[index].output);
    try std.testing.expectEqual(@as(usize, 0), ui.frame_records.len);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try std.testing.expect(ui.records.items[index].output);
}
test "frame abort keeps unacknowledged record" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    const index = try ui.add(.assistant, "first");
    var entries = [_]FrameRecord{.{ .record_id = ui.records.items[index].id, .generation = ui.records.items[index].stream_generation, .output_candidate = true }};
    ui.frame_records = &entries;
    ui.discardResizedFrame();
    try std.testing.expect(!ui.records.items[index].output);
    try std.testing.expect(ui.records.items[index].stream != null);
}
test "acknowledged and frame-owned records survive subsequent admissions" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    const index = try ui.add(.user, "pending");
    const id = ui.records.items[index].id;
    ui.records.items[index].output = true;
    ui.records.items[index].pending_output = true;
    ui.records.items[index].pending_flow_change = true;
    for (0..70) |_| _ = try ui.add(.user, "later");
    try std.testing.expectEqual(id, ui.records.items[0].id);
    try std.testing.expect(ui.records.items[0].pending_output);
    try std.testing.expect(ui.records.items[0].pending_flow_change);
    try std.testing.expectEqual(@as(usize, 0), ui.record_index.get(id).?);
}
test "idle Enter waits for pending transcript output before releasing prompt rows" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    var record = Record{ .kind = .user };
    try record.append(std.testing.allocator, "pending-output");
    try ui.record_index.ensureUnusedCapacity(std.testing.allocator, 1);
    try ui.records.append(std.testing.allocator, record);
    try ui.registerRecord(ui.records.items.len - 1);
    try Ui.key(&ui, .enter);
    try ui.draw();
    try std.testing.expectEqual(@as(u16, 0), ui.frame_idle_breaks);
    try std.testing.expect(ui.records.items[0].pending_output);
    testAcknowledgeFullFrame(&ui);
    try ui.draw();
    try std.testing.expectEqual(@as(u16, 1), ui.frame_idle_breaks);
    testAcknowledgeFullFrame(&ui);
}
test "idle Enter display barrier also precedes a rapid compact command" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r/compact\r", .{ .context = &ui, .emit_fn = Ui.key });
    try std.testing.expect(ui.deferred_submit != null);
    try std.testing.expectEqualStrings("/compact", ui.deferred_submit.?.editor.bytes.items);
    try ui.draw();
    try std.testing.expectEqual(@as(u16, 1), ui.frame_idle_breaks);
    try ui.flushDeferredSubmit();
    try std.testing.expect(ui.deferred_submit != null);
    testAcknowledgeFullFrame(&ui);
    try ui.flushDeferredSubmit();
    try std.testing.expect(ui.deferred_submit == null and ui.future == null);
    try std.testing.expectEqualStrings("Use /login to sign in to the selected provider.", ui.notice.text);
}
test "idle Enter acknowledged prompts survive a command popup without duplication" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try replayToolFrame(&ui, &screen);
    for (0..3) |_| try Ui.key(&ui, .enter);
    try replayToolFrame(&ui, &screen);
    const old_history = screen.history_len;
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("/", sink);
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(ui.menu_history.?.borrowed.len != 0);
    try Ui.key(&ui, .escape);
    try Ui.key(&ui, .clear);
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(old_history, screen.history_len);
    try std.testing.expectEqual(@as(usize, 4), screen.count("fixture@?  --% > "));
    // Releasing this restored bottom-anchored tail keeps every prompt once.
    try Ui.key(&ui, .enter);
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(old_history + 1, screen.history_len);
    try std.testing.expectEqual(@as(usize, 5), screen.count("fixture@?  --% > "));
    try ui.parser.feed("/", sink);
    try replayToolFrame(&ui, &screen);
    try Ui.key(&ui, .escape);
    try Ui.key(&ui, .clear);
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(@as(usize, 5), screen.count("fixture@?  --% > "));
}
test "idle Enter manual LF borrows exactly two prompts without preceding content" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.natural_flow = true;
    ui.size.rows = 7;
    ui.connection.current_fn = FixtureConnection.configuredCurrent;
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .rows = 7, .row = 6 };
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try replayToolFrame(&ui, &screen);
    try ui.parser.feed("\r\r\r", sink);
    try replayToolFrame(&ui, &screen);
    const grid = screen.grid;
    const history = screen.history_len;
    const col = screen.col;
    try std.testing.expectEqual(@as(usize, 4), screen.count("fixture@?  --% > "));
    try ui.parser.feed(" \n", sink);
    try ui.draw();
    try std.testing.expectEqual(@as(usize, 2), ui.frame_borrow_rows);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(usize, 2), screen.count("fixture@?  --% > "));
    try std.testing.expectEqual(history, screen.history_len);
    try std.testing.expectEqual(@as(usize, 6), screen.row);
    try std.testing.expectEqual(@as(usize, 0), screen.col);
    try ui.parser.feed("\x15", sink);
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqualDeep(grid, screen.grid);
    try std.testing.expectEqual(history, screen.history_len);
    try std.testing.expectEqual(@as(usize, 6), screen.row);
    try std.testing.expectEqual(col, screen.col);
}
test "idle Enter keeps a newly published diagnostic visible across redraws" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try replayToolFrame(&ui, &screen);
    try Ui.key(&ui, .enter);
    ui.setNotice(.warning, "new-safety-diagnostic");
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
    try std.testing.expectEqual(NoticeLevel.warning, ui.records.items[0].notice_level);
    for (0..3) |_| {
        try replayToolFrame(&ui, &screen);
        try std.testing.expect(screen.visible("new-safety-diagnostic"));
    }
    try std.testing.expect(!ui.compact_composer);
}
test "idle notice survives acknowledgement of an already staged prompt frame" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try seedPriorBottom(&screen);
    try replayToolFrame(&ui, &screen);
    const history_before = screen.history_len;
    try Ui.key(&ui, .enter);
    try ui.draw(); // The old one-line idle frame has not been acknowledged.
    try std.testing.expectEqual(@as(u16, 1), ui.frame_idle_breaks);
    try std.testing.expectEqual(@as(usize, 1), ui.frame_height);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, ui.frame[0..ui.frame_idle_prefix_end], "\n"));
    try ui.appendNotice(.warning, "staged-idle-diagnostic");
    try std.testing.expect(ui.idle_notice_barrier);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(history_before + 1, screen.history_len);
    try std.testing.expectEqual(@as(u16, 0), ui.idle_breaks);
    try std.testing.expect(!ui.compact_composer);
    for (0..2) |_| {
        try ui.draw();
        try std.testing.expectEqual(@as(u16, 0), ui.frame_idle_breaks);
        try screen.replay(ui.frame);
        testAcknowledgeFullFrame(&ui);
        try std.testing.expect(!ui.compact_composer);
        try std.testing.expect(screen.visible("staged-idle-diagnostic"));
        try std.testing.expectEqual(@as(usize, 1), screen.count("staged-idle-diagnostic"));
        try std.testing.expectEqual(@as(usize, 2), screen.count("fixture@?  --% > "));
    }
}
test "idle Enter resize at every frame byte never replays or drops CRLF" {
    var frame_length: usize = 1;
    var offset: usize = 0;
    while (offset < frame_length) : (offset += 1) {
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        try ui.draw();
        testAcknowledgeFullFrame(&ui);
        try Ui.key(&ui, .enter);
        try Ui.key(&ui, .enter);
        try ui.draw();
        frame_length = ui.frame.len;
        const prefix_end = ui.frame_idle_prefix_end;
        const sent = std.mem.count(u8, ui.frame[0..@min(offset, prefix_end)], "\n");
        ui.frame_offset = offset;
        ui.resize(.{ .columns = 40, .rows = 24 });
        const remaining: u16 = @intCast(2 - sent);
        try std.testing.expectEqual(remaining, ui.idle_breaks);
        try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, ui.resize_rescue, "\n"));
        const rescue = ui.resize_rescue;
        ui.resize(.{ .columns = 16, .rows = 24 });
        try std.testing.expectEqualStrings(rescue, ui.resize_rescue);
        try std.testing.expect(ui.frame.len == 0 and ui.frame_offset == 0 and !ui.frame_fresh);
        ui.finishFrame(); // Discarded old frames cannot consume pending requests.
        try std.testing.expectEqual(remaining, ui.idle_breaks);
        try std.testing.expect(ui.tail_snapshot == null);
        ui.resize_rescue = ""; // Simulate the controls-only cleanup being written.
        try ui.draw();
        try std.testing.expectEqual(@as(u16, 0), ui.frame_idle_breaks);
        testAcknowledgeFullFrame(&ui); // Establish a fresh-width composer first.
        try ui.draw();
        try std.testing.expectEqual(remaining, ui.frame_idle_breaks);
        testAcknowledgeFullFrame(&ui);
        try std.testing.expectEqual(@as(u16, 0), ui.idle_breaks);
    }
}
test "idle Enter captured before resize waits until a supported composer is acknowledged" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try Ui.key(&ui, .enter);
    ui.resize(.{ .columns = 1, .rows = 24 });
    for (0..2) |_| {
        try ui.draw();
        try std.testing.expectEqual(@as(u16, 0), ui.frame_idle_breaks);
        testAcknowledgeFullFrame(&ui);
        try std.testing.expectEqual(@as(u16, 1), ui.idle_breaks);
    }
    ui.resize(.{ .columns = 80, .rows = 24 });
    try ui.draw();
    try std.testing.expectEqual(@as(u16, 0), ui.frame_idle_breaks);
    testAcknowledgeFullFrame(&ui);
    try ui.draw();
    try std.testing.expectEqual(@as(u16, 1), ui.frame_idle_breaks);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(u16, 0), ui.idle_breaks);
}
test "idle Enter waits quietly after partial frame shrinks below supported size" {
    for ([_]terminal_module.Size{ .{ .columns = 8, .rows = 24 }, .{ .columns = 80, .rows = 6 }, .{ .columns = 8, .rows = 6 } }) |small| {
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        try ui.draw();
        ui.dirty = false;
        testAcknowledgeFullFrame(&ui);
        try Ui.key(&ui, .enter);
        try Ui.key(&ui, .enter);
        try ui.draw();
        ui.dirty = false;
        ui.frame_offset = 1; // No accepted LF has reached the terminal yet.
        ui.resize(small);
        ui.resize_rescue = ""; // Simulate controls-only cleanup being written.
        try std.testing.expect(ui.drawReady());
        try ui.draw();
        ui.dirty = false;
        try std.testing.expectEqual(@as(u16, 0), ui.frame_idle_breaks);
        testAcknowledgeFullFrame(&ui);
        for (0..4) |_| {
            ui.clock_ms += 80;
            ui.animate();
            try std.testing.expect(!ui.drawReady());
            try std.testing.expectEqual(@as(u16, 2), ui.idle_breaks);
        }
        ui.resize(.{ .columns = 80, .rows = 24 });
        try std.testing.expect(ui.drawReady());
        try ui.draw();
        ui.dirty = false;
        try std.testing.expectEqual(@as(u16, 0), ui.frame_idle_breaks);
        testAcknowledgeFullFrame(&ui); // The new supported composer is now fully ACKed.
        try std.testing.expect(ui.drawReady());
        try ui.draw();
        ui.dirty = false;
        try std.testing.expectEqual(@as(u16, 2), ui.frame_idle_breaks);
        testAcknowledgeFullFrame(&ui);
        try std.testing.expectEqual(@as(u16, 0), ui.idle_breaks);
        try ui.draw();
        ui.dirty = false;
        testAcknowledgeFullFrame(&ui);
        try std.testing.expect(!ui.drawReady());
    }
}
test "idle Enter staging OOM keeps request draft and acknowledged ownership" {
    // Optional arena resize/remap can change allocation counts after an injected
    // failure. As in tailAllocationScenario, deny backing growth deterministically
    // while still exercising every required fresh allocation and leak check.
    var backing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(backing.allocator(), idleEnterAllocationScenario, .{});
    try std.testing.expectEqual(backing.allocated_bytes, backing.freed_bytes);
}
test "complete bridge source preserves actual runtime truncation provenance" {
    const a = std.testing.allocator;
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(a, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    ui.job.kind = .command;
    const stdout = try a.alloc(u8, bridge_module.item_budget + 4096);
    defer a.free(stdout);
    @memset(stdout, 'x');
    const result = try std.fmt.allocPrint(a, "{{\"stdout\":\"{s}\",\"stderr\":\"UNAVAILABLE_BRIDGE_TAIL\",\"exit_code\":7}}", .{stdout});
    defer a.free(result);
    const host = bridge.host();
    try host.emit_fn(host.context, .{ .tool_result = .{ .id = 1, .name = "bash", .result = .{ .text = result, .is_error = true, .truncated = true }, .local = true } }, &cancel);
    var item = bridge.pop() orelse return error.MissingToolUiEvent;
    defer item.deinit();
    try std.testing.expect(!item.display_truncated);
    try std.testing.expect(item.event.tool_result.result.truncated);
    try std.testing.expectEqualStrings(result, item.event.tool_result.result.text);
    try ui.event(item);
    try std.testing.expectEqual(@as(usize, 3), ui.records.items.len);
    try std.testing.expect(ui.records.items[0].command_row);
    try std.testing.expect(std.mem.startsWith(u8, ui.records.items[1].body.items, stdout));
    try std.testing.expect(!ui.records.items[1].clipped); // Below the formatter's independent cap.
    try std.testing.expectEqual(Kind.notice, ui.records.items[2].kind);
    try std.testing.expect(std.mem.indexOf(u8, ui.records.items[2].body.items, "output truncated") != null);
    try std.testing.expect(std.mem.indexOf(u8, ui.records.items[1].body.items, "UNAVAILABLE_BRIDGE_TAIL") != null);
    try std.testing.expect(std.mem.endsWith(u8, result, "\"exit_code\":7}"));
    try ui.draw();
    try std.testing.expect(std.mem.indexOf(u8, ui.frame, "Command output truncated") != null);
    try std.testing.expect(std.mem.indexOf(u8, ui.records.items[1].body.items, "Command exited with status 7") != null);
}
test "local command captured truncation is not display clipping" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    try ui.localCommandOutput("{\"stdout\":\"hello\",\"stderr\":\"\",\"exit_code\":0,\"truncated\":true}", false);
    try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
    const record = &ui.records.items[0];
    try std.testing.expect(!record.clipped);
    try std.testing.expect(std.mem.indexOf(u8, record.body.items, "[output truncated]") != null);
    try record.layout(std.testing.allocator, 80);
    for (record.lines) |line| try std.testing.expect(std.mem.indexOf(u8, line, "[display clipped") == null);
}
test "local command outer truncation remains visible with incomplete JSON" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    try ui.localCommandOutput("{\"stdout\":\"partial", true);
    try std.testing.expectEqual(@as(usize, 2), ui.records.items.len);
    try std.testing.expectEqualStrings("{\"stdout\":\"partial", ui.records.items[0].body.items);
    try std.testing.expectEqual(Kind.notice, ui.records.items[1].kind);
    try std.testing.expect(std.mem.indexOf(u8, ui.records.items[1].body.items, "output truncated") != null);
    try std.testing.expect(ui.future == null);
}
test "local command live streams are visible literal and normal tools stay captions" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    ui.job.kind = .command;
    const host = bridge.host();
    try host.emit_fn(host.context, .{ .assistant_committed = &.{
        .{ .tool_call = .{ .id = "local_command_1", .name = "bash", .arguments = "{\"command\":\"exit 7\"}" } },
    } }, &cancel);
    try host.emit_fn(host.context, .{ .tool_result = .{ .id = 1, .name = "bash", .local = true, .result = .{ .text = "{\"stdout\":\"**literal**\\n\\u001b[2J\",\"stderr\":\"visible-error\",\"exit_code\":7}", .is_error = true } } }, &cancel);
    while (bridge.pop()) |value| {
        var item = value;
        defer item.deinit();
        try ui.event(item);
    }
    try std.testing.expectEqual(@as(usize, 2), ui.records.items.len);
    try std.testing.expect(ui.records.items[0].command_row);
    try std.testing.expect(!ui.records.items[1].command_row and ui.records.items[1].kind == .tool);
    try ui.draw();
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try screen.replay(ui.frame);
    for ([_][]const u8{ "**literal**", "visible-error", "Command exited with status 7" }) |label| try std.testing.expectEqual(@as(usize, 1), screen.count(label));
    for ([_][]const u8{ "stdout:", "stderr:", "exit:", "output encoding:" }) |label| try std.testing.expectEqual(@as(usize, 0), screen.count(label));
    try std.testing.expect(std.mem.indexOf(u8, ui.frame, "Program-generated") == null);
    try std.testing.expect(std.mem.indexOf(u8, ui.frame, "\x1b[2J") == null);
    try ui.records.items[1].layout(std.testing.allocator, 5);
    for (ui.records.items[1].lines) |line| {
        var offset: usize = 0;
        var columns: usize = 0;
        while (offset < line.len) {
            const cluster = text.nextStyledCluster(line, offset, columns);
            columns += cluster.width;
            offset = cluster.end;
        }
        try std.testing.expect(columns <= 5);
    }
    // A stale task snapshot cannot grant raw-output display to another event.
    try host.emit_fn(host.context, .{ .tool_result = .{ .id = 2, .name = "bash", .result = .{ .text = "normal-hidden-output" } } }, &cancel);
    while (bridge.pop()) |value| {
        var item = value;
        defer item.deinit();
        try ui.event(item);
    }
    try std.testing.expectEqual(@as(usize, 3), ui.records.items.len);
    try std.testing.expect(ui.records.items[2].command_row);
    try std.testing.expect(std.mem.indexOf(u8, ui.records.items[2].body.items, "normal-hidden-output") == null);
}
