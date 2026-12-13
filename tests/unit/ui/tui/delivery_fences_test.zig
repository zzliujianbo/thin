test "a full delivery fence queue blocks polling without losing the event" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .busy = true, .control_epoch = 1 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.delivery_epoch = 9;
    var sequence: u64 = 1;
    while (sequence <= delivery_fence_capacity) : (sequence += 1)
        ui.pushDeliveryFence(.{ .epoch = 9, .sequence = sequence });
    try std.testing.expectEqual(@as(usize, delivery_fence_capacity), ui.delivery_fences.items.len);
    try std.testing.expect(ui.displayBackpressured());
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = "must not be consumed" });
    defer if (fake.item) |*item| item.deinit();
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = delivery_fence_capacity + 1;
    try ui.pumpDisplay();
    try std.testing.expect(fake.item != null);
    try std.testing.expect(ui.bridgeEmpty());
    try std.testing.expect(!ui.delivery_fault);
    try std.testing.expectEqual(@as(usize, delivery_fence_capacity), ui.delivery_fences.items.len);
    try std.testing.expectEqual(@as(u64, 0), ui.delivery_proven);
}
test "an event applied after the frame was built is never covered by it" {
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = "abcdef" });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 1;
    try ui.pumpRemote();
    try ui.draw();
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    try std.testing.expectEqual(@as(u64, 1), fake.ack_sequence);
    // Stage a frame, THEN apply an event whose target is already covered by the
    // pinned rows. The earlier admission snapshot cannot prove it.
    try ui.draw();
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .assistant_committed = &.{.{ .text = "abcdef" }} });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 2;
    try ui.pumpRemote();
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    try std.testing.expectEqual(@as(u64, 1), ui.delivery_proven);
    try std.testing.expectEqual(@as(u64, 1), fake.ack_sequence);
    // A frame staged after that admission does cover it.
    try ui.draw();
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    try std.testing.expectEqual(@as(u64, 2), fake.ack_sequence);
}
test "canonical replacement waits for its own rendered source" {
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = "aaaa" });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 1;
    try ui.pumpRemote();
    try ui.draw();
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .assistant_committed = &.{.{ .text = "bbbbbbbb" }} });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 2;
    try ui.pumpRemote();
    // The stale frame shows the retired generation, so it proves neither.
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    try std.testing.expectEqual(@as(u64, 0), ui.delivery_proven);
    try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
    // Both sequences now own the replacement's source; the fresh frame proves it.
    try ui.draw();
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    try std.testing.expectEqual(@as(u64, 2), fake.ack_sequence);
}
test "successive frames prove progressively more of one active body" {
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(std.testing.allocator);
    // Comfortably more than the renderer's default 4 KiB work window.
    for (0..900) |_| try body.appendSlice(std.testing.allocator, "abcdef\n");
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = body.items });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 1;
    try ui.pumpRemote();
    try ui.draw();
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    // The first window is displayed but the accepted tail is not; no ACK yet.
    try std.testing.expectEqual(@as(u64, 0), ui.delivery_proven);
    for (0..8) |_| {
        if (ui.delivery_proven == 1) break;
        try ui.draw();
        ui.frame_offset = ui.frame.len;
        ui.finishFrame();
    }
    try std.testing.expectEqual(@as(u64, 1), ui.delivery_proven);
    try std.testing.expectEqual(@as(u64, 1), fake.ack_sequence);
    // Retained source is not EOF: the answer is still streaming in display terms.
    try std.testing.expect(ui.records.items[ui.draft.?].stream.?.windowBytes() != 0);
}
test "an unsupported ACK enqueue never retires live delivery" {
    var fake = FakeRemote{};
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var vtable = FakeRemote.vtable;
    vtable.acknowledge_fn = null;
    vtable.acknowledge_range_fn = null;
    var ui = remoteUi(&fake, &bridge, &cancel);
    ui.connection.session_client = .{ .context = &fake, .vtable = &vtable };
    defer ui.deinit();
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = "cannot ack" });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 1;
    try ui.pumpRemote();
    try ui.draw();
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    try std.testing.expectEqual(@as(u64, 1), ui.delivery_proven);
    try std.testing.expectEqual(@as(u64, 0), ui.delivery_acked);
    try std.testing.expect(!ui.delivery_fault);
    // The lack of an ACK channel is reported, never treated as an ACK.
    try std.testing.expect(ui.delivery_ack_unsupported);
    try std.testing.expect(std.mem.find(u8, ui.notice.text, "Cannot confirm delivery") != null);
    try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
}
test "unmet delivery fence and record survive additional admissions" {
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    _ = try ui.add(.user, "old output");
    ui.records.items[0].output = true;
    _ = try ui.add(.user, "live tail");
    ui.draft = 1;
    ui.reasoning = 1;
    const id = ui.records.items[0].id;
    ui.pushDeliveryFence(.{ .epoch = 9, .sequence = 1, .record_id = id });
    for (0..70) |_| _ = try ui.add(.user, "later");
    try std.testing.expectEqual(id, ui.records.items[0].id);
    try std.testing.expectEqual(id, ui.delivery_fences.items[0].record_id);
    try std.testing.expect(!ui.delivery_fences.items[0].proven);
    try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
}
test "remote approval delivery waits for higher priority owner to release" {
    for (0..4) |owner| {
        var fake = FakeRemote{};
        var harness: UiFixture = .{};
        var ui = harness.init(&fake);
        defer harness.deinit(&ui);
        defer {
            ui.secret_mode = false;
            ui.secret_quarantine = false;
            ui.codex_open = false;
            ui.codex_opening = false;
        }
        fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .permission = .{ .id = 42, .tool_name = "bash", .description = "preview" } });
        fake.item.?.delivery_epoch = 9;
        fake.item.?.delivery_sequence = 1;
        try ui.pumpRemote();
        switch (owner) {
            0 => ui.secret_mode = true,
            1 => ui.secret_quarantine = true,
            2 => ui.codex_open = true,
            else => ui.codex_opening = true,
        }
        try ui.draw();
        testAcknowledgeFullFrame(&ui);
        try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
        try std.testing.expectEqual(@as(u64, 0), fake.ack_sequence);
        ui.secret_mode = false;
        ui.secret_quarantine = false;
        ui.codex_open = false;
        ui.codex_opening = false;
        try ui.draw();
        testAcknowledgeFullFrame(&ui);
        try std.testing.expectEqual(@as(usize, 1), fake.ack_count);
        try std.testing.expectEqual(@as(u64, 1), fake.ack_sequence);
    }
}
test "remote approval waits for complete modal at narrow widths" {
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.size = .{ .columns = 10, .rows = 12 };
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .permission = .{ .id = 42, .tool_name = "bash", .description = "first line\nsecond line\nthird line\nfourth line\nfifth line" } });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 1;
    try ui.pumpRemote();
    try ui.draw();
    try std.testing.expect(ui.frame_permission == null);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
    try std.testing.expectEqual(@as(u64, 0), fake.ack_sequence);
    ui.resize(.{ .columns = 80, .rows = 24 });
    try ui.draw();
    try std.testing.expectEqual(@as(?u64, 42), ui.frame_permission);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(usize, 1), fake.ack_count);
    try std.testing.expectEqual(@as(u64, 1), fake.ack_sequence);
}
test "safe deny retires hidden remote approval and later delivery progresses" {
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.size = .{ .columns = 10, .rows = 12 };
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .permission = .{ .id = 42, .tool_name = "bash", .description = "preview" } });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 1;
    try ui.pumpRemote();
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
    try Ui.key(&ui, .escape);
    try std.testing.expectEqual(@as(usize, 1), fake.approvals);
    try std.testing.expect(ui.permission == null);
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .text = "following body\n" });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 2;
    try ui.pumpRemote();
    try std.testing.expectEqual(@as(u64, 1), fake.ack_sequence);
    ui.resize(.{ .columns = 80, .rows = 24 });
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(u64, 2), fake.ack_sequence);
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .finished = .{ .status = .success } });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 3;
    try ui.pumpDisplay();
    try ui.pumpDisplay();
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(u64, 3), fake.ack_sequence);
}
test "remote terminal retires its hidden current approval" {
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .permission = .{ .id = 42, .tool_name = "bash", .description = "preview" } });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 1;
    try ui.pumpRemote();
    try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .finished = .{ .status = .canceled } });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 2;
    try ui.pumpDisplay();
    try ui.pumpDisplay();
    try std.testing.expect(ui.permission == null);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(u64, 2), fake.ack_sequence);
}
test "revoked hidden remote approval settles its delivery fence" {
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .permission = .{ .id = 42, .tool_name = "bash", .description = "preview" } });
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 1;
    try ui.pumpRemote();
    try ui.applyEvent(.{ .permission_cleared = 42 }, false, true);
    ui.retryDeliveryAck();
    try std.testing.expectEqual(@as(u64, 1), fake.ack_sequence);
}
test "successful independent notice preserves a pending failure occurrence" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.setNotice(.failure, "Could not start metadata refresh; previous cache kept");
    ui.notice.delivery = .retry;
    ui.publishNotice("Message withdrawn");
    try std.testing.expect(ui.notice.delivery == .retry);
    ui.observeAdvisories();
    try std.testing.expect(ui.notice.delivery == .published);
    try std.testing.expectEqual(@as(usize, 2), ui.records.items.len);
    try std.testing.expectEqual(NoticeLevel.failure, ui.records.items[1].notice_level);
}
test "approval paging invalidates a partially written authority frame" {
    for ([_]input.Event{ .page_up, .page_down, .home, .end }) |page_key| {
        var cancel: p.Cancellation = .{};
        var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
        defer bridge.deinit();
        var ui = fixtureUi(&bridge, &cancel);
        defer ui.deinit();
        try ui.applyEvent(.{ .permission = .{ .id = 1, .tool_name = "bash", .description = "one\ntwo\nthree\nfour" } }, false, true);
        bridge.pending = 1;
        try Ui.key(&ui, .left);
        try ui.draw();
        testAcknowledgeFullFrame(&ui);
        try ui.draw();
        ui.frame_offset = 1;
        try Ui.key(&ui, page_key);
        testAcknowledgeFullFrame(&ui);
        try Ui.key(&ui, .enter);
        try std.testing.expect(bridge.answer == null);
        try ui.draw();
        testAcknowledgeFullFrame(&ui);
        try Ui.key(&ui, .enter);
        try std.testing.expectEqual(@as(?r.Decision, .allow_once), bridge.answer);
    }
}
test "remote delivery rejects resized and stale record frames" {
    var fake = FakeRemote{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.admitDelivery(9, 1);
    try ui.draw();
    ui.discardResizedFrame();
    ui.finishFrame();
    try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
    try ui.draw();
    var stale = [_]FrameRecord{.{ .record_id = 999999, .generation = 1 }};
    ui.frame_records = &stale;
    ui.frame_offset = ui.frame.len;
    ui.finishFrame();
    try std.testing.expectEqual(@as(usize, 0), fake.ack_count);
}
test "UI reset failure keeps old epoch and bridge high-water until owned cleanup" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .control_epoch = 1 } };
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = remoteUi(&fake, &bridge, &cancel);
    defer ui.deinit();
    _ = try ui.add(.user, "old cache");
    bridge.last_id = 42;
    ui.permission = .{ .id = 42, .description = try ui.allocator.dupe(u8, "old approval"), .clipped = false, .epoch = 1 };
    ui.displayed_permission = 42;
    ui.admitDelivery(9, 1);
    try ui.draw();
    try std.testing.expectEqual(@as(?u64, 42), ui.frame_permission);
    const host = bridge.host();
    try host.emit_fn(host.context, .{ .text = "queued" }, &cancel);
    var item = bridge.pop().?;
    fake.snapshot.control_epoch = 2;
    try std.testing.expectError(error.Busy, ui.pumpRemote());
    try std.testing.expectEqual(@as(u64, 1), ui.remote_epoch);
    try std.testing.expectEqual(@as(?u64, 42), bridge.last_id);
    try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
    try std.testing.expect(ui.permission == null and ui.displayed_permission == null);
    try std.testing.expect(ui.frame_permission == null);
    try std.testing.expect(ui.frame.len == 0 and !ui.frame_fresh);
    try std.testing.expectEqual(@as(u64, 0), ui.delivery_proven);
    try std.testing.expectEqualStrings("Cannot reset display. Reconnect to sync.", ui.notice.text);
    item.deinit();
    try ui.pumpRemote();
    try std.testing.expectEqual(@as(u64, 2), ui.remote_epoch);
    try std.testing.expect(bridge.last_id == null);
    try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);
    try std.testing.expect(ui.displayed_permission == null and !ui.frame_fresh);
    try std.testing.expectEqualStrings("Ready", ui.notice.text);
}
test "UI reset failure preserves parked editor on management switch" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .control_epoch = 1 } };
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = remoteUi(&fake, &bridge, &cancel);
    defer ui.deinit();
    try typeDraft(&ui, "parked draft");
    ui.editor_pasted = true;
    const host = bridge.host();
    try host.emit_fn(host.context, .{ .text = "queued" }, &cancel);
    fake.snapshot.control_epoch = 2;
    var outcome: session_client.Outcome = .{ .switched = true };
    ui.acceptManage(&outcome, true);
    try std.testing.expectEqualStrings("parked draft", ui.editor.bytes.items);
    try std.testing.expect(ui.editor_pasted);
    try std.testing.expectEqual(@as(u64, 1), ui.remote_epoch);
    try std.testing.expectEqualStrings("Cannot reset display. Reconnect to sync.", ui.notice.text);
    try std.testing.expect(!ui.settingsIdle());
    try std.testing.expect(!try ui.remoteStart(fake.client(), .prompt, ui.editor.bytes.items));
    try std.testing.expectEqual(@as(usize, 0), fake.submits);
    try std.testing.expectEqualStrings("parked draft", ui.editor.bytes.items);
    var item = bridge.pop().?;
    item.deinit();
    try ui.pumpRemote();
    try std.testing.expect(!ui.remoteSynchronizing());
    try std.testing.expectEqual(@as(u64, 2), ui.remote_epoch);
}
