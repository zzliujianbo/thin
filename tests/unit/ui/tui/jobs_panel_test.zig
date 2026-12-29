test "jobs command isolates its async list receipt from approvals drafts and session changes" {
    const Cases = enum { empty, escape, approval, epoch, session, launcher, obsolete };
    inline for (std.meta.tags(Cases)) |case| {
        var actions: FakeAsync = .{};
        defer actions.deinit();
        var cancel: p.Cancellation = .{};
        var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
        defer bridge.deinit();
        var fake: FakeRemote = .{};
        fake.snapshot.busy = true;
        fake.snapshot.launcher_dir = "/first";
        var ui = remoteUi(&fake, &bridge, &cancel);
        defer ui.deinit();
        ui.connection.async_actions = actions.channel();
        const sink: input.Sink = .{ .context = &ui, .emit_fn = Ui.key };
        try ui.parser.feed("/jobs\r", sink);
        try std.testing.expect(ui.jobs != null and actions.requests[0].?.action.manage == .background_jobs);
        switch (case) {
            .empty, .obsolete => {},
            .escape => {
                try Ui.key(&ui, .escape);
                try ui.parser.feed("new draft", sink);
            },
            .approval => {
                try bridge.host().emit_fn(&bridge, .{ .permission = .{ .id = 17, .tool_name = "bash", .description = "needs approval" } }, &cancel);
                try drainBridge(&ui);
                try std.testing.expect(ui.jobs == null and ui.permission.?.id == 17);
                try Ui.key(&ui, .escape); // Still looking at /jobs, never deny an unseen request.
                try Ui.key(&ui, .enter);
            },
            .epoch => fake.snapshot.control_epoch += 1,
            .session => fake.snapshot.session_id = @as([32]u8, @splat('a')),
            .launcher => fake.snapshot.launcher_dir = "/second",
        }
        const old_epoch = ui.remote_epoch;
        // Even a malformed combination may not switch this view or publish a
        // notice: only the requested list can be consumed by this receipt.
        actions.complete(.{ .managed = .{ .background_jobs = try std.testing.allocator.alloc(background_status.Job, 0), .switched = true, .notice = try std.testing.allocator.dupe(u8, "wrong owner notice") } }, null, case == .obsolete);
        ui.pumpAsync();
        if (case == .empty) {
            try ui.draw();
            try std.testing.expect(std.mem.find(u8, ui.frame, "No running background jobs") != null);
            try std.testing.expect(std.mem.find(u8, ui.frame, "Background jobs") != null);
            testAcknowledgeFullFrame(&ui);
            try Ui.key(&ui, .escape);
        }
        try std.testing.expect(ui.jobs == null);
        try std.testing.expectEqual(old_epoch, ui.remote_epoch);
        try std.testing.expect(!std.mem.eql(u8, ui.notice.text, "wrong owner notice"));
        if (case == .escape) try std.testing.expectEqualStrings("new draft", ui.editor.bytes.items);
        if (case == .approval) {
            try std.testing.expect(ui.permission.?.id == 17 and ui.displayed_permission == null);
            try ui.draw();
            testAcknowledgeFullFrame(&ui);
            try std.testing.expectEqual(@as(?u64, 17), ui.displayed_permission);
            try std.testing.expect(!ui.jobs_displaced);
        }
        try std.testing.expect(fake.submits == 0 and fake.enqueues == 0 and fake.approvals == 0 and fake.cancels == 0);
        try std.testing.expectEqual(@as(usize, 1), actions.next);
    }
}

// Put a real multi-row jobs document in the popup slot. The asynchronous RPC
// and its ticket/ownership are exercised separately above.
fn drawJobsFixture(ui: *Ui) !void {
    ui.jobs = .{ .epoch = ui.remote_epoch, .document = try ui.allocator.dupe(u8, "job1\njob2\njob3\njob4\njob5\njob6\njob7\njob8\njob9\njob10\nlast job") };
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "Background") != null);
    testAcknowledgeFullFrame(ui);
}

test "jobs panel only acknowledges reasoning actually painted" {
    var fake = FakeRemote{};
    fake.snapshot.busy = true;
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.size.rows = 10;
    try drawJobsFixture(&ui);
    try pumpStageEvent(&ui, &fake, 1, .{ .reasoning = "thought-on-screen" });
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "thought-on-screen") == null);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(u64, 0), fake.ack_sequence);
    try std.testing.expectEqual(@as(usize, 0), fake.ack_range_count);
    // Keep the panel open: when it leaves enough room, the newest thinking
    // row is a genuine delivery even with a list on the same screen.
    ui.resize(.{ .rows = 24, .columns = 80 });
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "thought-on-screen") != null);
    ui.frame_offset = ui.frame.len - 1;
    ui.finishFrame();
    try std.testing.expectEqual(@as(u64, 0), fake.ack_sequence);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(u64, 1), fake.ack_sequence);

    // A transcript advance defers thinking by one frame. With no visible
    // animation, that ACK must schedule the paint, not silently lose it.
    try pumpStageEvent(&ui, &fake, 2, .{ .user_committed = .{ .id = 1, .text = "new user row" } });
    try pumpStageEvent(&ui, &fake, 3, .{ .reasoning = "deferred-thought" });
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "deferred-thought") == null);
    ui.dirty = false;
    testAcknowledgeFullFrame(&ui);
    try std.testing.expect(ui.drawReady() and fake.ack_sequence == 2);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "deferred-thought") != null);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(u64, 3), fake.ack_sequence);
}

test "post-tool reasoning preserves the prompt gap and delivers the complete failure" {
    for ([_]usize{ 7, 8 }) |rows| try checkPostToolReasoning(rows);
}

fn checkPostToolReasoning(rows: usize) !void {
    const t = std.testing;
    var fake = FakeRemote{};
    fake.snapshot.busy = true;
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    // At seven rows only the prompt scrolls out. The failure must stay intact.
    ui.size.rows = @intCast(rows);
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .rows = rows };
    try pumpStageEvent(&ui, &fake, 1, .{ .user_committed = .{ .id = 1, .text = "prior-context" } });
    try replayToolFrame(&ui, &screen);
    try t.expectEqual(@as(u64, 1), fake.ack_sequence);
    try pumpStageEvent(&ui, &fake, 2, .{ .tool_result = .{ .id = 1, .name = "bash", .result = .{ .text = "{\"timed_out\":true}", .is_error = true } } });
    try pumpStageEvent(&ui, &fake, 3, .{ .reasoning = "new-thought" });
    try ui.draw();
    try screen.replay(ui.frame);
    try t.expect(screen.visible("prior-context"));
    try t.expect(screen.visible("bash"));
    try expectBlankBetween(&screen, "prior-context", "bash");
    const reason_row = for (screen.grid[0..screen.rows], 0..) |line, i| {
        if (std.mem.find(u8, &line, "timed out") != null) break i;
    } else return error.MissingFailureReason;
    // The complete failure stays above the status row and its separator.
    try t.expectEqual(reason_row + 2, screen.row - 1);
    try expectBlankBetween(&screen, "timed out", "new-thought");
    ui.frame_offset = ui.frame.len - 1;
    ui.finishFrame();
    try t.expectEqual(@as(u64, 1), fake.ack_sequence);
    try t.expectEqual(@as(usize, 0), fake.ack_range_count);
    testAcknowledgeFullFrame(&ui);
    try t.expectEqual(@as(u64, 3), fake.ack_sequence);
}

test "fresh reasoning after a tool result needs its own visible complete frame" {
    const t = std.testing;
    var fake = FakeRemote{};
    fake.snapshot.busy = true;
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.size.rows = 10;
    try pumpStageEvent(&ui, &fake, 1, .{ .reasoning = "superseded-thought" });
    try ui.draw();
    try t.expect(std.mem.find(u8, ui.frame, "superseded-thought") != null);
    ui.frame_offset = ui.frame.len - 1;
    try pumpStageEvent(&ui, &fake, 2, .{ .tool_result = .{ .id = 1, .name = "read_file", .result = .{ .text = "ok" } } });
    try pumpStageEvent(&ui, &fake, 3, .{ .reasoning = "new-thought" });
    ui.finishFrame();
    try t.expectEqual(@as(u64, 0), fake.ack_sequence);
    testAcknowledgeFullFrame(&ui);
    try t.expect(fake.ack_sequence <= 1 and fake.ack_range_count == 0);
    try ui.draw();
    try t.expect(std.mem.find(u8, ui.frame, "new-thought") != null);
    testAcknowledgeFullFrame(&ui);
    try t.expectEqual(@as(u64, 3), fake.ack_sequence);

    try drawJobsFixture(&ui);
    try pumpStageEvent(&ui, &fake, 4, .{ .reasoning = "\npost-result-thought" });
    try ui.draw();
    try t.expect(std.mem.find(u8, ui.frame, "post-result-thought") == null);
    testAcknowledgeFullFrame(&ui);
    // A completed tool still in the stage is not a replacement for a hidden NEW thought.
    try t.expectEqual(@as(u64, 3), fake.ack_sequence);
    try t.expectEqual(@as(usize, 0), fake.ack_range_count);
    ui.resize(.{ .rows = 24, .columns = 80 });
    try ui.draw();
    try t.expect(std.mem.find(u8, ui.frame, "post-result-thought") != null);
    ui.frame_offset = ui.frame.len - 1;
    ui.finishFrame();
    try t.expectEqual(@as(u64, 3), fake.ack_sequence);
    testAcknowledgeFullFrame(&ui);
    try t.expectEqual(@as(u64, 4), fake.ack_sequence);
}

test "jobs panel yields to display pressure without consuming an approval or skipping a source hole" {
    var fake = FakeRemote{};
    fake.snapshot.busy = true;
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.size.rows = 10;
    try drawJobsFixture(&ui);
    for (1..delivery_fence_capacity + 1) |n| {
        try pumpStageEvent(&ui, &fake, n, .{ .text = if (n == 1) "ACTIVE-PREFIX" else if (n == delivery_fence_capacity) "HELD\r" else "x" });
    }
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "ACTIVE-PREFIX") == null);
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .permission = .{ .id = 41, .tool_name = "bash", .description = "pressure approval" } });
    defer if (fake.item) |*item| item.deinit();
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = delivery_fence_capacity + 1;
    try ui.pumpDisplay();
    try std.testing.expect(ui.jobs == null and fake.item != null and ui.permission == null);
    testAcknowledgeFullFrame(&ui); // Old list frame, not a release of input or source.
    try Ui.key(&ui, .escape);
    try std.testing.expect(ui.jobs_displaced and fake.cancels == 0 and fake.ack_sequence == 0);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "ACTIVE-PREFIX") != null);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expect(!ui.jobs_displaced);
    try std.testing.expectEqual(@as(u64, delivery_fence_capacity - 1), fake.ack_sequence);
    try ui.pumpDisplay();
    try std.testing.expect(ui.permission.?.id == 41 and fake.item == null);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "pressure approval") != null);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(u64, delivery_fence_capacity - 1), fake.ack_sequence);
    try std.testing.expectEqual(@as(usize, 1), fake.ack_range_count);
    try std.testing.expectEqual(@as(u64, delivery_fence_capacity + 1), fake.ack_ranges[0].first);
    try Ui.key(&ui, .escape);
    try pumpStageEvent(&ui, &fake, delivery_fence_capacity + 2, .{ .text = "\n" });
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(u64, delivery_fence_capacity + 2), fake.ack_sequence);
}

test "jobs byte pressure uncovers long active source before admitting the waiting approval" {
    var fake = FakeRemote{};
    fake.snapshot.busy = true;
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    try drawJobsFixture(&ui);
    const prefix = "PRESSURE-BEGIN\n";
    const tail = "\nPRESSURE-END";
    const bytes = try std.testing.allocator.alloc(u8, 64 * 1024 + tail.len);
    defer std.testing.allocator.free(bytes);
    @memset(bytes, 'a');
    @memcpy(bytes[0..prefix.len], prefix);
    @memcpy(bytes[bytes.len - tail.len ..], tail);
    try pumpStageEvent(&ui, &fake, 1, .{ .text = bytes });
    try std.testing.expect(ui.displayBackpressured() and ui.delivery_fences.items.len == 1);
    fake.item = try session_client.ownEvent(std.testing.allocator, 1, .{ .permission = .{ .id = 42, .tool_name = "bash", .description = "waiting approval" } });
    defer if (fake.item) |*item| item.deinit();
    fake.item.?.delivery_epoch = 9;
    fake.item.?.delivery_sequence = 2;
    try ui.pumpDisplay();
    try std.testing.expect(ui.jobs == null and fake.item != null);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "PRESSURE-BEGIN") == null);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expect(ui.records.items[ui.draft.?].stream.?.base > 0 and fake.ack_sequence == 0);
    try ui.pumpDisplay();
    try std.testing.expect(ui.permission.?.id == 42 and fake.item == null);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "waiting approval") != null);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(u64, 0), fake.ack_sequence);
    try std.testing.expectEqual(@as(usize, 1), fake.ack_range_count);
    try std.testing.expectEqual(@as(u64, 2), fake.ack_ranges[0].first);
    try Ui.key(&ui, .escape);
    for (0..32) |_| {
        try ui.draw();
        const painted_end = std.mem.find(u8, ui.frame, "PRESSURE-END") != null;
        testAcknowledgeFullFrame(&ui);
        if (fake.ack_sequence != 0) {
            try std.testing.expect(painted_end);
            break;
        }
    }
    try std.testing.expectEqual(@as(u64, 2), fake.ack_sequence);
}

test "jobs narrow replacement returns safe input without granting approval" {
    var fake = FakeRemote{};
    fake.snapshot.busy = true;
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.size = .{ .rows = 10, .columns = 12 };
    try drawJobsFixture(&ui);
    try pumpStageEvent(&ui, &fake, 1, .{ .permission = .{ .id = 23, .tool_name = "bash", .description = "approval" } });
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "Resize") != null);
    ui.frame_offset = ui.frame.len - 1;
    ui.finishFrame();
    try Ui.key(&ui, .escape);
    try std.testing.expect(ui.jobs_displaced and fake.approvals == 0);
    testAcknowledgeFullFrame(&ui);
    try Ui.key(&ui, .up);
    try Ui.key(&ui, .enter);
    try std.testing.expect(!ui.jobs_displaced and ui.displayed_permission == null and fake.approvals == 0 and fake.ack_sequence == 0);
    try Ui.key(&ui, .escape);
    try std.testing.expect(ui.permission == null and fake.approvals == 1);
}

test "jobs rejected list ticket retains the typed command" {
    var fake = FakeRemote{};
    var actions = FakeAsync{};
    defer actions.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initAsync(&fake, &actions);
    defer harness.deinit(&ui);
    try Ui.key(&ui, .cycle_effort);
    try ui.parser.feed("/jobs\r", .{ .context = &ui, .emit_fn = Ui.key });
    try std.testing.expect(ui.jobs == null and actions.next == 1);
    try std.testing.expectEqualStrings("/jobs", ui.editor.bytes.items);
    try std.testing.expectEqualStrings("Action pending. Draft kept.", ui.notice.text);
    actions.complete(.{ .effort = .medium }, null, false);
    ui.pumpAsync();
    try Ui.key(&ui, .enter);
    try std.testing.expect(ui.jobs != null and actions.next == 2 and ui.editor.bytes.items.len == 0);
}
