test "remote delivery retains source across batches and unsafe history reset" {
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    for (1..3) |sequence| {
        fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = "pending text" });
        fake.item.?.delivery_epoch = 9;
        fake.item.?.delivery_sequence = @intCast(sequence);
        try ui.pumpRemote();
    }
    const index = ui.draft.?;
    const before = ui.records.items[index].stream.?.windowBytes();
    try std.testing.expect(before != 0);
    try ui.draw();
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    // Visibility contract: a complete fresh frame proves the mutable window it
    // actually displayed, so live delivery is acknowledged without EOF. The
    // Body still owns its source for future syntax.
    try std.testing.expectEqual(@as(usize, 1), fake.ack_count);
    try std.testing.expectEqual(@as(u64, 2), fake.ack_sequence);
    try std.testing.expectEqual(@as(usize, before), ui.records.items[index].stream.?.windowBytes());
    // Accepted-but-undisplayed bytes stay unprovable: a later event that has no
    // frame yet keeps history display reset unsafe and the source retained.
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = " late" });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 3;
    try ui.pumpRemote();
    var baseline = try session_client.ownEvent(std.testing.allocator, 1, .{ .state = .calling_model });
    defer baseline.deinit();
    baseline.history_display_reset = true;
    ui.adoptReplayHistory(&baseline);
    try std.testing.expect(ui.replay_refused);
    try std.testing.expect(ui.records.items[ui.draft.?].stream.?.windowBytes() != 0);
}
test "history reset retains an assistant decoder holding CR or partial UTF8" {
    for ([_][]const u8{ "\r", "\xf0\x9f" }) |fragment| {
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        try ui.appendDraft(.assistant, fragment);
        const index = ui.draft.?;
        const id = ui.records.items[index].id;
        const stream = ui.records.items[index].stream.?;
        const cr = fragment[0] == '\r';
        try std.testing.expectEqual(@as(usize, 0), stream.windowBytes());
        try std.testing.expectEqual(@as(usize, 0), ui.records.items[index].pending_stream_rows);
        try std.testing.expectEqual(ui.delivery_admitted, ui.delivery_acked);
        try std.testing.expectEqual(cr, stream.decoder.held_cr);
        try std.testing.expectEqual(@as(usize, if (cr) 0 else 2), stream.decoder.carry_len);
        var baseline = try session_client.ownEvent(std.testing.allocator, 1, .{ .state = .calling_model });
        defer baseline.deinit();
        baseline.history_display_reset = true;
        ui.adoptReplayHistory(&baseline);
        try std.testing.expect(ui.replay_refused);
        try std.testing.expectEqual(id, ui.records.items[ui.draft.?].id);
        try std.testing.expectEqualStrings("History sync paused. Current display kept.", ui.notice.text);
        try std.testing.expectEqual(cr, stream.decoder.held_cr);
        try std.testing.expectEqual(@as(usize, if (cr) 0 else 2), stream.decoder.carry_len);
        // The retained decoder must still resolve the original source correctly.
        try ui.appendDraft(.assistant, if (cr) "\n" else "\x91\xa9");
        try std.testing.expectEqualStrings(if (cr) "\n" else "\xf0\x9f\x91\xa9", stream.liveSource());
        try std.testing.expect(!stream.decoder.held_cr and stream.decoder.carry_len == 0);
    }
}
test "delivery coverage resolution never claims a cropped or replaced row" {
    const frozen = FrameRecord{ .record_id = 1, .generation = 1, .visible_complete = true, .stream_full_end = 60, .visible_source_end = 60 };
    const shown_tail = FrameRecord{ .record_id = 2, .generation = 1, .tail_line_start = 3, .tail_rows = 2, .stream_full_end = 90, .stream_prefix_end = 40 };
    const cropped_tail = FrameRecord{ .record_id = 3, .generation = 1, .tail_line_start = 0, .tail_rows = 2, .stream_full_end = 70, .stream_prefix_end = 30 };
    const replaced = FrameRecord{ .record_id = 4, .generation = 1, .stream_full_end = 50, .stream_prefix_end = 20 };
    const thinking = FrameRecord{ .record_id = 5, .generation = 1, .reasoning = true };
    var entries = [_]FrameRecord{ frozen, shown_tail, cropped_tail, replaced, thinking };
    resolveDeliveryCoverage(&entries, 0, 1, true);
    // Rows already released into native scrollback are displayed by definition.
    try std.testing.expect(entries[0].visible_complete);
    try std.testing.expectEqual(@as(usize, 60), entries[0].visible_source_end);
    // The whole mutable tail below the visible origin was written.
    try std.testing.expect(entries[1].visible_complete);
    try std.testing.expectEqual(@as(usize, 90), entries[1].visible_source_end);
    // A crop above the record's own rows leaves only the frozen prefix proven.
    try std.testing.expect(!entries[2].visible_complete);
    try std.testing.expectEqual(@as(usize, 30), entries[2].visible_source_end);
    // A modal replaced the body: no tail row of it was painted.
    try std.testing.expect(!entries[3].visible_complete);
    try std.testing.expectEqual(@as(usize, 20), entries[3].visible_source_end);
    try std.testing.expect(entries[4].visible_complete);
    // A deferred thinking window proves nothing until its newest rows are shown.
    var deferred = [_]FrameRecord{thinking};
    resolveDeliveryCoverage(&deferred, 0, 1, false);
    try std.testing.expect(!deferred[0].visible_complete);
    // Borrowed ACKed rows shift the tail; the record still counts as complete.
    var shifted = [_]FrameRecord{shown_tail};
    resolveDeliveryCoverage(&shifted, 2, 4, false);
    try std.testing.expect(shifted[0].visible_complete);
    var unshifted = [_]FrameRecord{shown_tail};
    resolveDeliveryCoverage(&unshifted, 0, 4, false);
    try std.testing.expect(!unshifted[0].visible_complete);
    try std.testing.expectEqual(@as(usize, 40), unshifted[0].visible_source_end);
}
test "inline approval withholds cropped body fences until the body is released" {
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = cropped_approval_body });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 1;
    try ui.pumpRemote();
    ui.permission = .{ .id = 7, .description = try ui.allocator.dupe(u8, "run a command"), .clipped = false, .epoch = 9 };
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expect(!screen.visible("CROP-FIRST"));
    try std.testing.expect(screen.visible("CROP-LAST"));
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
    try std.testing.expectEqual(@as(u64, 0), ui.delivery_proven);
    // Closing the confirmation releases the cropped prefix into scrollback.
    ui.clearPermission();
    try ui.draw();
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    try std.testing.expectEqual(@as(u64, 1), ui.delivery_proven);
    try std.testing.expectEqual(@as(u64, 1), fake.ack_sequence);
}
test "inline approval proves a visible short body only after a complete fresh frame" {
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = "short visible body" });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 1;
    try ui.pumpRemote();
    ui.permission = .{ .id = 7, .description = try ui.allocator.dupe(u8, "run a command"), .clipped = false, .epoch = 9 };
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expect(screen.visible("short visible body"));
    try std.testing.expect(ui.frame.len > 1);
    ui.frame_offset = ui.frame.len - 1;
    ui.finishFrame();
    try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
    try std.testing.expectEqual(@as(u64, 0), ui.delivery_proven);
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    try std.testing.expectEqual(@as(u64, 1), ui.delivery_proven);
    try std.testing.expectEqual(@as(u64, 1), fake.ack_sequence);
}
test "inline approval release repins cropped cached body without reparsing" {
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = "shown" });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 1;
    try ui.pumpRemote();
    try ui.draw();
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    try std.testing.expectEqual(@as(u64, 1), fake.ack_sequence);
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = "\n" ++ cropped_approval_body });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 2;
    try ui.pumpRemote();
    const index = ui.draft.?;
    const body = ui.records.items[index].stream.?;
    ui.permission = .{ .id = 7, .description = try ui.allocator.dupe(u8, "run a command"), .clipped = false, .epoch = 9 };
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expect(!screen.visible("CROP-FIRST"));
    try std.testing.expect(screen.visible("CROP-LAST"));
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    try std.testing.expectEqual(@as(u64, 1), fake.ack_sequence);
    try std.testing.expect(!body.pinned);
    try std.testing.expect(ui.records.items[index].cache != null);
    const renders = body.stats.renders;
    const parsed_bytes = body.stats.window_bytes;
    ui.clearPermission();
    try ui.draw();
    try std.testing.expect(body.pinned);
    try std.testing.expectEqual(renders, body.stats.renders);
    try std.testing.expectEqual(parsed_bytes, body.stats.window_bytes);
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    try std.testing.expectEqual(@as(u64, 2), ui.delivery_proven);
    try std.testing.expectEqual(@as(u64, 2), fake.ack_sequence);
}
test "an append during a pinned frame cannot extend its ACK snapshot" {
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = "one" });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 1;
    try ui.pumpRemote();
    try ui.draw(); // Staged with admission snapshot 1 and a pinned render.
    try std.testing.expect(ui.frame.len != 0);
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = "two" });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 2;
    try ui.pumpRemote();
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    try std.testing.expectEqual(@as(u64, 1), ui.delivery_proven);
    try std.testing.expectEqual(@as(u64, 1), fake.ack_sequence);
    try std.testing.expectEqual(@as(u64, 2), ui.delivery_admitted);
    // The next complete frame renders and proves the appended bytes.
    try ui.draw();
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    try std.testing.expectEqual(@as(u64, 2), fake.ack_sequence);
}
test "a held CR blocks only its own fence while earlier rows progress" {
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .user_committed = .{ .id = 1, .text = "hello" } });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 1;
    try ui.pumpRemote();
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = "abc\r" });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 2;
    try ui.pumpRemote();
    try ui.draw();
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    // The committed user row is fully shown even though the body still holds a
    // pending CR byte that no row can represent yet.
    try std.testing.expectEqual(@as(u64, 1), ui.delivery_proven);
    try std.testing.expectEqual(@as(u64, 1), fake.ack_sequence);
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = "\ndef" });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 3;
    try ui.pumpRemote();
    try ui.draw();
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    try std.testing.expectEqual(@as(u64, 3), ui.delivery_proven);
    try std.testing.expectEqual(@as(u64, 3), fake.ack_sequence);
}
test "metadata is selectively acknowledged while a data fence stays unmet" {
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = "abc\r" });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 1;
    try ui.pumpRemote();
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .state = .calling_model });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 2;
    try ui.pumpRemote();
    try ui.draw();
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    // The applied owner state is displayed, so it is acknowledged selectively...
    try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
    try std.testing.expectEqual(@as(usize, 1), fake.ack_range_count);
    try std.testing.expectEqual(@as(u64, 2), fake.ack_ranges[0].first);
    try std.testing.expectEqual(@as(u64, 2), fake.ack_ranges[0].last);
    // ...while the cumulative watermarks stop at the unprovable text event.
    try std.testing.expectEqual(@as(u64, 0), ui.delivery_proven);
    try std.testing.expectEqual(@as(u64, 0), ui.delivery_acked);
    try std.testing.expect(!ui.delivery_fences.items[0].proven);
    try std.testing.expect(ui.delivery_fences.items[0].record_id != 0);
}
test "metadata past a held CR hole is selectively acknowledged until the LF arrives" {
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    // The seed ends in a CR: no row can represent that byte yet.
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = "seed\r" });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 1;
    try ui.pumpRemote();
    try ui.draw();
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    try std.testing.expectEqual(@as(u64, 0), ui.delivery_proven);
    try std.testing.expectEqual(@as(u64, 0), ui.delivery_acked);
    try std.testing.expectEqual(@as(usize, 0), fake.ack_range_count);
    // A modal frame never showed the body, so it cannot claim that source.
    ui.permission = .{ .id = 7, .description = try ui.allocator.dupe(u8, "run a command"), .clipped = false, .epoch = 9 };
    try ui.draw();
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    try std.testing.expectEqual(@as(usize, 0), fake.ack_range_count);
    try std.testing.expectEqual(@as(u64, 0), ui.delivery_acked);
    ui.clearPermission();
    // >1024 ordered metadata deltas behind that hole.
    var sequence: u64 = 2;
    var chunk: usize = 0;
    while (sequence <= 1100) : (sequence += 1) {
        fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .state = .calling_model });
        fake.item.?.delivery_epoch = 9;
        fake.item.?.delivery_sequence = sequence;
        try ui.pumpRemote();
        chunk += 1;
        if (chunk == 1) {
            // Metadata must never inherit the body's unchanged CR target.
            for (ui.delivery_fences.items[1..]) |fence| {
                try std.testing.expectEqual(@as(u64, 0), fence.record_id);
                try std.testing.expectEqual(@as(usize, 0), fence.target);
            }
        }
        if (chunk == 200) {
            chunk = 0;
            try ui.draw();
            ui.frame_offset = ui.frame.len;
            ui.finishFrame();
        }
    }
    try ui.draw();
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    // The ring never needs to hold metadata that the UI already displayed.
    try std.testing.expect(fake.ack_range_count != 0);
    for (fake.ack_ranges[0..fake.ack_range_count]) |range| {
        try std.testing.expect(range.first >= 2);
        try std.testing.expect(range.last <= 1100);
    }
    // The held-CR hole stays retained and is never claimed by a watermark.
    try std.testing.expectEqual(@as(u64, 0), ui.delivery_proven);
    try std.testing.expectEqual(@as(u64, 0), ui.delivery_acked);
    try std.testing.expect(ui.delivery_fences.items.len >= 2);
    try std.testing.expect(!ui.delivery_fences.items[0].proven);
    try std.testing.expect(ui.delivery_fences.items[0].record_id != 0);
    try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
    // The LF resolves the byte; only now may the prefix cover everything.
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = "\n" });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 1101;
    try ui.pumpRemote();
    try ui.draw();
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    try std.testing.expectEqual(@as(u64, 1101), ui.delivery_proven);
    try std.testing.expectEqual(@as(u64, 1101), ui.delivery_acked);
    try std.testing.expectEqual(@as(u64, 1101), fake.ack_sequence);
    try std.testing.expectEqual(@as(usize, 0), ui.delivery_fences.items.len);
}
test "a failed selective range keeps its exact interval for retry" {
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = "seed\r" });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 1;
    try ui.pumpRemote();
    var sequence: u64 = 2;
    while (sequence <= 4) : (sequence += 1) {
        fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .state = .calling_model });
        fake.item.?.delivery_epoch = 9;
        fake.item.?.delivery_sequence = sequence;
        try ui.pumpRemote();
    }
    fake.ack_range_failure = true;
    try ui.draw();
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    try std.testing.expectEqual(@as(usize, 0), fake.ack_range_count);
    for (ui.delivery_fences.items) |fence| try std.testing.expect(!fence.enqueued);
    try std.testing.expectEqual(@as(u64, 0), ui.delivery_acked);
    // Retrying re-sends exactly the same proven interval, never a wider claim.
    fake.ack_range_failure = false;
    ui.retryDeliveryAck();
    try std.testing.expectEqual(@as(usize, 1), fake.ack_range_count);
    try std.testing.expectEqual(@as(u64, 2), fake.ack_ranges[0].first);
    try std.testing.expectEqual(@as(u64, 4), fake.ack_ranges[0].last);
    try std.testing.expectEqual(@as(u64, 0), ui.delivery_acked);
    try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
}
test "sparse event sequences are acknowledged as exact ranges, never bridged" {
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = "seed\r" });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 1;
    try ui.pumpRemote();
    for ([_]u64{ 2, 5, 9 }) |sequence| {
        fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .state = .calling_model });
        fake.item.?.delivery_epoch = 9;
        fake.item.?.delivery_sequence = sequence;
        try ui.pumpRemote();
    }
    try ui.draw();
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    try std.testing.expectEqual(@as(usize, 3), fake.ack_range_count);
    try std.testing.expectEqual(@as(u64, 2), fake.ack_ranges[0].first);
    try std.testing.expectEqual(@as(u64, 2), fake.ack_ranges[0].last);
    try std.testing.expectEqual(@as(u64, 5), fake.ack_ranges[1].first);
    try std.testing.expectEqual(@as(u64, 5), fake.ack_ranges[1].last);
    try std.testing.expectEqual(@as(u64, 9), fake.ack_ranges[2].first);
    try std.testing.expectEqual(@as(u64, 9), fake.ack_ranges[2].last);
    // A high later sequence never advances the contiguous cursors over the hole.
    try std.testing.expectEqual(@as(u64, 0), ui.delivery_proven);
    try std.testing.expectEqual(@as(u64, 0), ui.delivery_acked);
}
test "a stalled selective ACK keeps cancel input live" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .busy = true, .control_epoch = 1 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = "seed\r" });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 1;
    try ui.pumpRemote();
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .state = .calling_model });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 2;
    try ui.pumpRemote();
    fake.ack_range_failure = true;
    try ui.draw();
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    try std.testing.expectEqual(@as(u64, 0), ui.delivery_acked);
    try Ui.key(&ui, .cancel);
    try std.testing.expect(ui.stop_open);
}
test "a missing range channel never closes a hole with a cumulative claim" {
    var fake = FakeRemote{};
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var vtable = FakeRemote.vtable;
    vtable.acknowledge_range_fn = null;
    var ui = remoteUi(&fake, &bridge, &cancel);
    ui.connection.session_client = .{ .context = &fake, .vtable = &vtable };
    defer ui.deinit();
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = "seed\r" });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 1;
    try ui.pumpRemote();
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .state = .calling_model });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 2;
    try ui.pumpRemote();
    try ui.draw();
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    try std.testing.expect(ui.delivery_range_unsupported);
    try std.testing.expect(std.mem.find(u8, ui.notice.text, "Cannot confirm delivery of updates") != null);
    try std.testing.expectEqual(@as(usize, 0), fake.ack_range_count);
    try std.testing.expectEqual(@as(u64, 0), ui.delivery_proven);
    try std.testing.expectEqual(@as(u64, 0), ui.delivery_acked);
    try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
    try std.testing.expect(!ui.delivery_fences.items[0].proven);
}
test "a coalesced raw span is acknowledged as its full interval, not its last sequence" {
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    // Primary body ends in a held CR: seq1 cannot be shown yet.
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = "seed\r" });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 1;
    try ui.pumpRemote();
    // One coalesced reasoning payload standing for raw events 2..1024, which the
    // existing UX hides because prose already started.
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .reasoning = "hidden reasoning tail" });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_first_sequence = 2;
    fake.item.?.delivery_sequence = 1024;
    try ui.pumpRemote();
    try std.testing.expectEqual(@as(usize, 2), ui.delivery_fences.items.len);
    try std.testing.expectEqual(@as(u64, 2), ui.delivery_fences.items[1].first);
    try std.testing.expectEqual(@as(u64, 1024), ui.delivery_fences.items[1].sequence);
    try ui.draw();
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    // The whole coalesced interval is claimed; the singleton 1024 would strand
    // raw sequences 2..1023 in the server ring.
    try std.testing.expectEqual(@as(usize, 1), fake.ack_range_count);
    try std.testing.expectEqual(@as(u64, 2), fake.ack_ranges[0].first);
    try std.testing.expectEqual(@as(u64, 1024), fake.ack_ranges[0].last);
    // The CR hole still owns the contiguous cursors.
    try std.testing.expectEqual(@as(u64, 0), ui.delivery_proven);
    try std.testing.expectEqual(@as(u64, 0), ui.delivery_acked);
    try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
    try std.testing.expect(!ui.delivery_fences.items[0].proven);
    // The later LF releases the hole and the whole prefix together.
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = "\n" });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_first_sequence = 1025;
    fake.item.?.delivery_sequence = 1025;
    try ui.pumpRemote();
    try ui.draw();
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    try std.testing.expectEqual(@as(u64, 1025), ui.delivery_proven);
    try std.testing.expectEqual(@as(u64, 1025), ui.delivery_acked);
    try std.testing.expectEqual(@as(u64, 1025), fake.ack_sequence);
    try std.testing.expectEqual(@as(usize, 0), ui.delivery_fences.items.len);
}
