test "frontend ACK rides the bound watch socket, coalesces and resumes without a baseline reset" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path);
    var dir = try unix.Directory.resolveUnder(a, path[0..n], "ackloop", @intCast(std.c.getuid()));
    defer dir.deinit();
    var listener = try unix.Listener.bind(a, &dir, "watch.sock", .{});
    defer listener.deinit();
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    client.stream = try StreamReceiver.start(a, io, listener.path, client.uid, 5);
    client.need_history = true;
    client.dirty = false;
    var frontend: ?*@import("frontend.zig").Frontend = try @import("frontend.zig").Frontend.start(client);
    defer if (frontend) |live| live.deinit();
    const connection = frontend.?.connection();
    const ui = connection.session_client.?;

    // Fresh viewer: no resume cursor, snapshot then baseline for the same
    // display watermark.
    var watch = try listener.accept(.{ .io = io, .timeout_ms = 2_000 });
    const raw_watch = (try watch.readFrame(.{ .io = io, .timeout_ms = 2_000 })).?;
    defer a.free(raw_watch);
    var watch_request = try protocol.parseRequest(a, raw_watch);
    defer watch_request.deinit();
    try testing.expectEqual(protocol.Op.watch, watch_request.op);
    try testing.expect((try watch_request.optionalU64("since")) == null);
    try watch.writeFrame("{\"v\":21,\"id\":1,\"ok\":true,\"epoch\":5,\"through\":0,\"stream\":\"snapshot\",\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":1,\"status\":\"ready\",\"text\":\"Already displayed\"},\"tasks\":{\"revision\":0,\"rows\":[]},\"background\":{\"active_count\":0,\"latest\":null,\"rows\":[]},\"epoch\":5,\"attached\":true,\"busy\":false,\"memory\":{\"enabled\":false,\"revision\":0,\"active\":null,\"queued_count\":0,\"last_terminal\":null}}}", .{ .io = io, .timeout_ms = 2_000 });
    try watch.writeFrame("{\"v\":21,\"id\":1,\"ok\":true,\"epoch\":5,\"stream\":\"baseline\",\"base\":0,\"through\":0,\"entries\":[]}", .{ .io = io, .timeout_ms = 2_000 });

    const first_page = try readyPage(a, 0, 1, &.{1}, "a");
    defer a.free(first_page);
    try watch.writeFrame(first_page, .{ .io = io, .timeout_ms = 2_000 });

    // Poll through the real Frontend and acknowledge through the vtable: the
    // UI thread only admits; the receiver performs the wire write.
    var first: ?session_client.Item = null;
    const first_deadline = std.Io.Clock.awake.now(io);
    while (first_deadline.untilNow(io, .awake).toMilliseconds() < 2_000) {
        if (try ui.poll(a)) |item| {
            first = item;
            break;
        }
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    defer if (first) |*item| item.deinit();
    try testing.expectEqualStrings("a", first.?.event.text);
    try testing.expectEqual(@as(u64, 1), first.?.delivery_sequence);
    try testing.expectEqual(@as(u64, 5), first.?.delivery_epoch);
    // A non-live watermark is a no-op; a superseded epoch is refused instead of
    // being recorded against this stream.
    try ui.acknowledge(5, 0);
    try testing.expectError(error.StaleControl, ui.acknowledge(4, 1));
    try ui.acknowledge(5, 1);
    const first_ack = (try readWatchFrame(&watch, a)).ack;
    try testing.expectEqual(@as(u64, 1), first_ack.sequence);
    try ackReply(&watch, a, first_ack.id, 5, first_ack.first, first_ack.sequence, 1, true);
    const confirm_deadline = std.Io.Clock.awake.now(io);
    while (confirm_deadline.untilNow(io, .awake).toMilliseconds() < 2_000) {
        if (client.stream.?.ackState().confirmed_through == 1) break;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    try testing.expectEqual(@as(u64, 1), client.stream.?.ackState().confirmed_through);

    // Two newer admissions while one ACK is outstanding collapse to the latest:
    // no per-event FIFO reaches the owner.
    // UTF-8 plus a CR-bearing delta: the CR boundary must stay a separate
    // unacknowledged item across the reconnect, never absorbed into the other.
    const second_page = try std.fmt.allocPrint(a, "{{\"v\":21,\"id\":1,\"ok\":true,\"epoch\":5,\"stream\":\"events\",\"from\":1,\"through\":3,\"tasks\":{{\"revision\":0,\"rows\":[]}},\"background\":{{\"active_count\":0,\"latest\":null,\"rows\":[]}},\"events\":[{{\"t\":\"text\",\"v\":\"中\",\"seq\":2}},{{\"t\":\"text\",\"v\":\"\\r\",\"seq\":3}}]}}", .{});
    defer a.free(second_page);
    try watch.writeFrame(second_page, .{ .io = io, .timeout_ms = 2_000 });
    var received: usize = 0;
    const second_deadline = std.Io.Clock.awake.now(io);
    while (second_deadline.untilNow(io, .awake).toMilliseconds() < 2_000 and received < 2) {
        if (try ui.poll(a)) |item| {
            var owned = item;
            defer owned.deinit();
            received += 1;
            try testing.expectEqual(@as(u64, @intCast(received + 1)), owned.delivery_sequence);
            try testing.expectEqual(owned.delivery_sequence, owned.delivery_first_sequence);
            try testing.expect(!owned.history_replay and !owned.history_reset);
            if (received == 1) {
                try testing.expectEqualStrings("中", owned.event.text);
            } else {
                try testing.expectEqualStrings("\r", owned.event.text);
            }
        } else try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    try testing.expectEqual(@as(usize, 2), received);
    try ui.acknowledge(5, 3);
    const pending_ack = (try readWatchFrame(&watch, a)).ack;
    try testing.expectEqual(@as(u64, 3), pending_ack.sequence);
    // A later independent range is admitted but stays queued behind the one
    // outstanding frame; it is never widened into a cumulative watermark.
    try ui.acknowledgeRange(5, 20, 30);
    var quiet = [_]std.c.pollfd{.{ .fd = watch.fd, .events = std.c.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(c_int, 0), std.c.poll(&quiet, 1, 40));
    // A cancel is serviced while one ACK is outstanding and another range is
    // queued: the watch duplex never owns or pauses the control connection.
    const ticket = try connection.async_actions.?.start(5, .cancel);
    try serveControlUntilCancel(&pair, a);
    const cancel_deadline = std.Io.Clock.awake.now(io);
    var canceled = false;
    while (cancel_deadline.untilNow(io, .awake).toMilliseconds() < 2_000) {
        if (connection.async_actions.?.poll()) |completion| {
            var owned = completion;
            defer owned.deinit();
            try testing.expectEqual(ticket, owned.request.ticket);
            try testing.expect(owned.failure == null);
            canceled = true;
            break;
        }
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    try testing.expect(canceled);
    // The pending proofs are untouched by the control operation.
    try testing.expectEqual(@as(usize, 2), client.stream.?.ackState().pending);
    // The old ready offer is visible through the same read used for Tab.
    try testing.expectEqualStrings("Already displayed", connection.current().suggestion.text.slice());
    try testing.expect(!ui.snapshot().busy and ui.snapshot().available);
    // The unconfirmed delivery proof survives EOF; suggestion proof does not.
    watch.close();
    const lost_at = std.Io.Clock.awake.now(io);
    while (connection.current().suggestion.status == .ready and lost_at.untilNow(io, .awake).toMilliseconds() < 2_000)
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    // No display poll, control response, or replacement snapshot yet.
    try testing.expectEqual(.idle, connection.current().suggestion.status);
    try testing.expectEqual(.idle, ui.snapshot().suggestion.status);
    try testing.expect(ui.snapshot().available and !ui.snapshot().busy);
    try testing.expectEqual(@as(u64, 5), ui.snapshot().control_epoch);

    // The stream dies; recovery reads the control socket (never resubmits) and
    // resumes the SAME viewer from its own cursor.
    try serveControlUntilSnapshot(&pair, a);
    var resumed = try listener.accept(.{ .io = io, .timeout_ms = 2_000 });
    defer resumed.close();
    const raw_resume = (try resumed.readFrame(.{ .io = io, .timeout_ms = 2_000 })).?;
    defer a.free(raw_resume);
    var request = try protocol.parseRequest(a, raw_resume);
    defer request.deinit();
    try testing.expectEqual(protocol.Op.watch, request.op);
    try testing.expectEqual(@as(u64, 3), try request.u64Field("since"));
    try testing.expect((try ui.poll(a)) == null);
    try testing.expectEqual(.idle, connection.current().suggestion.status); // Delayed replacement.
    // ... and its pending prefix is resent idempotently on the new connection,
    // followed by the exact selective range that was still queued.
    const resent = (try readWatchFrame(&resumed, a)).ack;
    try testing.expectEqual(@as(u64, 0), resent.first);
    try testing.expectEqual(@as(u64, 3), resent.sequence);
    try ackReply(&resumed, a, resent.id, 5, resent.first, resent.sequence, 3, true);
    const selective = (try readWatchFrame(&resumed, a)).ack;
    try testing.expectEqual(@as(u64, 20), selective.first);
    try testing.expectEqual(@as(u64, 30), selective.sequence);
    try ackReply(&resumed, a, selective.id, 5, selective.first, selective.sequence, 3, true);
    const settled = std.Io.Clock.awake.now(io);
    while (settled.untilNow(io, .awake).toMilliseconds() < 2_000) {
        if (client.stream.?.ackState().pending == 0) break;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    try testing.expectEqual(@as(usize, 0), client.stream.?.ackState().pending);

    // Same viewer: snapshot at the cursor is redundant, the delta continues the
    // owned stream with no synthetic history reset and no duplicate.
    try resumed.writeFrame("{\"v\":21,\"id\":1,\"ok\":true,\"epoch\":5,\"through\":4,\"stream\":\"snapshot\",\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":1,\"status\":\"ready\",\"text\":\"Not before catchup\"},\"tasks\":{\"revision\":0,\"rows\":[]},\"background\":{\"active_count\":0,\"latest\":null,\"rows\":[]},\"epoch\":5,\"attached\":true,\"busy\":true,\"memory\":{\"enabled\":false,\"revision\":0,\"active\":null,\"queued_count\":0,\"last_terminal\":null}}}", .{ .io = io, .timeout_ms = 2_000 });
    const delta = try readyPage(a, 3, 4, &.{4}, "d");
    defer a.free(delta);
    try resumed.writeFrame(delta, .{ .io = io, .timeout_ms = 2_000 });
    var last: ?session_client.Item = null;
    const last_deadline = std.Io.Clock.awake.now(io);
    while (last_deadline.untilNow(io, .awake).toMilliseconds() < 2_000) {
        if (try ui.poll(a)) |item| {
            last = item;
            break;
        }
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    defer if (last) |*item| item.deinit();
    try testing.expectEqualStrings("d", last.?.event.text);
    try testing.expectEqual(@as(u64, 4), last.?.delivery_sequence);
    try testing.expect(!last.?.history_replay and !last.?.history_reset);
    try testing.expectEqual(@as(u64, 4), client.cursor);
    try testing.expectEqual(.idle, ui.snapshot().suggestion.status); // First reconnect snapshot was not published.
    // Same event watermark, no foreground event and no request/replay. Each
    // later ordered snapshot must reach the idle frontend on its own.
    for ([_]suggestion.View{
        .{ .generation = 2, .status = .generating },
        .{ .generation = 2, .status = .ready, .text = .from("Next step?") },
        .{ .generation = 3, .status = .channel_unavailable },
        .{ .generation = 4, .status = .model_unavailable },
    }) |hint| {
        var out = protocol.Out.init(a);
        defer out.deinit();
        try out.ok(1);
        try out.field("stream", "snapshot");
        try out.field("epoch", @as(u64, 5));
        try out.field("through", @as(u64, 4));
        try protocol.encodeSnapshot(&out, .{ .session = "0123456789abcdef0123456789abcdef".*, .owner = .foreground, .project = "/p", .epoch = 5, .suggestion = hint });
        const frame = try out.finish();
        defer a.free(frame);
        try resumed.writeFrame(frame, .{ .io = io, .timeout_ms = 2_000 });
        const until = std.Io.Clock.awake.now(io);
        while (ui.snapshot().suggestion.status != hint.status and until.untilNow(io, .awake).toMilliseconds() < 2_000) {
            try testing.expect((try ui.poll(a)) == null);
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        try testing.expectEqualDeep(hint, ui.snapshot().suggestion);
        try testing.expectEqualDeep(hint, frontend.?.connection().current().suggestion);
        try testing.expect(!ui.snapshot().busy);
    }
    try expectNoFrameOn(&resumed);
}
test "new viewer baseline rows precede ordered pages and gaps are surfaced" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path);
    var dir = try unix.Directory.resolveUnder(a, path[0..n], "baseline", @intCast(std.c.getuid()));
    defer dir.deinit();
    var listener = try unix.Listener.bind(a, &dir, "watch.sock", .{});
    defer listener.deinit();
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    client.stream = try StreamReceiver.start(a, io, listener.path, client.uid, 5);
    client.need_history = true;
    client.dirty = false;
    var frontend: ?*@import("frontend.zig").Frontend = try @import("frontend.zig").Frontend.start(client);
    defer if (frontend) |live| live.deinit();
    const connection = frontend.?.connection();
    const ui = connection.session_client.?;

    var watch = try listener.accept(.{ .io = io, .timeout_ms = 2_000 });
    defer watch.close();
    const raw_watch = (try watch.readFrame(.{ .io = io, .timeout_ms = 2_000 })).?;
    defer a.free(raw_watch);
    var watch_request = try protocol.parseRequest(a, raw_watch);
    defer watch_request.deinit();
    try testing.expectEqual(protocol.Op.watch, watch_request.op);
    const hello = try protocol.encodeEvent(a, .{ .user_committed = .{ .id = 1, .text = "hello" } });
    defer a.free(hello);
    try watch.writeFrame("{\"v\":21,\"id\":1,\"ok\":true,\"epoch\":5,\"through\":6,\"stream\":\"snapshot\",\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":0,\"status\":\"idle\",\"text\":\"\"},\"tasks\":{\"revision\":0,\"rows\":[]},\"background\":{\"active_count\":0,\"latest\":null,\"rows\":[]},\"epoch\":5,\"attached\":true,\"busy\":true,\"memory\":{\"enabled\":false,\"revision\":0,\"active\":null,\"queued_count\":0,\"last_terminal\":null}}}", .{ .io = io, .timeout_ms = 2_000 });
    const baseline = try std.fmt.allocPrint(a, "{{\"v\":21,\"id\":1,\"ok\":true,\"epoch\":5,\"stream\":\"baseline\",\"base\":2,\"through\":2,\"truncated\":false,\"entries\":[{s}]}}", .{hello});
    defer a.free(baseline);
    try watch.writeFrame(baseline, .{ .io = io, .timeout_ms = 2_000 });

    var first: ?session_client.Item = null;
    const baseline_deadline = std.Io.Clock.awake.now(io);
    while (baseline_deadline.untilNow(io, .awake).toMilliseconds() < 2_000) {
        if (try ui.poll(a)) |item| {
            first = item;
            break;
        }
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    defer if (first) |*item| item.deinit();
    try testing.expect(first.?.history_replay and first.?.history_reset);
    try testing.expectEqualStrings("hello", first.?.event.user_committed.text);
    try testing.expectEqual(@as(u64, 0), first.?.delivery_sequence);

    // Positions 4 and 5 follow the baseline cutoff; position 3 is gone (a
    // selectively retired control event), so the page must say so.
    const page = try std.fmt.allocPrint(a, "{{\"v\":21,\"id\":1,\"ok\":true,\"epoch\":5,\"stream\":\"events\",\"from\":2,\"through\":5,\"tasks\":{{\"revision\":0,\"rows\":[]}},\"background\":{{\"active_count\":0,\"latest\":null,\"rows\":[]}},\"incomplete\":true,\"events\":[{{\"t\":\"text\",\"v\":\"A\",\"seq\":4}},{{\"t\":\"user\",\"id\":2,\"v\":\"again\",\"seq\":5}}]}}", .{});
    defer a.free(page);
    try watch.writeFrame(page, .{ .io = io, .timeout_ms = 2_000 });
    var received: usize = 0;
    const page_deadline = std.Io.Clock.awake.now(io);
    while (page_deadline.untilNow(io, .awake).toMilliseconds() < 2_000 and received < 2) {
        if (try ui.poll(a)) |item| {
            var owned = item;
            defer owned.deinit();
            received += 1;
            if (received == 1) {
                try testing.expectEqualStrings("A", owned.event.text);
                try testing.expectEqual(@as(u64, 4), owned.delivery_sequence);
                try testing.expectEqual(@as(u64, 4), owned.delivery_first_sequence);
                try testing.expect(!owned.history_replay);
            } else {
                try testing.expectEqualStrings("again", owned.event.user_committed.text);
                try testing.expectEqual(@as(u64, 5), owned.delivery_sequence);
                try testing.expectEqual(@as(u64, 5), owned.delivery_first_sequence);
            }
        } else try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    try testing.expectEqual(@as(usize, 2), received);
    try testing.expectEqual(@as(u64, 5), client.cursor);
    try testing.expect(std.mem.indexOf(u8, client.pubcfg.notice.?.text, "unavailable") != null);
    // The same event page can straddle the attach watermark. Both terminals
    // retain their live delivery positions, but only the second is new.
    const finished = try protocol.encodeEvent(a, .{ .finished = .{ .status = .success, .duration_ms = 15 } });
    defer a.free(finished);
    const prefix = finished[0 .. finished.len - 1];
    const terminals = try std.fmt.allocPrint(a, "{{\"v\":{d},\"id\":1,\"ok\":true,\"epoch\":5,\"stream\":\"events\",\"from\":5,\"through\":7,\"tasks\":{{\"revision\":0,\"rows\":[]}},\"background\":{{\"active_count\":0,\"latest\":null,\"rows\":[]}},\"events\":[{s},\"seq\":6}},{s},\"seq\":7}}]}}", .{ protocol.version, prefix, prefix });
    defer a.free(terminals);
    try watch.writeFrame(terminals, .{ .io = io, .timeout_ms = 2_000 });
    const end = std.Io.Clock.awake.now(io);
    var seq: u64 = 6;
    while (seq <= 7 and end.untilNow(io, .awake).toMilliseconds() < 2_000) {
        if (try ui.poll(a)) |item| {
            var terminal = item;
            defer terminal.deinit();
            try testing.expect(terminal.event == .finished and !terminal.history_replay);
            try testing.expectEqual(seq, terminal.delivery_sequence);
            try testing.expectEqual(seq == 6, terminal.terminal_predates_watch);
            seq += 1;
        } else try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    try testing.expectEqual(@as(u64, 8), seq);
}
test "coalesced live span is acknowledged as one exact first/last range" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path);
    var dir = try unix.Directory.resolveUnder(a, path[0..n], "span", @intCast(std.c.getuid()));
    defer dir.deinit();
    var listener = try unix.Listener.bind(a, &dir, "watch.sock", .{});
    defer listener.deinit();
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    client.stream = try StreamReceiver.start(a, io, listener.path, client.uid, 5);
    client.need_history = true;
    client.dirty = false;
    var frontend: ?*@import("frontend.zig").Frontend = try @import("frontend.zig").Frontend.start(client);
    defer if (frontend) |live| live.deinit();
    const connection = frontend.?.connection();
    const ui = connection.session_client.?;

    var watch = try listener.accept(.{ .io = io, .timeout_ms = 2_000 });
    defer watch.close();
    const raw_watch = (try watch.readFrame(.{ .io = io, .timeout_ms = 2_000 })).?;
    defer a.free(raw_watch);
    var watch_request = try protocol.parseRequest(a, raw_watch);
    defer watch_request.deinit();
    try testing.expectEqual(protocol.Op.watch, watch_request.op);
    try watch.writeFrame("{\"v\":21,\"id\":1,\"ok\":true,\"epoch\":5,\"through\":0,\"stream\":\"snapshot\",\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":0,\"status\":\"idle\",\"text\":\"\"},\"tasks\":{\"revision\":0,\"rows\":[]},\"background\":{\"active_count\":0,\"latest\":null,\"rows\":[]},\"epoch\":5,\"attached\":true,\"busy\":true,\"memory\":{\"enabled\":false,\"revision\":0,\"active\":null,\"queued_count\":0,\"last_terminal\":null}}}", .{ .io = io, .timeout_ms = 2_000 });
    try watch.writeFrame("{\"v\":21,\"id\":1,\"ok\":true,\"epoch\":5,\"stream\":\"baseline\",\"base\":0,\"through\":0,\"entries\":[]}", .{ .io = io, .timeout_ms = 2_000 });
    // Three consecutive raw deltas (positions 4..6) that the display queue
    // coalesces into one payload. Earlier positions were already shortened.
    const page = try std.fmt.allocPrint(a, "{{\"v\":21,\"id\":1,\"ok\":true,\"epoch\":5,\"stream\":\"events\",\"from\":0,\"through\":6,\"tasks\":{{\"revision\":0,\"rows\":[]}},\"background\":{{\"active_count\":0,\"latest\":null,\"rows\":[]}},\"incomplete\":true,\"events\":[{{\"t\":\"text\",\"v\":\"a\",\"seq\":4}},{{\"t\":\"text\",\"v\":\"b\",\"seq\":5}},{{\"t\":\"text\",\"v\":\"c\",\"seq\":6}}]}}", .{});
    defer a.free(page);
    try watch.writeFrame(page, .{ .io = io, .timeout_ms = 2_000 });

    // A decoded cursor is not a publication fence: the last item can still be
    // between Client and Communication. Wait on the owned queue under its lock,
    // without consuming the first delta before the complete run is published.
    const communication = frontend.?.communication;
    const merged_deadline = std.Io.Clock.awake.now(io);
    var published = false;
    while (merged_deadline.untilNow(io, .awake).toMilliseconds() < 2_000) {
        communication.ready.drain();
        published = ready: {
            std.debug.assert(std.c.pthread_mutex_lock(&communication.mutex) == .SUCCESS);
            defer std.debug.assert(std.c.pthread_mutex_unlock(&communication.mutex) == .SUCCESS);
            for (communication.displays.items[communication.display_head..]) |display| {
                if (display.value != .event) continue;
                const item = display.value.event;
                if (item.event == .text and item.delivery_epoch == 5 and
                    item.delivery_first_sequence == 4 and item.delivery_sequence == 6 and
                    std.mem.eql(u8, item.event.text, "abc")) break :ready true;
            }
            break :ready false;
        };
        if (published) break;
        const remaining = 2_000 - merged_deadline.untilNow(io, .awake).toMilliseconds();
        if (remaining <= 0) break;
        var wake = [_]std.c.pollfd{.{ .fd = communication.ready.fd, .events = std.c.POLL.IN, .revents = 0 }};
        const result = std.c.poll(&wake, wake.len, @intCast(remaining));
        if (result < 0 and std.c._errno().* != @backingInt(std.c.E.INTR)) return error.PollFailed;
    }
    try testing.expect(published);
    var merged: ?session_client.Item = null;
    const poll_deadline = std.Io.Clock.awake.now(io);
    while (poll_deadline.untilNow(io, .awake).toMilliseconds() < 2_000) {
        if (try ui.poll(a)) |item| {
            merged = item;
            break;
        }
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    defer if (merged) |*item| item.deinit();
    try testing.expectEqualStrings("abc", merged.?.event.text);
    try testing.expect(std.mem.indexOf(u8, client.pubcfg.notice.?.text, "unavailable") != null);
    try testing.expectEqual(@as(u64, 4), merged.?.delivery_first_sequence);
    try testing.expectEqual(@as(u64, 6), merged.?.delivery_sequence);
    // The whole span is proven, not only position 6; the receiver writes one
    // exact range frame and no intermediate positions stay phantom.
    try ui.acknowledgeRange(5, merged.?.delivery_first_sequence, merged.?.delivery_sequence);
    const span = (try readWatchFrame(&watch, a)).ack;
    try testing.expectEqual(@as(u64, 4), span.first);
    try testing.expectEqual(@as(u64, 6), span.sequence);
    try ackReply(&watch, a, span.id, 5, span.first, span.sequence, 3, true);
    const settled = std.Io.Clock.awake.now(io);
    while (settled.untilNow(io, .awake).toMilliseconds() < 2_000) {
        if (client.stream.?.ackState().pending == 0) break;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    try testing.expectEqual(@as(usize, 0), client.stream.?.ackState().pending);
    try testing.expectEqual(@as(u64, 3), client.stream.?.ackState().confirmed_through);
    var quiet = [_]std.c.pollfd{.{ .fd = watch.fd, .events = std.c.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(c_int, 0), std.c.poll(&quiet, 1, 40));
}
test "a v16 worker is refused while the current live activity baseline is adopted" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path);
    var dir = try unix.Directory.resolveUnder(a, path[0..n], "version-peer", @intCast(std.c.getuid()));
    defer dir.deinit();
    var listener = try unix.Listener.bind(a, &dir, "worker.sock", .{});
    defer listener.deinit();
    const id = try ids.generate(io);
    var saw_hello = std.atomic.Value(bool).init(false);
    var peer = try std.Io.concurrent(io, protocolVersionPeer, .{ a, io, &listener, &saw_hello, id, path[0..n] });
    var peer_pending = true;
    defer if (peer_pending) peer.cancel(io);
    {
        const client = try Client.init(a, io, null, .foreground, path[0..n], path[0..n]);
        defer client.deinit();

        const record: registry.Record = .{
            .id = id,
            .project = path[0..n],
            .endpoint = listener.path,
            .owner = .foreground,
            .owner_instance = "0123456789abcdef",
            .state = "running",
            .pid = @intCast(std.c.getpid()),
            .generation = 1,
        };
        // A previous-version envelope for the current greeting: explicit, sanitized refusal.
        try testing.expectError(error.ProtocolMismatch, client.joinRecorded(&record, id, .{ .picker = null }));
        try testing.expect(client.conn == null and client.session == null);
        try testing.expectEqual(@as(u64, 0), client.epoch);
        try testing.expect(client.stream == null);
        try testing.expectEqualStrings("ProtocolMismatch", session_client.describe(error.ProtocolMismatch));
        // A previous-version worker that simply rejects and closes the frame is the same
        // fail-closed class: no adoption and no automatic restart or kill.
        try testing.expectError(error.ProtocolMismatch, client.joinRecorded(&record, id, .{ .picker = null }));
        try testing.expect(client.conn == null and client.session == null and client.epoch == 0);
        // The compatible path is unchanged: exact current greeting, session identity,
        // watch capability and attach epoch are accepted together.
        try testing.expect(try client.joinRecorded(&record, id, .{ .picker = null }));
        try testing.expect(client.conn != null and client.stream != null);
        try testing.expectEqual(@as(u64, 7), client.epoch);
        try testing.expectEqual(id, client.session.?);
        try testing.expectEqual(@as(usize, 1), client.state.tasks.rows.len);
        try testing.expectEqual(@as(u64, 41), client.state.tasks.rows[0].id);
        try testing.expectEqualStrings("reading", client.state.tasks.rows[0].detail.slice());
        try testing.expectEqualDeep(client.state.tasks, client.snap.tasks);
        // The temporary candidate and parsed frames have both been released.
        try testing.expectEqualStrings("owner-42", client.state.background.rows()[0].id.slice());
        try testing.expectEqual(client.cache.background.rows().ptr, client.state.background.rows().ptr);
        const published = try client.exportProjection();
        defer published.deinit();
        try testing.expect(published.state.background.rows().ptr != client.state.background.rows().ptr);
        client.loseView();
        try testing.expectEqual(@as(usize, 0), client.state.tasks.rows.len);
        try testing.expectEqual(@as(usize, 0), client.state.background.rows().len);
        try testing.expectEqualStrings("full owner command", published.snapshot.background.rows()[0].command.slice());
    }
    // The block's deferred client.deinit() joins the subscription before the
    // peer task is awaited, so the fake worker never outlives its sockets.
    peer.await(io);
    peer_pending = false;
    try testing.expect(saw_hello.load(.acquire));
}
test "settings wait progress drains the pending page before the next stream page" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    var watch = try TestWatch.start(client, 0);
    defer watch.peer.close();
    try watch.baseline(0, "");

    const wait: unix.Wait = .{ .io = testing.io, .timeout_ms = 2_000 };
    const first = try readyPage(a, 0, 2, &.{ 1, 2 }, "first page");
    defer a.free(first);
    try watch.peer.writeFrame(first, wait);
    const next = try readyPage(a, 2, 3, &.{3}, "next page");
    defer a.free(next);
    try watch.peer.writeFrame(next, wait);

    const Progress = struct {
        pair: *Pair,
        received_first: bool = false,
        replied: bool = false,

        fn tick(raw: ?*anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (self.replied) return;
            const c = self.pair.client;
            if (!self.received_first) {
                var item = (try c.nextDisplay()) orelse return;
                defer item.deinit();
                try testing.expectEqual(@as(u64, 1), item.delivery_sequence);
                try testing.expectEqualStrings("first page", item.event.text);
                self.received_first = true;
            }
            // Release the settings reply only when the next raw page is
            // readable and the first page's second item is still pending.
            if (!c.stream.?.buffered()) return;
            const bytes = switch (try self.pair.server.readStep()) {
                .pending => return,
                .eof => return error.MissingSettingsRequest,
                .frame => |frame| frame,
            };
            defer c.a.free(bytes);
            var req = try protocol.parseRequest(c.a, bytes);
            defer req.deinit();
            try testing.expectEqual(protocol.Op.settings, req.op);
            try testing.expectEqual(@as(usize, 1), c.pendingItems().len);
            try testing.expectEqual(@as(u64, 2), c.pendingItems()[0].delivery_sequence);
            try self.pair.reply(req.id, "\"available\":true");
            self.replied = true;
        }
    };
    var progress: Progress = .{ .pair = &pair };
    client.wait_progress_context = &progress;
    client.wait_progress_fn = Progress.tick;
    defer {
        client.wait_progress_fn = null;
        client.wait_progress_context = null;
    }
    client.dirty = true;
    var second = (try client.nextDisplay()) orelse return error.MissingPendingItem;
    defer second.deinit();
    try testing.expect(progress.replied);
    try testing.expectEqual(@as(u64, 2), second.delivery_sequence);
    try testing.expectEqualStrings("first page", second.event.text);
    try testing.expectEqual(@as(u64, 2), client.cursor);
    var third = (try client.nextDisplay()) orelse return error.MissingNextPage;
    defer third.deinit();
    try testing.expectEqual(@as(u64, 3), third.delivery_sequence);
    try testing.expectEqualStrings("next page", third.event.text);
    try testing.expect((try client.nextDisplay()) == null);
    try testing.expect(client.conn != null and client.stream != null and client.state.available);
    try testing.expectEqual(@as(u64, 5), client.epoch);
}

test "buffered event readiness and draining never fetch a new socket page" {
    var pair = try pairOf(testing.allocator);
    defer pair.deinit();
    const client = pair.client;
    try testing.expect(!Client.bufferedFn(client));
    {
        var event = try session_client.ownEvent(testing.allocator, 5, .{ .text = "already decoded" });
        errdefer event.deinit();
        try client.pending.append(testing.allocator, event);
    }
    try testing.expect(Client.bufferedFn(client));
    var received = (try Client.pollFn(client, testing.allocator)).?;
    defer received.deinit();
    try testing.expectEqualStrings("already decoded", received.event.text);
    try testing.expect(!Client.bufferedFn(client));
    // A queued terminal is delivered without a final snapshot RPC, even when
    // the watch is already gone. An empty poll must fail closed, not switch to
    // settings/snapshot/history/events traffic on the controller socket.
    {
        var terminal = try session_client.ownEvent(testing.allocator, 5, .{ .finished = .{ .status = .success } });
        errdefer terminal.deinit();
        try client.pending.append(testing.allocator, terminal);
    }
    var last = (try Client.pollFn(client, testing.allocator)).?;
    defer last.deinit();
    try testing.expectEqual(.success, last.event.finished.status);
    try expectNoFrame(&pair);
    try testing.expectError(error.Unavailable, Client.pollFn(client, testing.allocator));
    try testing.expect(client.conn == null and client.epoch == 0);
    try testing.expect((try pair.server.readFrame(.{ .io = testing.io, .timeout_ms = 100 })) == null);
}
