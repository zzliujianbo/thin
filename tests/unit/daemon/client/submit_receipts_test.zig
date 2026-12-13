test "review submit carries its own wire kind and a legacy rejection is returned" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    try pair.replyError(client.next_req + 1, "protocol");
    try testing.expectError(error.ProtocolError, Client.submitFn(@ptrCast(client), client.epoch, .review, "expanded instruction"));
    const frame = (try pair.server.readFrame(.{ .io = testing.io, .timeout_ms = 5000 })) orelse return error.Transport;
    defer a.free(frame);
    var parsed = try protocol.parseRequest(a, frame);
    defer parsed.deinit();
    try testing.expectEqual(protocol.TaskKind.review, try parsed.stringEnum(protocol.TaskKind, "kind"));
    try testing.expectEqualStrings("expanded instruction", try parsed.stringField("text", null));
    const LegacyKind = enum { prompt, compact, command, retry };
    try testing.expectError(error.BadRequest, parsed.stringEnum(LegacyKind, "kind"));
}

test "submit receipts are random non-zero and bound to one unconfirmed session" {
    const a = testing.allocator;
    const session_a: ids.Id = "0123456789abcdef0123456789abcdef".*;
    const session_b: ids.Id = "fedcba9876543210fedcba9876543210".*;

    var first_pair = try pairOf(a);
    defer first_pair.deinit();
    const first_client = first_pair.client;
    first_client.session = session_a;

    // A fresh logical submission takes the normal submit route and gets a
    // random non-zero receipt.
    const first_id = first_client.next_req + 1;
    try first_pair.replyError(first_id, "busy");
    try std.testing.expectError(error.Busy, Client.submitFn(@ptrCast(first_client), first_client.epoch, .prompt, "hello"));
    const first = try readSubmitFrame(&first_pair, a);
    try std.testing.expectEqual(first_id, first.id);
    try std.testing.expect(first.req != 0);
    try std.testing.expect(first_client.receipt != null and first_client.receipt.?.req == first.req);

    // An explicit retry of the same session/kind/digest first asks the owner
    // about the old nonce. A rejected receipt lets the explicit action mint a
    // new nonce; it does not blindly reuse the old submit.
    try first_pair.reply(first_client.next_req + 1, "\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":0,\"status\":\"idle\",\"text\":\"\"}},\"receipt_known\":true,\"receipt_accepted\":false");
    try first_pair.reply(first_client.next_req + 2, "\"accepted\":true,\"duplicate\":false,\"task\":12");
    try Client.submitFn(@ptrCast(first_client), first_client.epoch, .prompt, "hello");
    const query_frame = (try first_pair.server.readFrame(.{ .io = std.testing.io, .timeout_ms = 5_000 })) orelse return error.Transport;
    defer a.free(query_frame);
    var query = try protocol.parseRequest(a, query_frame);
    defer query.deinit();
    try std.testing.expectEqual(protocol.Op.snapshot, query.op);
    try std.testing.expectEqual(first.req, try query.u64Field("receipt"));
    const retried = try readSubmitFrame(&first_pair, a);
    try std.testing.expect(first_client.poll_error != null and first_client.poll_error.? == error.ProtocolError);
    try std.testing.expect(retried.req != 0 and retried.req != first.req);
    try std.testing.expect(first_client.receipt == null);

    // A different digest is a new logical submission and mints a new nonce
    // without querying the abandoned pending receipt.
    const changed_id = first_client.next_req + 1;
    try first_pair.replyError(changed_id, "busy");
    try std.testing.expectError(error.Busy, Client.submitFn(@ptrCast(first_client), first_client.epoch, .prompt, "hello again"));
    const changed = try readSubmitFrame(&first_pair, a);
    try std.testing.expect(changed.req != 0 and changed.req != first.req);
    try std.testing.expectEqual(session_a, first_client.receipt.?.session.?);

    // The same kind and digest in another session is not the same submission;
    // the old pending receipt is dropped, never replayed.
    first_client.session = session_b;
    const other_session_id = first_client.next_req + 1;
    try first_pair.replyError(other_session_id, "busy");
    try std.testing.expectError(error.Busy, Client.submitFn(@ptrCast(first_client), first_client.epoch, .prompt, "hello again"));
    const other_session = try readSubmitFrame(&first_pair, a);
    try std.testing.expect(other_session.req != 0 and other_session.req != changed.req);
    try std.testing.expectEqual(session_b, first_client.receipt.?.session.?);

    // A different frontend has its own envelope sequence and must not reuse the
    // receipt of another frontend for the same prompt.
    var second_pair = try pairOf(a);
    defer second_pair.deinit();
    const second_client = second_pair.client;
    second_client.session = session_a;
    const second_id = second_client.next_req + 1;
    try second_pair.replyError(second_id, "busy");
    try std.testing.expectError(error.Busy, Client.submitFn(@ptrCast(second_client), second_client.epoch, .prompt, "hello again"));
    const second = try readSubmitFrame(&second_pair, a);
    try std.testing.expectEqual(second_id, second.id);
    try std.testing.expect(second.req != 0 and second.req != changed.req);
    try std.testing.expectEqual(session_a, second_client.receipt.?.session.?);
}
test "receipt snapshot error preserves accepted receipt and recovers cache" {
    const a = testing.allocator;
    const session_id: ids.Id = "0123456789abcdef0123456789abcdef".*;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    client.session = session_id;

    try pair.reply(1, "\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":0,\"status\":\"idle\",\"text\":\"\"},\"tasks\":{\"revision\":0,\"rows\":[]},\"background\":{\"active_count\":0,\"latest\":null,\"rows\":[]},\"busy\":false,\"task\":7,\"epoch\":5,\"attached\":true,\"memory\":{\"enabled\":false,\"revision\":0,\"active\":null,\"queued_count\":0,\"last_terminal\":null}}");
    client.refreshSnapshot();
    const initial_frame = try readFrameJson(&pair, a);
    defer initial_frame.deinit();
    const old_cache = client.cache;

    try pair.replyError(2, "busy");
    try testing.expectError(error.Busy, Client.submitFn(@ptrCast(client), client.epoch, .prompt, "hello"));
    const submit = try readSubmitFrame(&pair, a);
    try testing.expect(submit.req != 0);

    try pair.reply(3, "\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":0,\"status\":\"idle\",\"text\":\"\"},\"busy\":true,\"task\":999,\"memory\":null},\"receipt_known\":true,\"receipt_accepted\":true,\"receipt_task\":42");
    try Client.submitFn(@ptrCast(client), client.epoch, .prompt, "hello");
    const query = try readFrameJson(&pair, a);
    defer query.deinit();
    try testing.expectEqualStrings("snapshot", query.value.object.get("op").?.string);
    try testing.expectEqual(submit.req, valueU64(query.value.object.get("receipt").?).?);
    try expectNoFrame(&pair);
    try testing.expect(client.receipt == null);
    try testing.expect(client.suppress != null);
    try testing.expect(client.poll_error != null and client.poll_error.? == error.ProtocolError);
    // Confirmation intentionally updates task/busy; the invalid projection
    // must not publish any of its other data.
    var confirmed = old_cache;
    confirmed.busy = true;
    confirmed.task = 42;
    confirmed.kind = .prompt;
    try testing.expect(std.meta.eql(confirmed, client.cache));

    try pair.reply(4, "\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":0,\"status\":\"idle\",\"text\":\"\"},\"tasks\":{\"revision\":0,\"rows\":[]},\"background\":{\"active_count\":0,\"latest\":null,\"rows\":[]},\"busy\":false,\"task\":55,\"epoch\":5,\"attached\":true,\"memory\":{\"enabled\":false,\"revision\":0,\"active\":null,\"queued_count\":0,\"last_terminal\":null}}");
    client.refreshSnapshot();
    const refresh = try readFrameJson(&pair, a);
    defer refresh.deinit();
    try testing.expectEqualStrings("snapshot", refresh.value.object.get("op").?.string);
    try testing.expectEqual(@as(u64, 55), client.cache.task);
    try testing.expect(!client.cache.busy);
}
test "accepted pending receipt is confirmed by query instead of resubmitted" {
    const a = testing.allocator;
    const session_id: ids.Id = "0123456789abcdef0123456789abcdef".*;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    client.session = session_id;
    client.receipt = .{ .req = 424242, .kind = .prompt, .digest = submissionDigest(.prompt, "hello"), .session = session_id };

    try pair.reply(1, "\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":0,\"status\":\"idle\",\"text\":\"\"},\"tasks\":{\"revision\":0,\"rows\":[]},\"background\":{\"active_count\":0,\"latest\":null,\"rows\":[]}},\"receipt_known\":true,\"receipt_accepted\":true,\"receipt_task\":42");
    try Client.submitFn(@ptrCast(client), client.epoch, .prompt, "hello");

    const query = try readFrameJson(&pair, a);
    defer query.deinit();
    try std.testing.expectEqualStrings("snapshot", query.value.object.get("op").?.string);
    try std.testing.expectEqual(@as(i64, 424242), query.value.object.get("receipt").?.integer);
    // No submit follows: the original task is confirmed exactly once.
    try expectNoFrame(&pair);
    try std.testing.expect(client.receipt == null);
    try std.testing.expectEqual(@as(u64, 42), client.cache.task);
    try std.testing.expect(client.suppress != null);
}
test "unknown or evicted pending receipt refuses to resubmit" {
    const a = testing.allocator;
    const session_id: ids.Id = "0123456789abcdef0123456789abcdef".*;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    client.session = session_id;
    client.receipt = .{ .req = 777777, .kind = .prompt, .digest = submissionDigest(.prompt, "hello"), .session = session_id };

    try pair.reply(1, "\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":0,\"status\":\"idle\",\"text\":\"\"}},\"receipt_known\":false");
    try std.testing.expectError(error.Unavailable, Client.submitFn(@ptrCast(client), client.epoch, .prompt, "hello"));
    const query = try readFrameJson(&pair, a);
    defer query.deinit();
    try std.testing.expectEqualStrings("snapshot", query.value.object.get("op").?.string);
    try std.testing.expectEqual(@as(i64, 777777), query.value.object.get("receipt").?.integer);
    try expectNoFrame(&pair);
    try std.testing.expect(client.receipt != null and client.receipt.?.req == 777777);
    try std.testing.expect(client.poll_error != null and client.poll_error.? == error.ProtocolError);
    try std.testing.expect(std.mem.indexOf(u8, client.pubcfg.notice.?.text, "did not resend") != null);

    // A failed query is equally uncertain: keep the pending receipt.
    try pair.replyError(2, "busy");
    try std.testing.expectError(error.Unavailable, Client.submitFn(@ptrCast(client), client.epoch, .prompt, "hello"));
    const failed = try readFrameJson(&pair, a);
    defer failed.deinit();
    try std.testing.expectEqualStrings("snapshot", failed.value.object.get("op").?.string);
    try expectNoFrame(&pair);
    try std.testing.expect(client.receipt != null);
}
test "lost view cannot create a new session to resend a pending receipt" {
    const a = testing.allocator;
    const session_id: ids.Id = "0123456789abcdef0123456789abcdef".*;
    var pair = try connectClientWithControl(a);
    defer pair.deinit();
    const client = pair.client;
    client.session = session_id;
    client.epoch = 5;
    client.receipt = .{ .req = 888888, .kind = .prompt, .digest = submissionDigest(.prompt, "hello"), .session = session_id };

    try std.testing.expectError(error.Unavailable, Client.submitFn(@ptrCast(client), client.epoch, .prompt, "hello"));
    // No create and no query: attaching the original session is required first.
    try expectNoFrame(&pair);
    try std.testing.expect(client.conn == null and client.session != null);
    try std.testing.expect(client.receipt != null and client.receipt.?.req == 888888);
    try std.testing.expect(std.mem.indexOf(u8, client.pubcfg.notice.?.text, "Check the original session") != null);
}
test "codec flags merge conservatively and a wire epoch is verified" {
    const a = testing.allocator;
    const body = [_]u8{'a'};
    const blocks = [_]p.Block{.{ .text = &body }};
    var item = try session_client.ownEvent(a, 4, .{ .assistant_committed = &blocks });
    defer item.deinit();
    try std.testing.expect(item.canonical_complete);
    try std.testing.expect(!item.display_truncated);

    const doc = try std.json.parseFromSlice(std.json.Value, a, "{}", .{});
    var decoded: protocol.DecodedEvent = .{
        .epoch = 0,
        .event = .{ .text = "" },
        .display_truncated = true,
        .canonical_complete = false,
        .doc = doc,
    };
    defer decoded.deinit();
    mergeFlags(&item, &decoded);
    // A block list cut by the codec's 256-block bound is never a final answer.
    try std.testing.expect(!item.canonical_complete);
    try std.testing.expect(item.display_truncated);
    // No wire claim keeps this view's epoch; a foreign epoch drops the event.
    try std.testing.expectEqual(@as(?u64, 4), itemEpoch(4, &decoded));
    decoded.epoch = 9;
    try std.testing.expectEqual(@as(?u64, null), itemEpoch(4, &decoded));
    decoded.epoch = 4;
    try std.testing.expectEqual(@as(?u64, 4), itemEpoch(4, &decoded));
}
test "wire error codes keep the classification describe already knows" {
    try std.testing.expectEqual(error.StaleControl, wireError(.stale_control));
    try std.testing.expectEqual(error.Busy, wireError(.busy));
    try std.testing.expectEqual(error.QueueFull, wireError(.queue_full));
    try std.testing.expectEqual(error.QueueEmpty, wireError(.queue_empty));
    try std.testing.expectEqual(error.PermissionExpired, wireError(.permission_expired));
    try std.testing.expectEqual(error.SessionNotFound, wireError(.not_found));
    try std.testing.expectEqual(error.InputTooLarge, wireError(.input_too_large));
    try std.testing.expectEqual(error.ProtocolError, wireError(.bad_request));
    try std.testing.expectEqualStrings("StaleControl", session_client.describe(error.StaleControl));
}
test "refresh wire codes survive a real failing frame without collapsing" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    const wait = unix.Wait{ .io = std.testing.io, .timeout_ms = 5_000 };

    const cases = [_]struct { code: protocol.ErrorCode, expected: anyerror }{
        .{ .code = .no_official_provider, .expected = error.NoOfficialProvider },
        .{ .code = .metadata_refresh_busy, .expected = error.MetadataRefreshBusy },
    };
    for (cases, 1..) |case, id| {
        var out = protocol.Out.init(a);
        defer out.deinit();
        try out.fail(id, case.code);
        const bytes = try out.finish();
        defer a.free(bytes);
        try pair.server.writeFrame(bytes, wait);

        // Full path: strict frame parse -> codeFromName -> wireError.
        try std.testing.expectError(case.expected, client.readResponse(id, quick_timeout_ms));
        try std.testing.expect(case.expected != error.Transport);
        try std.testing.expect(case.expected != error.RemoteFailure);
        try std.testing.expectEqual(case.expected, wireError(protocol.codeFromName(case.code.name())));
    }

    // An unknown name still degrades to the generic remote failure only.
    try std.testing.expectEqual(error.RemoteFailure, wireError(protocol.codeFromName("not_a_wire_code")));
}
test "cycle effort preserves closed capability errors through RPC" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const cases = [_]struct { expected: anyerror, name: []const u8 }{
        .{ .expected = error.ThinkingCapabilitiesLoading, .name = "thinking_capabilities_loading" },
        .{ .expected = error.ThinkingCapabilitiesUnknown, .name = "thinking_capabilities_unknown" },
    };
    for (cases) |case| {
        const code = protocol.errorCode(case.expected);
        try testing.expectEqualStrings(case.name, code.name());
        try testing.expectEqual(code, protocol.codeFromName(case.name));
        try testing.expectEqual(case.expected, wireError(protocol.codeFromName(code.name())));
        try pair.replyError(pair.nextId(), code.name());
        try testing.expectError(case.expected, Client.cycleEffortFn(@ptrCast(pair.client)));
        const request = try readFrameJson(&pair, a);
        defer request.deinit();
        try testing.expectEqualStrings("cycle_effort", request.value.object.get("op").?.string);
        try testing.expectEqual(@as(i64, 5), request.value.object.get("epoch").?.integer);
    }
    try testing.expectEqual(protocol.ErrorCode.internal, protocol.codeFromName("not_a_wire_code"));
    try testing.expectEqual(error.RemoteFailure, wireError(protocol.codeFromName("not_a_wire_code")));
    try testing.expectEqual(protocol.ErrorCode.internal, protocol.errorCode(error.Unexpected));
}
test "deep valid frames use dynamic validation and malformed grammar is rejected" {
    const a = testing.allocator;
    const json = @import("../app/json_bound.zig");
    try json.validate(a, "{\"v\":1,\"id\":1,\"ok\":true}");
    try json.validate(a, "{\"a\":\"}}}}[[[[\"}");
    var deep: [167]u8 = undefined;
    @memcpy(deep[0..5], "{\"a\":");
    @memset(deep[5..85], '[');
    deep[85] = '0';
    @memset(deep[86..166], ']');
    deep[166] = '}';
    var parsed = try parseObject(a, &deep);
    defer parsed.deinit();
    try std.testing.expectError(error.ProtocolError, parseObject(a, deep[5..85]));
    try std.testing.expectError(error.ProtocolError, parseObject(a, "not json"));
    try std.testing.expectError(error.ProtocolError, parseObject(a, "[1,2,3]"));
}
test "effort levels and configured masks decode from either shape" {
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, "[\"off\",\"low\",\"high\"]", .{});
    defer parsed.deinit();
    const set = parseEfforts(parsed.value);
    try std.testing.expect(set.contains(.low));
    try std.testing.expect(set.contains(.high));
    try std.testing.expect(!set.contains(.max));
    try std.testing.expectEqual(@as(u8, 0xff), parseConfigured(.{ .bool = true }));
    try std.testing.expectEqual(@as(u8, 0), parseConfigured(.{ .integer = 0 }));
}
test "launcher readiness comes from the control transport, attachment from a worker epoch" {
    const a = testing.allocator;
    var worker = try pairOf(a);
    defer worker.deinit();
    Client.rebuild(worker.client);
    try std.testing.expect(Client.snapshotFn(@ptrCast(worker.client)).available);
    try std.testing.expect(Client.snapshotFn(@ptrCast(worker.client)).attached);

    var launcher = try connectClientWithControl(a);
    defer launcher.deinit();
    Client.rebuild(launcher.client);
    // A daemon launcher may serve its first explicit submit without owning a
    // session yet; that is not the same thing as being attached to one.
    try std.testing.expect(Client.snapshotFn(@ptrCast(launcher.client)).available);
    try std.testing.expect(!Client.snapshotFn(@ptrCast(launcher.client)).attached);
    try std.testing.expectEqual(@as(u64, 0), Client.snapshotFn(@ptrCast(launcher.client)).control_epoch);

    Client.closeControl(launcher.client);
    Client.rebuild(launcher.client);
    try std.testing.expect(!Client.snapshotFn(@ptrCast(launcher.client)).available);
    const projection = try launcher.client.exportProjection();
    defer projection.deinit();
    try std.testing.expect(!projection.state.available);
}
test "a foreground launcher may start its own worker without a connection" {
    const a = testing.allocator;
    // A takeover leaves no worker transport and no daemon control behind.
    var pair = try pairOf(a);
    defer pair.deinit();
    Client.loseView(pair.client);
    try std.testing.expect(pair.client.conn == null and pair.client.control == null);
    try std.testing.expect(pair.client.mode == .foreground);
    try std.testing.expect(Client.snapshotFn(@ptrCast(pair.client)).available);
    try std.testing.expect(!Client.snapshotFn(@ptrCast(pair.client)).attached);
    try std.testing.expectEqual(@as(u64, 0), Client.snapshotFn(@ptrCast(pair.client)).control_epoch);

    // A daemon launcher has no worker of its own: the control socket is the capability.
    var connect = try connectClientWithControl(a);
    defer connect.deinit();
    Client.closeControl(connect.client);
    Client.rebuild(connect.client);
    try std.testing.expect(!Client.snapshotFn(@ptrCast(connect.client)).available);
    try std.testing.expect(connect.client.conn == null and connect.client.control == null);
}
test "a launcher submission asks for a session instead of refusing the draft" {
    const a = testing.allocator;
    var pair = try connectClientWithControl(a);
    defer pair.deinit();
    const client = pair.client;

    // Epoch 0 with no connection is the launcher: the create request is really
    // sent. A reply without the session identity stops as a protocol error, so
    // the draft was not refused up front as a lost controller.
    try pair.reply(1, "\"endpoint\":\"/nonexistent/thin/worker.sock\"");
    try std.testing.expectError(error.ProtocolError, Client.submitFn(@ptrCast(client), 0, .prompt, "hello"));
    const create = try readFrameJson(&pair, a);
    defer create.deinit();
    try std.testing.expectEqualStrings("create", create.value.object.get("op").?.string);
    try std.testing.expectEqualStrings(client.launcher, create.value.object.get("project").?.string);
    try std.testing.expect(client.conn == null and client.epoch == 0);
    try std.testing.expect(client.receipt == null);
}
test "a live view without control refuses submissions without sending anything" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    try std.testing.expectError(error.StaleControl, Client.submitFn(@ptrCast(pair.client), 0, .prompt, "hello"));
    try expectNoFrame(&pair);
    try std.testing.expect(pair.client.receipt == null);
}
test "watch EOF checks the recovery snapshot and a replaced epoch drops only the view" {
    const a = testing.allocator;
    const session_id: ids.Id = "0123456789abcdef0123456789abcdef".*;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    client.session = session_id;
    client.receipt = .{ .req = 121, .kind = .prompt, .digest = submissionDigest(.prompt, "unconfirmed"), .session = session_id };
    var watch = try TestWatch.start(client, 7);
    defer watch.peer.close();
    try watch.baseline(7, "");
    try pair.reply(1, "\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":0,\"status\":\"idle\",\"text\":\"\"},\"tasks\":{\"revision\":0,\"rows\":[]},\"background\":{\"active_count\":0,\"latest\":null,\"rows\":[]},\"session\":\"0123456789abcdef0123456789abcdef\",\"epoch\":99,\"attached\":true,\"busy\":true,\"memory\":{\"enabled\":false,\"revision\":0,\"active\":null,\"queued_count\":0,\"last_terminal\":null}}");
    watch.peer.close();
    const start = std.Io.Clock.awake.now(testing.io);
    while (client.conn != null) {
        try testing.expect((try client.nextDisplay()) == null);
        if (start.untilNow(testing.io, .awake).toMilliseconds() >= 2_000) return error.Timeout;
        if (client.conn != null) try std.Io.sleep(testing.io, .fromMilliseconds(1), .awake);
    }
    try testing.expect(client.stream == null);
    try testing.expectEqual(@as(u64, 121), client.receipt.?.req);
    try testing.expect((try client.nextDisplay()) == null);
    // Only this view is released: no shutdown, no cancel, no epoch-0 connection
    // that would make every later input stale forever.
    try std.testing.expect(client.conn == null);
    try std.testing.expectEqual(@as(u64, 0), client.epoch);
    try std.testing.expect(client.session == null);
    try std.testing.expect(!Client.snapshotFn(@ptrCast(client)).attached);
    try std.testing.expect(!Client.snapshotFn(@ptrCast(client)).busy);
    // A foreground console keeps the capability to start its own worker, so the
    // next explicit input is not refused as a lost view.
    try std.testing.expect(Client.snapshotFn(@ptrCast(client)).available);
    // Only the snapshot request was written, then this view's socket closed:
    // no shutdown, detach or cancel ever reached the owner.
    const probe_frame = try readFrameJson(&pair, a);
    defer probe_frame.deinit();
    try std.testing.expectEqualStrings("snapshot", probe_frame.value.object.get("op").?.string);
    if (try pair.server.readFrame(.{ .io = std.testing.io, .timeout_ms = 100 })) |extra| {
        defer a.free(extra);
        return error.TestUnexpectedResult;
    }
}
test "a real takeover (owner reports epoch 0) returns to the launcher without touching owned work" {
    const a = testing.allocator;
    const session_id: ids.Id = "0123456789abcdef0123456789abcdef".*;
    const owned_id: ids.Id = "fedcbafedcbafedcbafedcbafedcbafe".*;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    client.session = session_id;
    // This launcher also owns a worker of its own; losing the console of the
    // attached session must not stop, close or unpublish that owned worker.
    try client.published.append(a, .{
        .id = owned_id,
        .project = try a.dupe(u8, client.launcher),
        .endpoint = try a.dupe(u8, "/nonexistent/thin/owned.sock"),
    });

    // The service never hands another console's epoch to the loser: a revoked
    // controller sees `epoch: 0` (still busy, still running).
    try pair.reply(1, "\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":0,\"status\":\"idle\",\"text\":\"\"},\"tasks\":{\"revision\":0,\"rows\":[]},\"background\":{\"active_count\":0,\"latest\":null,\"rows\":[]},\"session\":\"0123456789abcdef0123456789abcdef\",\"epoch\":0,\"attached\":false,\"busy\":true,\"memory\":{\"enabled\":false,\"revision\":0,\"active\":null,\"queued_count\":0,\"last_terminal\":null}}");
    client.refreshSnapshot();

    const published = Client.snapshotFn(@ptrCast(client));
    try std.testing.expect(client.conn == null);
    try std.testing.expectEqual(@as(u64, 0), client.epoch);
    try std.testing.expect(client.session == null);
    try std.testing.expect(published.session_id == null);
    try std.testing.expectEqual(@as(u64, 0), published.control_epoch);
    try std.testing.expect(!published.attached);
    try std.testing.expect(!published.busy);
    // Back at the launcher: the next input creates a new session there.
    const projection = try client.exportProjection();
    defer projection.deinit();
    try std.testing.expect(projection.state.session_id == null);
    // Owned work survives: the locator is kept and the launcher still owns it.
    try std.testing.expect(Client.ownsAnyWorker(client));
    try std.testing.expectEqual(owned_id, client.published.items[0].id);
    try std.testing.expectEqualStrings(client.launcher, client.published.items[0].project);
    try std.testing.expectEqual(@as(usize, 1), client.published.items.len);
    try std.testing.expectEqualStrings("/nonexistent/thin/owned.sock", client.published.items[0].endpoint);

    // Exactly the snapshot probe reached the owner, then this view's socket
    // closed: no shutdown, close, detach or cancel frame follows.
    const probe_frame = try readFrameJson(&pair, a);
    defer probe_frame.deinit();
    try std.testing.expectEqualStrings("snapshot", probe_frame.value.object.get("op").?.string);
    if (try pair.server.readFrame(.{ .io = std.testing.io, .timeout_ms = 100 })) |extra| {
        defer a.free(extra);
        return error.TestUnexpectedResult;
    }
}
