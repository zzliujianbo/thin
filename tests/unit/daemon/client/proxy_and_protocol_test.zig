test "proxy mutations refuse unusable names before any wire traffic" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;

    try std.testing.expectError(error.InvalidInput, Client.proxyFn(@ptrCast(client), "", true));
    const too_long = try a.alloc(u8, protocol.max_name + 1);
    defer a.free(too_long);
    @memset(too_long, 'm');
    try std.testing.expectError(error.InvalidInput, Client.proxyFn(@ptrCast(client), too_long, true));
    try expectNoFrame(&pair);

    // Disabling an entry is still a real mutation with the same exact name.
    try pair.reply(1, "\"note\":0");
    try pair.reply(2, "\"proxy_configured\":false,\"proxy_models\":[]");
    try Client.proxyFn(@ptrCast(client), "opencode-go/deepseek-v3", false);
    var mutation = try readFrameJson(&pair, a);
    defer mutation.deinit();
    try std.testing.expectEqual(false, mutation.value.object.get("enabled").?.bool);
    try std.testing.expectEqualStrings("opencode-go/deepseek-v3", mutation.value.object.get("name").?.string);
    var refresh = try readFrameJson(&pair, a);
    defer refresh.deinit();
    try std.testing.expect(client.state.proxy_models.len == 0);
    try std.testing.expect(!client.state.proxy_configured);
}
test "proxy endpoint request carries the exact value and publishes an owned IPv6 pair" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;

    try pair.reply(1, "\"note\":0");
    try pair.reply(2, "\"proxy_configured\":true,\"proxy_address\":\"2001:db8::1\",\"proxy_port\":8080,\"proxy_models\":[\"p/m\"]");
    try Client.proxyAddressFn(@ptrCast(client), "[2001:db8::1]:8080");

    var mutation = try readFrameJson(&pair, a);
    defer mutation.deinit();
    const root = mutation.value.object;
    try std.testing.expectEqualStrings("proxy_address", root.get("op").?.string);
    try std.testing.expectEqual(@as(i64, 5), root.get("epoch").?.integer);
    try std.testing.expectEqualStrings("[2001:db8::1]:8080", root.get("value").?.string);
    try std.testing.expect(root.get("project") == null);

    var refresh = try readFrameJson(&pair, a);
    defer refresh.deinit();
    try std.testing.expectEqualStrings("settings", refresh.value.object.get("op").?.string);

    try std.testing.expectEqualStrings("2001:db8::1", client.state.proxy_address.?);
    try std.testing.expectEqual(@as(u16, 8080), client.state.proxy_port);
    // The published address is an arena-owned copy, not a window into the doc.
    try std.testing.expect(client.state.proxy_address.?.ptr != client.pubcfg.proxy_address.?.ptr);
    try std.testing.expectEqual(@as(usize, 1), client.state.proxy_models.len);

    // An empty value is a real clear request, not an omitted field.
    try pair.reply(3, "\"note\":0");
    try pair.reply(4, "\"proxy_configured\":false,\"proxy_address\":null,\"proxy_port\":0,\"proxy_models\":[]");
    try Client.proxyAddressFn(@ptrCast(client), "");
    var clear = try readFrameJson(&pair, a);
    defer clear.deinit();
    try std.testing.expectEqualStrings("", clear.value.object.get("value").?.string);
    var cleared = try readFrameJson(&pair, a);
    defer cleared.deinit();
    try std.testing.expect(client.state.proxy_address == null);
    try std.testing.expectEqual(@as(u16, 0), client.state.proxy_port);
}
test "proxy endpoint rejects unusable input before any wire traffic" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;

    for ([_][]const u8{
        "host",
        "2001:db8::1",
        "host:0",
        "host:70000",
        "[2001:db8::1]",
        "user@host:8080",
        "http://host:8080",
        "host:8080/path",
        "bad host:8080",
    }) |value| {
        try std.testing.expectError(error.InvalidInput, Client.proxyAddressFn(@ptrCast(client), value));
    }
    const too_long = try a.alloc(u8, core_config.max_proxy_endpoint_bytes + 1);
    defer a.free(too_long);
    @memset(too_long, 'a');
    try std.testing.expectError(error.InvalidInput, Client.proxyAddressFn(@ptrCast(client), too_long));
    try expectNoFrame(&pair);
}
test "settings keep legacy proxy snapshots readable and never invent endpoints" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;

    // An older owner omits both new fields entirely: configured + allowlist stay
    // readable, the endpoint stays absent and the list is not cleared.
    try pair.reply(1, "\"proxy_configured\":true,\"proxy_models\":[\"opencode-go/deepseek-v3\"]");
    client.refreshSettings();
    client.rebuild();
    try std.testing.expect(client.state.proxy_configured);
    try std.testing.expectEqual(@as(usize, 1), client.state.proxy_models.len);
    try std.testing.expect(client.state.proxy_address == null);
    try std.testing.expectEqual(@as(u16, 0), client.state.proxy_port);

    // A configured snapshot with a malformed pair is dropped as an endpoint but
    // still keeps the allowlist.
    try pair.reply(2, "\"proxy_configured\":true,\"proxy_address\":\"bad host\",\"proxy_port\":8080,\"proxy_models\":[\"opencode-go/deepseek-v3\"]");
    client.refreshSettings();
    client.rebuild();
    try std.testing.expect(client.state.proxy_address == null);
    try std.testing.expectEqual(@as(usize, 1), client.state.proxy_models.len);

    // A configured=false snapshot carrying a host is not trusted either.
    try pair.reply(3, "\"proxy_configured\":false,\"proxy_address\":\"10.0.0.9\",\"proxy_port\":3128,\"proxy_models\":[]");
    client.refreshSettings();
    client.rebuild();
    try std.testing.expect(client.state.proxy_address == null);
    try std.testing.expectEqual(@as(u16, 0), client.state.proxy_port);

    // A complete IPv4 pair is adopted exactly.
    try pair.reply(4, "\"proxy_configured\":true,\"proxy_address\":\"10.0.0.9\",\"proxy_port\":3128,\"proxy_models\":[]");
    client.refreshSettings();
    client.rebuild();
    try std.testing.expectEqualStrings("10.0.0.9", client.state.proxy_address.?);
    try std.testing.expectEqual(@as(u16, 3128), client.state.proxy_port);
}
test "watch rejects a foreign page or entry epoch and out-of-order sequence without publishing" {
    const a = testing.allocator;
    for ([_]struct { epoch: u64, event_epoch: u64, seq: u64, err: anyerror }{
        .{ .epoch = 99, .event_epoch = 5, .seq = 3, .err = error.StaleControl },
        .{ .epoch = 5, .event_epoch = 99, .seq = 3, .err = error.StaleControl },
        .{ .epoch = 5, .event_epoch = 5, .seq = 2, .err = error.ProtocolError },
    }) |case| {
        var pair = try pairOf(a);
        defer pair.deinit();
        const client = pair.client;
        var watch = try TestWatch.start(client, 1);
        defer watch.peer.close();
        try watch.baseline(1, "");
        const page = try std.fmt.allocPrint(a, "{{\"v\":{d},\"id\":1,\"ok\":true,\"stream\":\"events\",\"epoch\":{d},\"from\":1,\"through\":3,\"tasks\":{{\"revision\":0,\"rows\":[]}},\"background\":{{\"active_count\":0,\"latest\":null,\"rows\":[]}},\"events\":[{{\"t\":\"text\",\"v\":\"first\",\"seq\":2}},{{\"t\":\"text\",\"v\":\"second\",\"epoch\":{d},\"seq\":{d}}}]}}", .{ protocol.version, case.epoch, case.event_epoch, case.seq });
        defer a.free(page);
        try testing.expectError(case.err, watch.deliver(page));
        try testing.expectEqual(@as(usize, 0), client.pending.items.len);
        try testing.expectEqual(@as(u64, 1), client.cursor);
        try testing.expectEqual(@as(u64, 5), client.epoch);
    }
}
test "request builder owns implicit root and fails locally before socket writes" {
    const Helper = struct {
        fn build(a: std.mem.Allocator, client: *Client) !void {
            const saved = client.a;
            const saved_req = client.next_req;
            client.a = a;
            defer {
                client.a = saved;
                client.next_req = saved_req;
            }
            var request_ = try client.request(.submit);
            defer request_.deinit();
            try request_.put("epoch", @as(u64, 5));
            try request_.put("req", @as(u64, 99));
            try request_.put("kind", "prompt");
            try request_.put("text", "complete 中文 input");
            const bytes = try request_.out.finish();
            defer a.free(bytes);
            var parsed = try protocol.parseRequest(a, bytes);
            defer parsed.deinit();
            try testing.expectEqual(protocol.Op.submit, parsed.op);
            try testing.expectEqual(request_.id, parsed.id);
            try testing.expectEqual(@as(u64, 99), try parsed.u64Field("req"));
            try testing.expectEqualStrings("complete 中文 input", try parsed.stringField("text", null));
        }
    };
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    // Exercise the request builder's local failure paths without relying on
    // the exhaustive allocator harness, whose retained-byte accounting is
    // nondeterministic across std allocator reallocations.
    for (0..16) |fail_index| {
        var failing = testing.FailingAllocator.init(a, .{ .fail_index = fail_index });
        Helper.build(failing.allocator(), pair.client) catch |err| try testing.expect(err == error.OutOfMemory);
        // Building, including every failed allocation, must not transmit a prefix.
        try testing.expect((try pair.server.readStep()) == .pending);
    }
    try Helper.build(a, pair.client);
    try testing.expect((try pair.server.readStep()) == .pending);
    try testing.expectEqual(@as(usize, 0), pair.server.header_read);
    try testing.expect(pair.client.conn != null);
    try testing.expectEqual(@as(u64, 5), pair.client.epoch);
}
test "approve and withdraw carry their own payload ids" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;

    var approve = try client.request(.approve);
    defer approve.deinit();
    try approve.put("epoch", client.epoch);
    try approve.put("permission_id", @as(u64, 77));
    try approve.put("allow", true);
    const approve_bytes = try approve.out.finish();
    defer a.free(approve_bytes);
    var approve_doc = try std.json.parseFromSlice(std.json.Value, a, approve_bytes, .{});
    defer approve_doc.deinit();
    try std.testing.expectEqualStrings("approve", approve_doc.value.object.get("op").?.string);
    try std.testing.expectEqual(@as(i64, 77), approve_doc.value.object.get("permission_id").?.integer);
    try std.testing.expect(approve_doc.value.object.get("id").?.integer != 77);
    try std.testing.expectEqual(@as(i64, protocol.version), approve_doc.value.object.get("v").?.integer);

    var withdraw = try client.request(.withdraw);
    defer withdraw.deinit();
    try withdraw.put("epoch", client.epoch);
    try withdraw.put("queue_id", @as(u64, 12));
    const withdraw_bytes = try withdraw.out.finish();
    defer a.free(withdraw_bytes);
    var withdraw_doc = try std.json.parseFromSlice(std.json.Value, a, withdraw_bytes, .{});
    defer withdraw_doc.deinit();
    try std.testing.expectEqual(@as(i64, 12), withdraw_doc.value.object.get("queue_id").?.integer);
    try std.testing.expectEqual(@as(i64, protocol.version), withdraw_doc.value.object.get("v").?.integer);

    // A reply carrying its own text still round-trips through withdraw.
    try pair.reply(3, "\"text\":\"queued text\"");
    var resp = try client.readResponse(3, quick_timeout_ms);
    defer resp.deinit();
    try std.testing.expectEqualStrings("queued text", resp.text("text").?);
}
test "version and id are checked before ok/err, then the view is dropped" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;

    // A typed wire error is attributable, so the view survives it.
    try pair.replyError(1, "stale_control");
    try std.testing.expectError(error.StaleControl, client.readResponse(1, quick_timeout_ms));
    try std.testing.expect(client.conn != null);
    try pair.replyError(2, "busy");
    try std.testing.expectError(error.Busy, client.readResponse(2, quick_timeout_ms));
    try std.testing.expect(client.conn != null);

    // A wrong id cannot be attributed to this request, so `ok` is irrelevant:
    // the frame is rejected as protocol error and the view is dropped.
    const wait = unix.Wait{ .io = std.testing.io, .timeout_ms = 5_000 };
    try pair.server.writeFrame("{\"v\":21,\"id\":9,\"ok\":false,\"err\":\"busy\"}", wait);
    try std.testing.expectError(error.ProtocolError, client.readResponse(2, quick_timeout_ms));
    try std.testing.expect(client.conn == null);
    try std.testing.expectEqual(@as(u64, 0), client.epoch);
}
test "wrong protocol version is a protocol error even with ok true" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    const wait = unix.Wait{ .io = std.testing.io, .timeout_ms = 5_000 };
    const wrong = comptime std.fmt.comptimePrint("{{\"v\":{d},\"id\":1,\"ok\":true}}", .{protocol.version + 1});
    try pair.server.writeFrame(wrong, wait);
    try std.testing.expectError(error.ProtocolError, client.readResponse(1, quick_timeout_ms));
    try std.testing.expect(client.conn == null);
}
test "mutating ops send a real frame and adopt the accepted reply" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    const wait = unix.Wait{ .io = std.testing.io, .timeout_ms = 5_000 };

    // The sequential envelope id is allocated first; the receipt nonce is a
    // separate cryptographically random value, so only one id is consumed.
    const submit_id = client.next_req + 1;
    try pair.reply(submit_id, "\"accepted\":true,\"duplicate\":false,\"task\":11");
    try Client.submitFn(@ptrCast(client), client.epoch, .prompt, "hello");
    const frame = (try pair.server.readFrame(wait)) orelse return error.Transport;
    defer a.free(frame);
    var parsed = try protocol.parseRequest(a, frame);
    defer parsed.deinit();
    try std.testing.expectEqual(submit_id, parsed.id);
    const receipt_nonce = try parsed.u64Field("req");
    try std.testing.expect(receipt_nonce != 0);
    var doc = try std.json.parseFromSlice(std.json.Value, a, frame, .{});
    defer doc.deinit();
    const object = doc.value.object;
    try std.testing.expectEqual(@as(i64, protocol.version), object.get("v").?.integer);
    try std.testing.expectEqual(@as(i64, @intCast(submit_id)), object.get("id").?.integer);
    try std.testing.expectEqualStrings("submit", object.get("op").?.string);
    try std.testing.expectEqual(@as(i64, 5), object.get("epoch").?.integer);
    try std.testing.expectEqualStrings("prompt", object.get("kind").?.string);
    try std.testing.expectEqualStrings("hello", object.get("text").?.string);
    // Accepted: the receipt is confirmed, the task is mirrored and the owner
    // echo of this prompt is suppressed exactly once.
    try std.testing.expect(client.receipt == null);
    try std.testing.expect(client.cache.busy);
    try std.testing.expect(client.suppress != null);

    const cancel_id = client.next_req + 1;
    try pair.reply(cancel_id, "\"canceled\":true");
    try Client.cancelFn(@ptrCast(client), client.epoch);
    const cancel_frame = (try pair.server.readFrame(wait)) orelse return error.Transport;
    defer a.free(cancel_frame);
    var cancel_doc = try std.json.parseFromSlice(std.json.Value, a, cancel_frame, .{});
    defer cancel_doc.deinit();
    try std.testing.expectEqual(@as(i64, protocol.version), cancel_doc.value.object.get("v").?.integer);
    try std.testing.expectEqualStrings("cancel", cancel_doc.value.object.get("op").?.string);
    try std.testing.expectEqual(@as(i64, 5), cancel_doc.value.object.get("epoch").?.integer);
}

test "a scanned watch page still rejects duplicate sequence fields before publishing" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    var watch = try TestWatch.start(client, 1);
    defer watch.peer.close();
    try watch.baseline(1, "");
    const page = try readyPage(a, 1, 2, &.{2}, "untrusted");
    defer a.free(page);
    const duplicate = try std.mem.replaceOwned(u8, a, page, "\"seq\":2", "\"seq\":2,\"seq\":2");
    defer a.free(duplicate);
    try testing.expectError(error.ProtocolError, watch.deliver(duplicate));
    try testing.expectEqual(@as(usize, 0), client.pending.items.len);
    try testing.expectEqual(@as(u64, 1), client.cursor);
}
