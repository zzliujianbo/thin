test "an unexplained generation replacement is never acknowledged, even later" {
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = "abcdef" });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 1;
    try ui.pumpRemote();
    try ui.draw();
    const index = ui.draft.?;
    // Nobody asked for this replacement: an ABA/generation mismatch is not
    // authority to ACK, neither through the stale frame nor any later one.
    try ui.records.items[index].resetStream();
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    try std.testing.expectEqual(@as(u64, 0), ui.delivery_proven);
    try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
    for (0..3) |_| {
        try ui.draw();
        ui.frame_offset = ui.frame.len;
        ui.finishFrame();
    }
    try std.testing.expectEqual(@as(u64, 0), ui.delivery_proven);
    try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
    // The fence kept its own generation; no inference rewrote it.
    try std.testing.expect(ui.delivery_fences.items[0].generation != ui.records.items[index].stream_generation);
    // Only an explicit canonical replacement retargets the same sequences to the
    // replacement's own display obligation, and only a fresh frame proves it.
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .assistant_committed = &.{.{ .text = "abcdef" }} });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 2;
    try ui.pumpRemote();
    try ui.draw();
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    try std.testing.expectEqual(@as(u64, 2), fake.ack_sequence);
}
test "256 CR-terminated events prove every earlier sequence while the last CR waits" {
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    var sequence: u64 = 1;
    while (sequence <= delivery_fence_capacity) : (sequence += 1) {
        const chunk = [2]u8{ 'a' + @as(u8, @intCast(sequence % 26)), '\r' };
        fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = &chunk });
        fake.item.?.delivery_epoch = 9;
        fake.item.?.delivery_sequence = sequence;
        try ui.pumpRemote();
    }
    // Every event keeps its own ordered fence: the last target cannot swallow
    // the earlier ones, so the queue is exactly the bound.
    try std.testing.expectEqual(@as(usize, delivery_fence_capacity), ui.delivery_fences.items.len);
    try ui.draw();
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    // All shown prefixes are proven; only the pending CR byte (no row can
    // represent it yet) keeps the newest sequence outstanding.
    try std.testing.expectEqual(@as(u64, delivery_fence_capacity - 1), ui.delivery_proven);
    try std.testing.expectEqual(@as(u64, delivery_fence_capacity - 1), fake.ack_sequence);
    try std.testing.expectEqual(@as(usize, 1), ui.delivery_fences.items.len);
    // The resolving chunk settles the last sequence too.
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = "\n" });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = delivery_fence_capacity + 1;
    try ui.pumpRemote();
    try ui.draw();
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    try std.testing.expectEqual(@as(u64, delivery_fence_capacity + 1), ui.delivery_proven);
    try std.testing.expectEqual(@as(u64, delivery_fence_capacity + 1), fake.ack_sequence);
}
fn pumpStageEvent(ui: *Ui, fake: *FakeRemote, sequence: u64, event_: r.Event) !void {
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, event_);
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = sequence;
    try ui.pumpRemote();
}

test "rolling tool stage never acknowledges cropped failures or a partial frame" {
    const t = std.testing;
    const Screen = @import("../tests/regular_screen.zig").Screen;
    const Check = struct {
        fn page(screen: *const Screen, ids: []const u8) !void {
            var seen: usize = 0;
            var details: usize = 0;
            var next: ?usize = null;
            for (screen.grid[0..screen.rows], 0..) |line, row| {
                if (std.mem.find(u8, &line, " ~ bash ") == null) continue;
                try t.expect(seen < ids.len);
                const id = ids[seen];
                var buf: [16]u8 = undefined;
                const header = try std.fmt.bufPrint(&buf, "#{d:0>2} ~ bash ", .{id});
                try t.expect(std.mem.startsWith(u8, &line, header));
                if (next) |expected| try t.expectEqual(expected, row);
                next = row + 1;
                switch (id) {
                    6, 9, 12, 15 => {
                        try t.expect(row + 1 < screen.rows);
                        try t.expectEqualStrings("  ~ timed out", std.mem.trimEnd(u8, &screen.grid[row + 1], " "));
                        details += 1;
                        next = row + 2;
                    },
                    else => {},
                }
                seen += 1;
            }
            try t.expectEqual(ids.len, seen);
            try t.expectEqual(ids.len, screen.count(" ~ bash "));
            try t.expectEqual(details, screen.count("timed out"));
        }
    };
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.size = .{ .rows = 7, .columns = 32 };
    // Mixed one- and two-row failures: all twelve logical calls fit after
    // resize, but a partial call cannot prove its result on seven rows.
    for (1..16) |seq| try pumpStageEvent(&ui, &fake, seq, .{ .tool_result = .{
        .id = seq,
        .name = "bash",
        .result = .{ .text = if (seq >= 4 and seq % 3 == 0) "{\"timed_out\":true}" else "", .is_error = seq >= 4 },
    } });
    var screen: Screen = .{ .rows = 7, .columns = 32 };
    try ui.draw();
    try screen.replay(ui.frame);
    try Check.page(&screen, &.{ 15, 1, 2, 3 });
    ui.frame_offset = ui.frame.len - 1;
    ui.finishFrame();
    try t.expectEqual(@as(usize, 0), fake.ack_count);
    try t.expectEqual(@as(usize, 0), fake.ack_range_count);
    testAcknowledgeFullFrame(&ui);
    try t.expect(fake.ack_sequence < 4);
    for (fake.ack_ranges[0..fake.ack_range_count]) |range| try t.expect(range.last < 4 or range.first > 4);
    ui.resize(.{ .rows = 24, .columns = 32 });
    // Resize relinquishes the old footprint. Check the actual fresh frame on
    // its own geometry; Screen does not reflow and count() includes scrollback.
    screen = .{ .rows = 24, .columns = 32 };
    try replayToolFrame(&ui, &screen);
    try Check.page(&screen, &.{ 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 1, 2, 3 });
    try t.expectEqual(@as(u64, 15), fake.ack_sequence);
}

test "rolling tool stage drains full delivery backlog on a fixed short screen in native order" {
    const t = std.testing;
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .busy = true, .control_epoch = 1 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.size = .{ .rows = 7, .columns = 48 };
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .rows = 7, .columns = 48 };
    _ = try ui.editor.insert("my unsent draft");
    const count = delivery_fence_capacity + 48;
    var items: [count + 1]session_client.Item = undefined;
    var initialized: usize = 0;
    defer for (items[fake.buffered_index..initialized]) |*item| item.deinit();
    for (&items, 1..) |*item, seq| {
        var buf: [16]u8 = undefined;
        item.* = try session_client.ownEvent(t.allocator, 1, if (seq <= count) .{ .tool_result = .{
            .id = seq,
            .name = try std.fmt.bufPrint(&buf, "row{d:0>3}", .{seq}),
            .result = .{ .text = "{}", .is_error = seq != 1 and seq != 5 and seq != 12 },
        } } else .{ .finished = .{ .status = .success } });
        initialized += 1;
        item.delivery_epoch = 9;
        item.delivery_sequence = seq;
    }
    fake.buffered_items = &items;
    for (0..6) |_| try ui.pumpDisplay();
    try t.expectEqual(delivery_fence_capacity, fake.buffered_index);
    try t.expect(ui.displayBackpressured());

    ui.permission = .{ .id = 42, .description = try t.allocator.dupe(u8, "confirm command"), .clipped = false };
    try replayToolFrame(&ui, &screen);
    try t.expect(ui.permission != null and !ui.frame_spilled_stage);
    try t.expectEqual(delivery_fence_capacity, ui.stageCount());
    try t.expect(!ui.records.items[0].output);
    ui.clearPermission();
    try ui.pumpDisplay(); // refill any capacity the permission frame actually proved
    try t.expect(ui.displayBackpressured());
    const blocked = fake.buffered_index;
    const ack = fake.ack_sequence;
    const ranges = fake.ack_range_count;
    try ui.draw();
    try t.expect(ui.frame_spilled_stage);
    try screen.replay(ui.frame);
    ui.frame_offset = ui.frame.len - 1;
    ui.finishFrame();
    try ui.pumpDisplay();
    try t.expectEqual(blocked, fake.buffered_index);
    try t.expectEqual(ack, fake.ack_sequence);
    try t.expectEqual(ranges, fake.ack_range_count);
    try t.expect(!ui.records.items[0].output);
    testAcknowledgeFullFrame(&ui);
    try t.expect(ui.records.items[0].output and fake.ack_sequence >= 7);
    for (0..64) |_| {
        try ui.pumpDisplay();
        try replayToolFrame(&ui, &screen);
        if (fake.ack_sequence == items.len) break;
    }
    try t.expectEqual(items.len, fake.buffered_index);
    try t.expectEqual(items.len, fake.ack_sequence);
    try t.expect(ui.last_terminal != null and ui.last_terminal.?.status == .success);
    try t.expect(!ui.delivery_fault and ui.stageCount() == 0);
    try t.expectEqualStrings("my unsent draft", ui.editor.bytes.items);
    try t.expect(screen.visible("my unsent draft"));
    try replayToolFrame(&ui, &screen);
    var expected: usize = 1;
    for ([_][]const [160]u8{ screen.history[0..screen.history_len], screen.grid[0..screen.rows] }) |rows| {
        for (rows) |line| {
            const start = std.mem.find(u8, &line, "row") orelse continue;
            var buf: [16]u8 = undefined;
            try t.expect(std.mem.startsWith(u8, line[start..], try std.fmt.bufPrint(&buf, "row{d:0>3}", .{expected})));
            expected += 1;
        }
    }
    try t.expectEqual(count + 1, expected);
    for (ui.records.items) |record| if (record.failure_reason != null) {
        try t.expect(record.output and record.cache == null);
    };
}

test "remote rollover waits for the displaced result's specific replacement through terminal seal" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .busy = true, .control_epoch = 1 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    for ([_][]const u8{ "first", "second", "third", "replacement-four", "replacement-five", "replacement-six" }, 1..) |name, seq| {
        try pumpStageEvent(&ui, &fake, seq, .{ .tool_result = .{ .id = seq, .name = name, .result = .{ .text = "{}" } } });
    }
    try pumpStageEvent(&ui, &fake, 7, .{ .tool_started = .{ .id = 7, .name = "still-running" } });
    try std.testing.expectEqual(ui.stage_ids[0], ui.delivery_fences.items[0].record_id);
    try std.testing.expectEqual(ui.stage_ids[0], ui.delivery_fences.items[3].record_id);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expect(!screen.visible("replacement-four") and screen.visible("replacement-five") and screen.visible("replacement-six"));
    ui.frame_offset = ui.frame.len - 1;
    ui.finishFrame();
    try std.testing.expectEqual(@as(usize, 0), fake.ack_range_count);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(u64, 0), fake.ack_sequence);
    try std.testing.expectEqual(@as(usize, 2), fake.ack_range_count);
    try std.testing.expectEqual(@as(u64, 2), fake.ack_ranges[0].first);
    try std.testing.expectEqual(@as(u64, 3), fake.ack_ranges[0].last);
    try std.testing.expectEqual(@as(u64, 5), fake.ack_ranges[1].first);
    try std.testing.expectEqual(@as(u64, 7), fake.ack_ranges[1].last);
    fake.snapshot.busy = false;
    try pumpStageEvent(&ui, &fake, 8, .{ .finished = .{ .status = .canceled } });
    try ui.pumpDisplay(); // actual Bridge terminal handoff + seal
    try std.testing.expectEqual(@as(usize, 0), ui.stageCount());
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expect(screen.visible("replacement-four"));
    try std.testing.expect(screen.visible("! still-running"));
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(u64, 8), fake.ack_sequence);
}

test "reattach baseline can roll into retained live results without claiming replay as delivery" {
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    // watch baseline (no delivery sequences), then ordered live positions
    // strictly after its cutoff. No drawing between the two pages.
    for (1..4) |id| {
        fake.item = try session_client.ownEvent(ui.allocator, 1, .{ .tool_result = .{ .id = id, .name = "baseline", .result = .{ .text = "{}" } } });
        fake.item.?.history_replay = true;
        fake.item.?.history_display_reset = id == 1;
        fake.item.?.history_reset = id == 1;
        try ui.pumpRemote();
    }
    try std.testing.expectEqual(@as(usize, 0), ui.delivery_fences.items.len);
    for (4..8) |id| try pumpStageEvent(&ui, &fake, id, .{ .tool_result = .{ .id = id, .name = "live-result", .result = .{ .text = "{}" } } });
    try std.testing.expectEqual(ui.stage_ids[2], ui.delivery_fences.items[0].record_id);
    try pumpStageEvent(&ui, &fake, 8, .{ .assistant_committed = &.{.{ .text = "after tools" }} });
    try std.testing.expectEqual(@as(usize, 0), ui.stageCount());
    try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(u64, 8), fake.ack_sequence);
}

test "stage result needs a visible fresh frame even when sparse diff keeps identical physical rows" {
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    for (1..4) |seq| try pumpStageEvent(&ui, &fake, seq, .{ .tool_result = .{ .id = seq, .name = "identical-row", .result = .{ .text = "{}" } } });
    // The settings popup uses the short body viewport. The frame displays
    // its UI and can prove metadata, but none of the stage rows fit.
    ui.size.rows = 7;
    ui.settings_open = true;
    try ui.draw();
    try std.testing.expect(ui.frame_delivery_shown);
    try std.testing.expect(std.mem.find(u8, ui.frame, "identical-row") == null);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(u64, 0), fake.ack_sequence);
    ui.settings_open = false;
    ui.resize(.{ .rows = 24, .columns = 80 });
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(@as(u64, 3), fake.ack_sequence);
    try pumpStageEvent(&ui, &fake, 4, .{ .tool_result = .{ .id = 4, .name = "identical-row", .result = .{ .text = "{}" } } });
    try ui.draw();
    try std.testing.expect(ui.frame_sparse);
    // The same caption now has a distinct call number, so this rollover repaints.
    try std.testing.expect(std.mem.find(u8, ui.frame, "#04") != null);
    try screen.replay(ui.frame);
    try std.testing.expect(screen.visible("identical-row"));
    try std.testing.expectEqual(@as(u64, 3), fake.ack_sequence);
    ui.frame_fresh = false;
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(u64, 3), fake.ack_sequence);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(u64, 4), fake.ack_sequence);

    // Admit the next receipt after its pixels were staged. That first ACK is
    // too early; the next fresh frame covers it without rewriting those pixels.
    try ui.applyEvent(.{ .tool_result = .{ .id = 5, .name = "identical-row", .result = .{ .text = "{}" } } }, false, true);
    try ui.draw();
    ui.admitDelivery(9, 5);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(u64, 4), fake.ack_sequence);
    try ui.draw();
    try std.testing.expect(ui.frame_sparse);
    try std.testing.expect(std.mem.find(u8, ui.frame, "identical-row") == null);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(u64, 5), fake.ack_sequence);
}

test "provisional table scoring is per body position and width, never an ACK" {
    try text.initLocale();
    const a = std.testing.allocator;
    var record: Record = .{ .kind = .assistant };
    defer record.deinit(a);
    const header = "|A|B\n|---|---\n";
    try record.append(a, header ++ "|中mix|1\n");
    const body = record.stream.?;
    for ([_][]const u8{ "", "|sec", "ond", "long|2\n", "|z|third", "wide" }, 0..) |chunk, i| {
        // The second sample may grow the preview; its incomplete successor
        // must not rescore the first sample or authorize source retirement.
        try record.append(a, chunk);
        try record.layout(a, if (i < 2) 40 else 32);
        try std.testing.expectEqual(@as(usize, if (i < 2) 1 else 2), body.table_plan_cache.scores);
        try std.testing.expectEqual(@as(?usize, 0), body.waiting_table);
        try std.testing.expectEqual(@as(usize, 0), body.visibleSourceEnd());
        try std.testing.expectEqual(@as(usize, 0), try body.commit(body.visibleRows().len));
    }
    try record.append(a, "\n\n");
    try record.layout(a, 32);
    try std.testing.expectEqual(@as(usize, 2), body.table_plan_cache.scores);
    try std.testing.expectEqualSlices(u16, &.{ 10, 9 }, body.rows[0].checkpoint.layout.widths[0..2]);
    try std.testing.expectEqual(@as(usize, 7), try body.commit(7));

    // A canonical replacement starts again at absolute offset zero, with the
    // same width, but its first sample must not inherit the old plan.
    try record.resetStream();
    record.body.clearRetainingCapacity();
    try record.append(a, header ++ "|x|replacement\n\n" ++ header ++ "|nexttable|y\n\n");
    try record.layout(a, 32);
    const fresh = record.stream.?;
    try std.testing.expectEqual(@as(usize, 2), fresh.table_plan_cache.scores);
    try std.testing.expectEqualSlices(u16, &.{ 4, 11 }, fresh.rows[0].checkpoint.layout.widths[0..2]);
    try std.testing.expectEqualSlices(u16, &.{ 9, 4 }, fresh.rows[4].checkpoint.layout.widths[0..2]);
}

test "table lookahead drains confirmed aligned rows and undecided literal text under delivery pressure" {
    // Exercise an undecided header, a short table and a full-width table.
    for ([_]usize{ 0, 1, 3 }) |sample_count| {
        const full_width = sample_count == 3;
        var fake = FakeRemote{};
        defer if (fake.item) |*item| item.deinit();
        var harness: UiFixture = .{};
        var ui = harness.init(&fake);
        defer harness.deinit(&ui);
        if (full_width) ui.size = .{ .columns = 20, .rows = 8 };
        var screen = @import("../tests/regular_screen.zig").Screen{ .columns = ui.size.columns, .rows = ui.size.rows };
        const header = "|HEAD|NUM|\n|---|---|\n";
        var expected: [253]u8 = undefined;
        for (1..257) |seq| {
            const byte: u8 = if (seq % 2 == 0) '&' else '^';
            const chunk: []const u8 = switch (seq) {
                1 => switch (sample_count) {
                    0 => header,
                    1 => header ++ "|old|1|\n|",
                    else => header ++ "|old|1|\n|two|2|\n|end|1234567890123|\n|",
                },
                2 => if (sample_count > 0) "{**L**" else "|{**L**",
                256 => "}|Z|\r", // The held CR is not display proof.
                else => blk: {
                    expected[seq - 3] = byte;
                    break :blk &.{byte};
                },
            };
            fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = chunk });
            fake.item.?.delivery_epoch = 9;
            fake.item.?.delivery_sequence = seq;
            try ui.pumpDisplay();
            try std.testing.expect(fake.item == null);
            if (seq == 255) {
                try replayToolFrame(&ui, &screen);
                try std.testing.expectEqual(@as(u64, 0), fake.ack_sequence);
            }
        }
        try std.testing.expectEqual(delivery_fence_capacity, ui.unenqueuedFenceCount());
        fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = "\n**AFTER**\n" });
        fake.item.?.delivery_epoch = 9;
        fake.item.?.delivery_sequence = 257;
        try ui.draw();
        ui.frame_offset = ui.frame.len - 1;
        ui.finishFrame(); // No publication from an incomplete fallback frame.
        try ui.pumpDisplay();
        try std.testing.expect(fake.item != null);
        try std.testing.expectEqual(@as(u64, 0), fake.ack_sequence);
        try screen.replay(ui.frame);
        testAcknowledgeFullFrame(&ui);
        for (0..8) |_| {
            if (fake.ack_sequence != 0) break;
            try replayToolFrame(&ui, &screen);
        }
        try std.testing.expect(fake.ack_sequence > 0 and fake.ack_sequence < 256);
        try ui.pumpDisplay();
        try std.testing.expect(fake.item == null);
        for (0..12) |_| {
            try replayToolFrame(&ui, &screen);
            if (fake.ack_sequence == 257) break;
        }
        try std.testing.expectEqual(@as(u64, 257), fake.ack_sequence);
        try std.testing.expectEqual(@as(usize, 0), ui.unenqueuedFenceCount());
        try std.testing.expect(!ui.delivery_fault);
        try std.testing.expectEqual(@intFromBool(sample_count == 0), screen.count("|HEAD|NUM|"));
        try std.testing.expectEqual(@intFromBool(sample_count != 0), screen.count("HEAD | NUM"));
        try std.testing.expectEqual(@as(usize, 1), screen.count("{**L**"));
        try std.testing.expectEqual(@as(usize, 1), screen.count("}"));
        try std.testing.expectEqual(@as(usize, 1), screen.count("AFTER"));
        try std.testing.expectEqual(@as(usize, 0), screen.count("**AFTER**"));
        var seen: std.ArrayList(u8) = .empty;
        defer seen.deinit(std.testing.allocator);
        for ([_][]const [160]u8{ screen.history[0..screen.history_len], screen.grid[0..screen.rows] }) |rows| {
            for (rows) |row| for (row) |c| {
                if (c == '&' or c == '^') try seen.append(std.testing.allocator, c);
            };
        }
        try std.testing.expectEqualStrings(&expected, seen.items);
    }
}
