test "launcher setup rejection reports settings without detaching display" {
    var pair = try connectClientWithControl(testing.allocator);
    defer pair.deinit();
    try pair.replyErrorNamed(pair.nextId(), "internal", "ConfigurationUnavailable");
    pair.client.refreshSettings();
    try testing.expect(pair.client.control != null and pair.client.poll_error == null);
    try testing.expectEqualStrings(session_client.describe(error.ConfigurationUnavailable), pair.client.pubcfg.notice.?.text);
}

test "control RPC failures refine only exact known category and detail pairs" {
    var pair = try pairOf(std.testing.allocator);
    defer pair.deinit();
    for ([_]struct { code: []const u8, name: []const u8, cause: anyerror }{
        .{ .code = "internal", .name = "DefaultModelUnavailable", .cause = error.DefaultModelUnavailable },
        .{ .code = "internal", .name = "UnknownModelContext", .cause = error.UnknownModelContext },
        .{ .code = "internal", .name = "ProviderNameConflict", .cause = error.ProviderNameConflict },
        .{ .code = "internal", .name = "ReadFailed", .cause = error.ReadFailed },
        .{ .code = "internal", .name = "WriteFailed", .cause = error.WriteFailed },
        .{ .code = "not_found", .name = "FileNotFound", .cause = error.FileNotFound },
        .{ .code = "internal", .name = "FileNotFound", .cause = error.RemoteFailure },
        .{ .code = "busy", .name = "AuthStoreBusy", .cause = error.AuthStoreBusy },
        .{ .code = "internal", .name = "SyntheticPrivateDetail", .cause = error.RemoteFailure },
        .{ .code = "future_category", .name = "DefaultModelUnavailable", .cause = error.RemoteFailure },
        .{ .code = "transport", .name = "DefaultModelUnavailable", .cause = error.Transport },
        .{ .code = "transport", .name = "UnknownSuggestionModel", .cause = error.Transport },
        .{ .code = "protocol", .name = "ConfigurationUnavailable", .cause = error.ProtocolError },
    }) |case| {
        try pair.replyErrorNamed(pair.nextId(), case.code, case.name);
        try testing.expectError(case.cause, pair.client.perform(pair.client.epoch, .{ .model = "owned/example" }));
    }
}

test "current foreground session can wait for a busy worker within the picker deadline" {
    try std.testing.expectEqual(@as(u32, 80), Client.activityWaitMs(true, 1000));
    try std.testing.expectEqual(@as(u32, 12), Client.activityWaitMs(false, 1000));
    for ([_]bool{ true, false }) |current| {
        try std.testing.expectEqual(@as(u32, 0), Client.activityWaitMs(current, 2));
        for (0..1001) |room| {
            const ms = Client.activityWaitMs(current, @intCast(room));
            try std.testing.expect(3 * ms <= room);
        }
    }
}

test "page merging preserves gaps, held CR and the rollback slot at each end" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    for ([_]u64{ 1, 2, 4, 5 }, [_][]const u8{ "a", "b", "c", "\r" }) |seq, text| {
        var event = try session_client.ownEvent(a, 1, .{ .text = text });
        event.delivery_sequence = seq;
        try client.pending.append(a, event);
    }
    var first = (try client.nextDisplay()).?;
    try client.mergePendingText(&first);
    try testing.expectEqualStrings("ab", first.event.text);
    try testing.expectEqual(1, first.delivery_first_sequence);
    try testing.expectEqual(2, first.delivery_sequence);
    client.restoreDisplay(first);
    for ([_][]const u8{ "ab", "c", "\r" }) |expected| {
        var item = (try client.nextDisplay()).?;
        try client.mergePendingText(&item);
        try testing.expectEqualStrings(expected, item.event.text);
        client.restoreDisplay(item);
        var restored = (try client.nextDisplay()).?;
        defer restored.deinit();
        try testing.expectEqualStrings(expected, restored.event.text);
    }
    try testing.expect(!client.displayBuffered());
}

test "page allocation failure leaves the merged prefix and cursor independently retryable" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    var faults = std.testing.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
    try client.pending.append(a, try session_client.ownEvent(faults.allocator(), 1, .{ .text = "a" }));
    try client.pending.append(a, try session_client.ownEvent(a, 1, .{ .text = "b" }));
    const suffix: [256]u8 = @splat('c');
    try client.pending.append(a, try session_client.ownEvent(a, 1, .{ .text = &suffix }));
    var first = (try client.nextDisplay()).?;
    defer first.deinit();
    faults.fail_index = faults.alloc_index + 1;
    try testing.expectError(error.OutOfMemory, client.mergePendingText(&first));
    try testing.expectEqualStrings("ab", first.event.text);
    try testing.expectEqual(1, client.pendingItems().len);
    faults.fail_index = std.math.maxInt(usize);
    try client.mergePendingText(&first);
    try testing.expectEqualStrings("ab" ++ suffix, first.event.text);
    try testing.expect(!client.displayBuffered());
}

test "a masked pending effort settles without repainting the unchanged capability notice" {
    var pair = try pairOf(testing.allocator);
    defer pair.deinit();
    const client = pair.client;
    const notice = "\"settings_notice\":{\"id\":1,\"kind\":\"capability_pending\",\"text\":\"unknown\"}";
    try adoptTestSettings(client, "{" ++ notice ++ ",\"pending_effort\":\"medium\"}");
    const rev = client.configuration_revision;
    try testing.expect(client.pubcfg.pending_effort != null);
    try adoptTestSettings(client, "{" ++ notice ++ ",\"pending_effort\":null}");
    try testing.expect(client.pubcfg.pending_effort == null);
    try testing.expectEqual(rev, client.configuration_revision);
    try adoptTestSettings(client, "{\"pending_effort\":null}");
    try testing.expectEqual(rev + 1, client.configuration_revision);
    try adoptTestSettings(client, "{\"pending_effort\":\"medium\"}");
    try testing.expectEqual(rev + 2, client.configuration_revision);
}

test "small and oversized watch pages retain independent display bytes across consecutive decodes" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    var watch = try TestWatch.start(client, 0);
    defer watch.peer.close();
    try watch.baseline(0, "");
    const large: [16384]u8 = @splat('x');
    var owned: [3]session_client.Item = undefined;
    var count: usize = 0;
    defer for (owned[0..count]) |*item| item.deinit();
    const texts = [_][]const u8{ "short", &large, "next" };
    for (texts, 0..) |text, i| {
        const page = try readyPage(a, i, i + 1, &.{i + 1}, text);
        defer a.free(page);
        try watch.deliver(page);
        try testing.expectEqual(@as(usize, 1), client.pending.items.len);
        owned[i] = client.pending.orderedRemove(0);
        count += 1;
    }
    for (owned, texts) |item, text| try testing.expectEqualStrings(text, item.event.text);
}
