test "an exactly empty payload inherits no held-CR source target" {
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    // Primary body ends in a held CR: seq1 owns a source target no frame can
    // display yet.
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = "seed\r" });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 1;
    try ui.pumpRemote();
    const draft_id = ui.records.items[ui.draft.?].id;
    const held = ui.records.items[ui.draft.?].stream.?.acceptedSourceEnd();
    try std.testing.expect(held != 0);
    // One coalesced EMPTY text payload standing for raw events 2..1024. It
    // appends no source, so it must NOT be pointed at the draft's held-CR end:
    // that target can never be shown and would strand the whole interval in the
    // server ring until the finite fence queue blocks the resolving LF.
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = "" });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_first_sequence = 2;
    fake.item.?.delivery_sequence = 1024;
    try ui.pumpRemote();
    try std.testing.expectEqual(@as(usize, 2), ui.delivery_fences.items.len);
    const empty = ui.delivery_fences.items[1];
    try std.testing.expectEqual(@as(u64, 2), empty.first);
    try std.testing.expectEqual(@as(u64, 1024), empty.sequence);
    // Metadata fence: no record, no source, no reasoning ownership.
    try std.testing.expectEqual(@as(u64, 0), empty.record_id);
    try std.testing.expectEqual(@as(u64, 0), empty.generation);
    try std.testing.expectEqual(@as(usize, 0), empty.target);
    try std.testing.expect(!empty.reasoning);
    // The empty span added nothing to the body it did not own.
    try std.testing.expectEqual(draft_id, ui.records.items[ui.draft.?].id);
    try std.testing.expectEqual(held, ui.records.items[ui.draft.?].stream.?.acceptedSourceEnd());
    try ui.draw();
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    // Its OWN fresh frame proves the whole coalesced interval exactly, while the
    // CR hole still holds the contiguous cursors: no prefix release.
    try std.testing.expectEqual(@as(usize, 1), fake.ack_range_count);
    try std.testing.expectEqual(@as(u64, 2), fake.ack_ranges[0].first);
    try std.testing.expectEqual(@as(u64, 1024), fake.ack_ranges[0].last);
    try std.testing.expectEqual(@as(u64, 0), ui.delivery_proven);
    try std.testing.expectEqual(@as(u64, 0), ui.delivery_acked);
    try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
    try std.testing.expect(!ui.delivery_fences.items[0].proven);
    // A NON-EMPTY LF after that held CR does not move the accepted end at all
    // (the held CR byte becomes the real newline), yet it renders a newline and
    // keeps a real source obligation. "Accepted end unchanged" is therefore not
    // a rule for metadata fences; only the exact empty payload is.
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = "\n" });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_first_sequence = 1025;
    fake.item.?.delivery_sequence = 1025;
    try ui.pumpRemote();
    const lf = ui.delivery_fences.items[ui.delivery_fences.items.len - 1];
    try std.testing.expectEqual(@as(u64, 1025), lf.sequence);
    try std.testing.expectEqual(draft_id, lf.record_id);
    try std.testing.expect(lf.target != 0);
    try std.testing.expect(!lf.reasoning);
    try std.testing.expectEqual(held, ui.records.items[ui.draft.?].stream.?.acceptedSourceEnd());
    try ui.draw();
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    // The resolving newline is displayed, so hole and interval settle together.
    try std.testing.expectEqual(@as(u64, 1025), ui.delivery_proven);
    try std.testing.expectEqual(@as(u64, 1025), ui.delivery_acked);
    try std.testing.expectEqual(@as(u64, 1025), fake.ack_sequence);
    try std.testing.expectEqual(@as(usize, 0), ui.delivery_fences.items.len);
}
test "an exactly empty reasoning payload keeps UX ownership without a new source" {
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    // Thinking only: no prose has started, so the thinking window is the frame.
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .reasoning = "think\r" });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 1;
    try ui.pumpRemote();
    const reasoning_index = ui.reasoning.?;
    const reasoning_id = ui.records.items[reasoning_index].id;
    // Thinking rows are owned by the bounded plain Tail, never by an active
    // assistant Body: the fixture must read the real owner, not a null stream.
    try std.testing.expect(ui.records.items[reasoning_index].stream == null);
    const reasoning_tail_ptr = ui.records.items[reasoning_index].tail;
    try std.testing.expect(reasoning_tail_ptr != null);
    const reasoning_tail = reasoning_tail_ptr.?;
    const held = reasoning_tail.writer.pos;
    const held_source_base = reasoning_tail.source_base;
    const held_source_len = reasoning_tail.source.items.len;
    const held_carry_len = reasoning_tail.carry_len;
    const held_cr = reasoning_tail.held_cr;
    // An empty coalesced reasoning span: it keeps the explicit thinking UX
    // ownership but requires no new source bytes.
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .reasoning = "" });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_first_sequence = 2;
    fake.item.?.delivery_sequence = 3;
    try ui.pumpRemote();
    const empty = ui.delivery_fences.items[ui.delivery_fences.items.len - 1];
    try std.testing.expectEqual(@as(u64, 2), empty.first);
    try std.testing.expectEqual(@as(u64, 3), empty.sequence);
    try std.testing.expect(empty.reasoning);
    try std.testing.expectEqual(reasoning_id, empty.record_id);
    try std.testing.expectEqual(@as(usize, 0), empty.target);
    try std.testing.expect(ui.records.items[reasoning_index].stream == null);
    try std.testing.expect(ui.records.items[reasoning_index].tail == reasoning_tail);
    try std.testing.expectEqual(held, reasoning_tail.writer.pos);
    try std.testing.expectEqual(held_source_base, reasoning_tail.source_base);
    try std.testing.expectEqual(held_source_len, reasoning_tail.source.items.len);
    try std.testing.expectEqual(held_carry_len, reasoning_tail.carry_len);
    try std.testing.expectEqual(held_cr, reasoning_tail.held_cr);
    try ui.draw();
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    // A fresh frame that draws the newest thinking rows proves both sequences;
    // nothing waits for source bytes that were never appended.
    try std.testing.expectEqual(@as(usize, 0), fake.ack_range_count);
    try std.testing.expectEqual(@as(usize, 1), fake.ack_count);
    try std.testing.expectEqual(@as(u64, 3), fake.ack_sequence);
    try std.testing.expectEqual(@as(usize, 0), ui.delivery_fences.items.len);
}
test "incremental reasoning fences retain their owner and frame admission boundary" {
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    for ([_][]const u8{ "first", " second" }, 1..) |chunk, seq| {
        fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .reasoning = chunk });
        fake.item.?.delivery_epoch = 9;
        fake.item.?.delivery_sequence = @intCast(seq);
        try ui.pumpRemote();
    }
    const index = ui.reasoning.?;
    const generation = ui.records.items[index].stream_generation;
    try std.testing.expectEqual(generation, ui.delivery_fences.items[0].generation);
    try std.testing.expectEqual(generation, ui.delivery_fences.items[1].generation);
    try ui.draw();
    // A partial frame is not an ACK; a later admission cannot inherit this frame.
    ui.frame_offset = ui.frame.len - 1;
    try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .reasoning = " third" });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 3;
    try ui.pumpRemote();
    try std.testing.expectEqual(generation, ui.records.items[index].stream_generation);
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    try std.testing.expectEqual(@as(u64, 2), fake.ack_sequence);
    try ui.draw();
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    try std.testing.expectEqual(@as(u64, 3), fake.ack_sequence);
}
test "reasoning stale geometry and reset ABA never acknowledge old fences" {
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    for ([_][]const u8{ "first", " second" }, 1..) |chunk, seq| {
        fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .reasoning = chunk });
        fake.item.?.delivery_epoch = 9;
        fake.item.?.delivery_sequence = @intCast(seq);
        try ui.pumpRemote();
    }
    const index = ui.reasoning.?;
    const generation = ui.records.items[index].stream_generation;
    try std.testing.expectEqual(generation, ui.delivery_fences.items[0].generation);
    try std.testing.expectEqual(generation, ui.delivery_fences.items[1].generation);
    try ui.draw();
    // A resize discards the frame even when geometry subsequently returns.
    ui.resize(.{ .columns = 79, .rows = 24 });
    ui.resize(.{ .columns = 80, .rows = 24 });
    try std.testing.expectEqual(@as(usize, 0), ui.frame.len);
    try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
    try ui.draw();
    try ui.records.items[index].resetStream();
    try std.testing.expect(ui.records.items[index].stream_generation != generation);
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
    try ui.draw();
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    try std.testing.expectEqual(@as(u64, 0), ui.delivery_proven);
    try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
    try std.testing.expectEqual(generation, ui.delivery_fences.items[0].generation);
}
test "canonical stream commit long finalized paragraph delivery waits for every native prefix" {
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.size = .{ .columns = 187, .rows = 39 };
    const source = try testLongCanonicalSource(std.testing.allocator, false);
    defer std.testing.allocator.free(source);
    const rendered = try markdown.render(std.testing.allocator, source, .{ .columns = 186, .max_lines = 8192 });
    defer markdown.release(std.testing.allocator, rendered);
    try std.testing.expect(!rendered.truncated);
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .assistant_committed = &.{.{ .text = source }} });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 1;
    try ui.pumpRemote();
    const index = ui.records.items.len - 1;
    const record = &ui.records.items[index];
    const body = record.stream.?;
    try std.testing.expectEqual(@as(usize, 1), ui.delivery_fences.items.len);
    const fence = ui.delivery_fences.items[0];
    try std.testing.expectEqual(record.id, fence.record_id);
    try std.testing.expectEqual(record.stream_generation, fence.generation);
    try std.testing.expectEqual(source.len, fence.target);
    var drawn: usize = 0;
    var frames: usize = 0;
    while (!record.output and frames < 100) : (frames += 1) {
        try ui.draw();
        try testNativePrefix(&ui, rendered.lines, &drawn);
        try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
        const complete = ui.frame_records[0].visible_complete;
        ui.frame_offset = ui.frame.len;
        ui.finishFrame();
        if (!complete) {
            try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
            try std.testing.expect(body.windowBytes() != 0);
            try std.testing.expect(!record.output);
        }
    }
    try std.testing.expect(frames > 1 and frames < 100);
    try std.testing.expectEqual(rendered.lines.len, drawn);
    try std.testing.expect(body.isDrained() and record.output);
    try std.testing.expectEqual(source.len, body.base);
    try std.testing.expectEqual(@as(usize, 1), fake.ack_count);
    try std.testing.expectEqual(@as(u64, 9), fake.ack_epoch);
    try std.testing.expectEqual(@as(u64, 1), fake.ack_sequence);
    try ui.draw();
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    try std.testing.expectEqual(@as(usize, 1), fake.ack_count);
}
test "canonical stream commit finalized render limit stays in mutable tail" {
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.size = .{ .columns = 187, .rows = 39 };
    const source = "W0001 abc中文 **bold** xyz";
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .assistant_committed = &.{.{ .text = source }} });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 1;
    try ui.pumpRemote();
    const index = ui.records.items.len - 1;
    const body = ui.records.items[index].stream.?;
    body.max_rows = 0; // A real MarkdownRenderLimit, not a quantum yield.
    try ui.draw();
    try std.testing.expect(body.limit != .none);
    try std.testing.expectEqual(@as(usize, 0), body.visibleRows().len);
    try std.testing.expectEqual(@as(usize, 0), ui.frame_records[0].stream_rows);
    try std.testing.expect(!ui.frame_records[0].visible_complete);
    try std.testing.expect(std.mem.indexOf(u8, ui.frame[ui.frame_clear_end..], "[Display render limit; model history unchanged]") != null);
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    try std.testing.expectEqual(@as(usize, 0), body.base);
    try std.testing.expectEqualStrings(source, body.liveSource());
    try std.testing.expect(!ui.records.items[index].output);
    try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
    try std.testing.expect(!std.mem.eql(u8, ui.notice.text, "Display commit incomplete; output retained"));
}
test "canonical stream commit empty heading EOF metadata requires a complete fresh unobscured frame" {
    for (0..4) |scenario| {
        var fake = FakeRemote{};
        var harness: UiFixture = .{};
        var ui = harness.init(&fake);
        defer harness.deinit(&ui);
        fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = "# " });
        fake.item.?.delivery_epoch = 9;
        fake.item.?.delivery_sequence = 1;
        try ui.pumpRemote();
        const index = ui.draft.?;
        const body = ui.records.items[index].stream.?;
        try body.finish(); // Known EOF, while retaining the draft's flow ownership.
        if (scenario == 2) ui.permission = .{ .id = 7, .description = try ui.allocator.dupe(u8, "approval"), .clipped = false, .epoch = 9 };
        try ui.draw();
        try std.testing.expectEqual(@as(usize, 0), ui.records.items[index].lines.len);
        try std.testing.expectEqual(@as(usize, 1), ui.frame_records.len);
        try std.testing.expectEqual(scenario != 2, ui.frame_records[0].metadata_staged);
        try std.testing.expectEqual(@as(usize, 0), ui.frame_records[0].stream_rows);
        try std.testing.expect(body.hasMetadataProgress());
        try std.testing.expect(!body.isDrained());
        const capacity = body.arena.queryCapacity();
        try std.testing.expect(capacity > 0 and body.pinned);
        body.releaseDrainedRender();
        try std.testing.expectEqual(capacity, body.arena.queryCapacity());
        try std.testing.expectEqual(@as(usize, 0), body.base);
        try std.testing.expectEqual(@as(usize, 2), body.windowBytes());
        try std.testing.expectEqualStrings("# ", body.liveSource());
        try std.testing.expectEqual(@as(usize, 0), ui.records.items[index].delivery_visible);
        try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
        try std.testing.expect(ui.frame.len > 1);
        if (scenario == 0) {
            ui.frame_offset = ui.frame.len - 1;
            ui.finishFrame();
            try std.testing.expectEqual(capacity, body.arena.queryCapacity());
            try std.testing.expect(body.hasMetadataProgress());
            try std.testing.expect(!body.isDrained());
            try std.testing.expectEqual(@as(usize, 0), body.base);
            try std.testing.expectEqual(@as(usize, 2), body.windowBytes());
            try std.testing.expectEqualStrings("# ", body.liveSource());
            try std.testing.expectEqual(@as(usize, 0), ui.records.items[index].delivery_visible);
            try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
        } else if (scenario == 1) {
            ui.frame_fresh = false;
        } else if (scenario == 3) {
            ui.resize(.{ .columns = 79, .rows = 24 });
            ui.resize(.{ .columns = 80, .rows = 24 });
            try std.testing.expectEqual(@as(usize, 0), ui.frame.len);
        }
        if (scenario != 3) {
            ui.frame_offset = ui.frame.len;
            ui.finishFrame();
        }
        if (scenario != 0) {
            try std.testing.expectEqual(capacity, body.arena.queryCapacity());
            try std.testing.expect(!body.hasMetadataProgress());
            try std.testing.expectEqual(@as(usize, 0), body.base);
            try std.testing.expect(!body.isDrained());
            try std.testing.expectEqual(@as(usize, 2), body.windowBytes());
            try std.testing.expectEqualStrings("# ", body.liveSource());
            try std.testing.expectEqual(@as(usize, 0), ui.records.items[index].delivery_visible);
            try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
            if (scenario == 2) ui.clearPermission();
            if (scenario == 3) ui.requestDraw();
            try ui.draw();
            try std.testing.expect(body.hasMetadataProgress());
            try std.testing.expectEqual(@as(usize, 0), ui.records.items[index].lines.len);
            try std.testing.expect(ui.frame_records[0].metadata_staged);
            ui.frame_offset = ui.frame.len;
            ui.finishFrame();
        }
        try std.testing.expect(!body.hasMetadataProgress());
        try std.testing.expect(body.isDrained());
        try std.testing.expectEqual(@as(usize, 2), body.base);
        try std.testing.expectEqual(@as(usize, 0), body.windowBytes());
        try std.testing.expectEqualStrings("", body.liveSource());
        try std.testing.expectEqual(@as(usize, 2), ui.records.items[index].delivery_visible);
        try std.testing.expectEqual(@as(usize, 0), body.arena.queryCapacity());
        try std.testing.expectEqual(@as(usize, 0), ui.records.items[index].lines.len);
        try std.testing.expect(ui.records.items[index].cache == null);
        try std.testing.expectEqual(@as(usize, 1), fake.ack_count);
        try std.testing.expectEqual(@as(u64, 1), fake.ack_sequence);
    }
}
test "literal reference definition requires a complete fresh unobscured frame" {
    for (0..3) |scenario| {
        var fake = FakeRemote{};
        var harness: UiFixture = .{};
        var ui = harness.init(&fake);
        defer harness.deinit(&ui);
        const definition = "[r]: https://example.org/one\n\n";
        const payload = if (scenario == 2) definition ++ cropped_approval_body else definition;
        fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = payload });
        fake.item.?.delivery_epoch = 9;
        fake.item.?.delivery_sequence = 1;
        try ui.pumpRemote();
        const index = ui.draft.?;
        const body = ui.records.items[index].stream.?;
        if (scenario == 2) ui.permission = .{ .id = 7, .description = try ui.allocator.dupe(u8, "approval"), .clipped = false, .epoch = 9 };
        try ui.draw();
        if (scenario != 2) {
            try std.testing.expect(std.mem.indexOf(u8, ui.frame, "[r]: https://example.org/one") != null);
        } else {
            var screen: @import("../tests/regular_screen.zig").Screen = .{};
            try screen.replay(ui.frame);
            try std.testing.expect(!screen.visible("[r]: https://example.org/one"));
            try std.testing.expect(screen.visible("CROP-LAST"));
        }
        try std.testing.expectEqual(@as(usize, 0), body.base);
        try std.testing.expectEqual(@as(usize, 0), ui.records.items[index].delivery_visible);
        if (scenario == 0) {
            try std.testing.expect(ui.frame.len > 1);
            ui.frame_offset = ui.frame.len - 1;
            ui.finishFrame();
            try std.testing.expectEqual(@as(usize, 0), body.base);
            try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
        } else if (scenario == 1) ui.frame_fresh = false;
        ui.frame_offset = ui.frame.len;
        ui.finishFrame();
        if (scenario != 0) {
            try std.testing.expectEqual(@as(usize, 0), body.base);
            try std.testing.expectEqual(@as(usize, 0), ui.records.items[index].delivery_visible);
            try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
            if (scenario == 2) ui.clearPermission();
            try ui.draw();
            ui.frame_offset = ui.frame.len;
            ui.finishFrame();
        }
        try std.testing.expect(ui.records.items[index].delivery_visible != 0);
        try std.testing.expectEqual(@as(u64, 1), fake.ack_sequence);
        fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = "later [two][r]\n" });
        fake.item.?.delivery_epoch = 9;
        fake.item.?.delivery_sequence = 2;
        try ui.pumpRemote();
        try ui.draw();
        try std.testing.expect(std.mem.indexOf(u8, ui.frame, "[two][r]") != null);
        ui.frame_offset = ui.frame.len;
        ui.finishFrame();
        try std.testing.expectEqual(@as(u64, 2), fake.ack_sequence);
    }
}
test "reference-looking syntax remains literal rather than resolving a link" {
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    const candidate = "[ref]: https://example.org/url\n";
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = candidate });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 1;
    try ui.pumpRemote();
    try ui.draw();
    try std.testing.expect(std.mem.indexOf(u8, ui.frame, "[ref]: https://example.org/url") != null);
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    try std.testing.expectEqual(@as(u64, 1), fake.ack_sequence);
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = "  \"title\"\n\n[link][ref]\n" });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 2;
    try ui.pumpRemote();
    try ui.draw();
    try std.testing.expect(std.mem.indexOf(u8, ui.frame, "[link][ref]") != null);
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    try std.testing.expectEqual(@as(u64, 2), fake.ack_sequence);
}
