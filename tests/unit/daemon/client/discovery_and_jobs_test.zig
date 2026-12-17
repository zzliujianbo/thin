test "jobs read model follows all worker pages without attaching or creating a session" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const first_id = pair.nextId();
    var out = protocol.Out.init(a);
    defer out.deinit();
    try out.ok(first_id);
    try out.beginArray("jobs");
    for (0..protocol.jobs_per_page) |i| {
        try out.beginObjectElement();
        var id: [32]u8 = undefined;
        try protocol.encodeJobFields(&out, .{ .id = background.Id.from(try std.fmt.bufPrint(&id, "job-{d}", .{i})), .command = background.Command.from("sleep 30"), .started_ms = protocol.jobs_per_page - i });
        try out.endObject();
    }
    try out.endArray();
    try out.field("next", @as(u64, 3));
    const first = try out.finish();
    defer a.free(first);
    const wait: unix.Wait = .{ .io = testing.io, .timeout_ms = 2000 };
    try pair.server.writeFrame(first, wait);
    try pair.reply(first_id + 1, "\"jobs\":[{\"id\":\"last\",\"command\":\"sleep 31\",\"started_ms\":0}],\"next\":0");
    var outcome = try Client.manageFn(pair.client, a, .background_jobs);
    defer outcome.deinit(a);
    const rows = outcome.background_jobs.?;
    try testing.expectEqual(protocol.jobs_per_page + 1, rows.len);
    try testing.expectEqualStrings("job-0", rows[0].id.slice());
    try testing.expectEqualStrings("last", rows[rows.len - 1].id.slice());
    for (0..2) |i| {
        const bytes = (try pair.server.readFrame(wait)).?;
        defer a.free(bytes);
        var req = try protocol.parseRequest(a, bytes);
        defer req.deinit();
        try testing.expectEqual(protocol.Op.background_jobs, req.op);
        try testing.expectEqual(if (i == 0) null else @as(?u64, 3), try req.optionalU64("before"));
    }
    pair.client.loseView();
    const last = pair.client.next_req;
    var empty = try Client.manageFn(pair.client, a, .background_jobs);
    defer empty.deinit(a);
    try testing.expectEqual(@as(usize, 0), empty.background_jobs.?.len);
    try testing.expectEqual(last, pair.client.next_req);
    try testing.expect(pair.client.session == null and pair.client.conn == null);
}

test "complete task projection outlives the wire, old cache and client view" {
    var fail = testing.FailingAllocator.init(testing.allocator, .{});
    const a = fail.allocator();
    var pair = try pairOf(a);
    defer pair.deinit();
    var rows: [9]subtask.Row = undefined;
    for (&rows, 1..) |*row, id| row.* = .{ .id = id, .name = .from("child"), .detail = .from("working"), .unread = id, .started_ms = 200 + id };
    rows[0].tool_started_ms = 0;
    rows[8].tool_started_ms = 521;
    rows[1].phase = .completed;
    rows[1].duration_ms = 0;
    {
        var out = protocol.Out.init(a);
        defer out.deinit();
        try out.ok(1);
        try protocol.encodeSnapshot(&out, .{ .session = @splat('a'), .project = "/test", .owner = .foreground, .epoch = pair.client.epoch, .tasks = .{ .revision = 10, .rows = &rows } });
        const bytes = try out.finish();
        defer a.free(bytes);
        var reply = try parseObject(a, bytes);
        defer reply.deinit();
        try pair.client.adoptSnapshotMode(&reply, true);
    }
    const saved = try pair.client.exportProjection();
    defer saved.deinit();
    const revision = pair.client.publication_revision;
    const backing = pair.client.cache.tasks.rows.ptr;
    fail.fail_index = fail.alloc_index;
    pair.client.forgetUnwatchedToolStarts();
    try testing.expectEqual(revision +% 1, pair.client.publication_revision);
    try testing.expect(pair.client.state.tasks.rows.ptr == backing and pair.client.snap.tasks.rows.ptr == backing);
    for (pair.client.snap.tasks.rows, rows) |actual, original| {
        var expected = original;
        expected.tool_started_ms = null;
        try testing.expectEqualDeep(expected, actual);
    }
    try testing.expectEqual(saved.snapshot.tasks.revision, pair.client.cache.tasks.revision);
    pair.client.forgetUnwatchedToolStarts();
    try testing.expectEqual(revision +% 1, pair.client.publication_revision);
    try testing.expect(!fail.has_induced_failure);
    fail.fail_index = std.math.maxInt(usize);
    try expectNoFrame(&pair);
    pair.client.loseView();
    try testing.expectEqual(@as(usize, 0), pair.client.state.tasks.rows.len);
    try testing.expectEqualDeep(@as([]const subtask.Row, &rows), saved.snapshot.tasks.rows);
    try testing.expect(saved.snapshot.tasks.eql(saved.state.tasks));
}

test "child status handoff retries a quiet full watch snapshot and holds ordered baseline data on OOM" {
    const a = testing.allocator;
    for ([_]bool{ true, false }) |baseline| {
        var fail = testing.FailingAllocator.init(a, .{ .fail_index = 0 });
        var pair = try pairOf(a);
        defer pair.deinit();
        const client = pair.client;
        var watch = try TestWatch.start(client, 1);
        defer watch.peer.close();
        if (!baseline) try watch.baseline(1, "");
        // Fail only projection construction, not wire parsing or event ownership.
        const inactive = &client.arenas[client.arena_index ^ 1];
        inactive.deinit();
        inactive.* = .init(fail.allocator());
        const before = client.publication_revision;
        const ordered = client.stream_publication_revision;
        if (baseline) {
            try watch.baseline(1, "{\"t\":\"text\",\"v\":\"retained baseline\"}");
        } else {
            var out = protocol.Out.init(a);
            defer out.deinit();
            try out.ok(1);
            try out.field("stream", "snapshot");
            try out.field("epoch", client.epoch);
            try out.field("through", client.cursor);
            try protocol.encodeSnapshot(&out, .{ .session = @splat('a'), .project = "/test", .owner = .foreground, .epoch = client.epoch, .tasks = .{ .revision = 7, .rows = &.{ .{ .id = 2 }, .{ .id = 9 } } } });
            const bytes = try out.finish();
            defer a.free(bytes);
            try watch.deliver(bytes);
        }
        try testing.expect(fail.has_induced_failure and client.watch_rebuild_pending);
        try testing.expect((try client.nextDisplay()) == null);
        try testing.expectEqual(before, client.publication_revision);
        try testing.expectEqual(ordered, client.stream_publication_revision);
        try testing.expectEqual(@as(usize, @intFromBool(baseline)), client.pending.items.len);
        fail.fail_index = std.math.maxInt(usize);
        if (try client.nextDisplay()) |owned| {
            var item = owned;
            defer item.deinit();
            try testing.expect(baseline and item.history_replay and item.history_reset);
            try testing.expectEqualStrings("retained baseline", item.event.text);
        } else try testing.expect(!baseline);
        try testing.expect(!client.watch_rebuild_pending and client.conn != null and client.stream != null);
        try testing.expectEqual(@as(u64, 5), client.epoch);
        try testing.expectEqual(@as(u64, 1), client.cursor);
        try testing.expectEqual(before + 1, client.publication_revision);
        try testing.expectEqual(ordered + 1, client.stream_publication_revision);
        if (!baseline) {
            try testing.expectEqual(@as(usize, 2), client.state.tasks.rows.len);
            try testing.expectEqual(@as(u64, 9), client.snap.tasks.rows[1].id);
        }
        try testing.expect((try client.nextDisplay()) == null);
        try expectNoFrame(&pair);
    }
}

test "daemon hello timeout closes the connected control socket and preserves local failures" {
    var pair = try connectClientWithControl(testing.allocator);
    defer pair.deinit();
    var hello = try pair.client.request(.hello);
    defer hello.deinit();
    try testing.expectError(error.DaemonHelloTimeout, pair.client.controlObject(&hello, 5, true));
    try testing.expect(pair.client.control == null);
    try testing.expectEqual(error.Canceled, Client.daemonHelloIoError(error.Canceled));
    try testing.expectEqual(error.OutOfMemory, Client.daemonHelloIoError(error.OutOfMemory));
}

test "malformed or uncorrelated daemon hello is not evidence of a version mismatch" {
    for ([_][]const u8{
        "{\"v\":1,\"id\":8,\"ok\":true,\"protocol\":1,\"daemon\":true}",
        "{\"v\":1,\"id\":7,\"ok\":true,\"daemon\":true}",
        "{\"v\":1,\"id\":7,\"protocol\":1,\"daemon\":true}",
        "{\"v\":1,\"id\":7,\"ok\":true,\"protocol\":1,\"daemon\":\"yes\"}",
    }) |json| {
        var response = try parseObject(testing.allocator, json);
        defer response.deinit();
        try testing.expectError(error.InvalidDaemonHello, Client.validateDaemonHello(&response, 7));
    }
}

test "response parsing propagates allocation failures" {
    const Helper = struct {
        fn parse(a: std.mem.Allocator) !void {
            var response = try parseObject(a,
                \\{"id":1,"ok":true,"data":{"nested":{"name":"value"},"items":[{"key":"value"},2]}}
            );
            defer response.deinit();
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Helper.parse, .{});
}
test "response integers preserve u64 and reject coercion without trapping" {
    var response = try parseObject(std.testing.allocator,
        \\{"id":18446744073709551615,"large":9223372036854775808,"zero":0,"negative":-1,"fraction":1.5,"float":1.0,"exponent":1e3,"string":"1","overflow":18446744073709551616}
    );
    defer response.deinit();
    try std.testing.expectEqual(std.math.maxInt(u64), response.uint("id").?);
    try std.testing.expectEqual(@as(u64, 9223372036854775808), response.uint("large").?);
    try std.testing.expectEqual(@as(u64, 0), response.uint("zero").?);
    for ([_][]const u8{ "negative", "fraction", "float", "exponent", "string", "overflow" }) |field| {
        try std.testing.expect(response.uint(field) == null);
    }
}
test "communication delivers real stream frames during a delayed control reply and joins promptly" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path);
    var directory = try unix.Directory.resolveUnder(a, path[0..n], "rt", @intCast(std.c.getuid()));
    defer directory.deinit();
    var listener = try unix.Listener.bind(a, &directory, "watch.sock", .{});
    defer listener.deinit();
    var pair = try pairOf(a);
    defer pair.deinit();
    pair.client.stream = try StreamReceiver.start(a, io, listener.path, pair.client.uid, 5);
    pair.client.need_history = true;
    pair.client.dirty = false; // This fixture tests control waiting, not initial settings refresh.
    var frontend: ?*@import("frontend.zig").Frontend = try @import("frontend.zig").Frontend.start(pair.client);
    defer if (frontend) |live| live.deinit();
    const connection = frontend.?.connection();
    const actions = connection.async_actions.?;
    const ticket = try actions.start(5, .cancel);
    var stream = try listener.accept(.{ .io = io, .timeout_ms = 2000 });
    defer stream.close();
    const watch_bytes = (try stream.readFrame(.{ .io = io, .timeout_ms = 2000 })) orelse return error.MissingWatch;
    defer a.free(watch_bytes);
    var watch = try protocol.parseRequest(a, watch_bytes);
    defer watch.deinit();
    try testing.expectEqual(protocol.Op.watch, watch.op);

    // No response is sent yet. Depending on scheduling, the first control RPC
    // is either the eager metadata probe or our cancel; both must leave stream
    // parsing/publication and UI-local callbacks responsive.
    const request_bytes = (try pair.server.readFrame(.{ .io = io, .timeout_ms = 2000 })).?;
    defer a.free(request_bytes);
    var request_ = try protocol.parseRequest(a, request_bytes);
    defer request_.deinit();
    try testing.expect(request_.op == .cancel or request_.op == .poll_metadata);
    try stream.writeFrame("{\"v\":21,\"id\":1,\"ok\":true,\"epoch\":5,\"stream\":\"snapshot\",\"through\":0,\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":0,\"status\":\"idle\",\"text\":\"\"},\"tasks\":{\"revision\":0,\"rows\":[]},\"background\":{\"active_count\":0,\"latest\":null,\"rows\":[]},\"epoch\":5,\"attached\":true,\"busy\":true,\"phase\":\"calling_model\",\"task\":1,\"memory\":{\"enabled\":false,\"revision\":0,\"active\":null,\"queued_count\":0,\"last_terminal\":null}}}", .{ .io = io, .timeout_ms = 2000 });
    try stream.writeFrame("{\"v\":21,\"id\":1,\"ok\":true,\"epoch\":5,\"stream\":\"baseline\",\"base\":0,\"through\":0,\"entries\":[]}", .{ .io = io, .timeout_ms = 2000 });
    const event_bytes = try protocol.encodeEvent(a, .{ .text = "delayed-control-live-body" });
    defer a.free(event_bytes);
    // Mandatory wire sequence: the page entry carries the owner's position.
    const sequenced = try std.fmt.allocPrint(a, "{s},\"seq\":1}}", .{event_bytes[0 .. event_bytes.len - 1]});
    defer a.free(sequenced);
    const page = try std.fmt.allocPrint(a, "{{\"v\":21,\"id\":1,\"ok\":true,\"epoch\":5,\"stream\":\"events\",\"from\":0,\"through\":1,\"tasks\":{{\"revision\":7,\"rows\":[{{\"id\":11,\"phase\":\"running\",\"name\":\"worker\",\"detail\":\"read\",\"unread\":0,\"started_ms\":99,\"tool_started_ms\":101,\"duration_ms\":null}}]}},\"background\":{{\"active_count\":2,\"latest\":{{\"id\":\"job-1\",\"command\":\"sleep 10\",\"started_ms\":12}},\"rows\":[{{\"id\":\"older\",\"command\":\"older task\",\"started_ms\":1}},{{\"id\":\"job-1\",\"command\":\"sleep 10\",\"started_ms\":12}}]}}, \"events\":[{s}]}}", .{sequenced});
    defer a.free(page);
    try stream.writeFrame(page, .{ .io = io, .timeout_ms = 2000 });
    // Queue the completion and a later page before the viewer starts reading.
    // Do not send any catch-up snapshot or control reply.
    try stream.writeFrame(
        \\{"v":21,"id":1,"ok":true,"epoch":5,"stream":"events","from":1,"through":2,"tasks":{"revision":8,"rows":[{"id":11,"phase":"blocked","name":"worker","detail":"read","unread":1,"started_ms":99,"tool_started_ms":null,"duration_ms":6}]},"background":{"active_count":2,"latest":{"id":"job-2","command":"sleep 20","started_ms":15},"rows":[{"id":"older","command":"older task","started_ms":1},{"id":"job-2","command":"sleep 20","started_ms":15}]}, "events":[{"seq":2,"t":"background_completed","id":"job-1","command":"sleep 10","result":"success","duration_ms":9,"exit_code":0,"signal":null,"failure":null}]}
    , .{ .io = io, .timeout_ms = 2000 });
    const tail = try readyPage(a, 2, 3, &.{3}, "tail");
    defer a.free(tail);
    try stream.writeFrame(tail, .{ .io = io, .timeout_ms = 2000 });
    const deadline = std.Io.Clock.awake.now(io);
    var received: usize = 0;
    while (deadline.untilNow(io, .awake).toMilliseconds() < 1500) {
        const before = std.Io.Clock.awake.now(io);
        if (try connection.session_client.?.poll(a)) |owned| {
            var item = owned;
            defer item.deinit();
            received += 1;
            try testing.expectEqual(received, item.delivery_sequence);
            const jobs = connection.current().background;
            try testing.expectEqualDeep(jobs, connection.session_client.?.snapshot().background);
            const tasks = connection.current().tasks;
            try testing.expectEqualDeep(tasks, connection.session_client.?.snapshot().tasks);
            if (received < 3) {
                try testing.expectEqual(@as(u64, 11), tasks.rows[0].id);
                try testing.expectEqual(if (received == 1) subtask.Phase.running else .blocked, tasks.rows[0].phase);
                try testing.expectEqual(received - 1, tasks.rows[0].unread);
                try testing.expectEqual(@as(?u64, 99), tasks.rows[0].started_ms);
                try testing.expectEqual(if (received == 1) @as(?u64, 101) else null, tasks.rows[0].tool_started_ms);
                try testing.expectEqual(if (received == 1) @as(?u64, null) else 6, tasks.rows[0].duration_ms);
            } else try testing.expectEqual(@as(usize, 0), tasks.rows.len);
            try testing.expect(connection.session_client.?.snapshot().busy);
            switch (received) {
                1 => {
                    try testing.expectEqualStrings("delayed-control-live-body", item.event.text);
                    try testing.expectEqualStrings("job-1", jobs.latest.?.id.slice());
                    try testing.expectEqualStrings("older", jobs.rows()[0].id.slice());
                    try testing.expectEqualStrings("job-1", jobs.rows()[1].id.slice());
                },
                2 => {
                    try testing.expectEqualStrings("job-1", item.event.background_completed.id.slice());
                    try testing.expectEqualStrings("job-2", jobs.latest.?.id.slice());
                    try testing.expectEqualStrings("older", jobs.rows()[0].id.slice());
                    try testing.expectEqualStrings("job-2", jobs.rows()[1].id.slice());
                },
                3 => {
                    try testing.expectEqualStrings("tail", item.event.text);
                    try testing.expectEqual(@as(usize, 0), jobs.active_count);
                },
                else => return error.UnexpectedEvent,
            }
        }
        try testing.expect(before.untilNow(io, .awake).toMilliseconds() < 200);
        if (received == 3) break;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    try testing.expectEqual(@as(usize, 3), received); // Precedes the delayed reply.
    try expectNoFrameOn(&stream); // Page activity never acknowledged display.
    try testing.expect(actions.poll() == null); // Admission was not success.
    try expectNoFrameOn(&pair.server); // Stream progress issued no nested RPC.
    try pair.reply(request_.id, "\"changed\":false");
    if (request_.op == .poll_metadata) {
        const cancel_bytes = (try pair.server.readFrame(.{ .io = io, .timeout_ms = 2000 })).?;
        defer a.free(cancel_bytes);
        var command = try protocol.parseRequest(a, cancel_bytes);
        defer command.deinit();
        try testing.expectEqual(protocol.Op.cancel, command.op);
        try pair.reply(command.id, "\"accepted\":true");
    }
    const completed_at = std.Io.Clock.awake.now(io);
    var completed = false;
    while (completed_at.untilNow(io, .awake).toMilliseconds() < 2000) {
        if (actions.poll()) |owned| {
            var result = owned;
            defer result.deinit();
            try testing.expectEqual(ticket, result.request.ticket);
            try testing.expect(result.failure == null);
            completed = true;
            break;
        }
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    try testing.expect(completed);
    const stopped_at = std.Io.Clock.awake.now(io);
    frontend.?.deinit();
    frontend = null;
    try testing.expect(stopped_at.untilNow(io, .awake).toMilliseconds() < 1000);
}
