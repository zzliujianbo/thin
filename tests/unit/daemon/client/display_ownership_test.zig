test "decoded display items outlive their wire documents" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    const wire = try a.dupe(u8,
        \\{"t":"assistant","epoch":5,"disp_trunc":true,"canon_complete":false,"blocks":[{"k":"text","v":"answer"},{"k":"reasoning","v":"because"},{"k":"tool_call","id":"call-1","name":"search","args":"q=1","item":"item-1"},{"k":"tool_result","id":"call-1","v":"done","is_error":true,"canceled":true,"trunc":true}]}
    );
    defer a.free(wire);

    // Both the string and object paths release their decoded document before
    // the queued item is consumed. The object path also releases its JSON doc.
    try client.pushEvent(.{ .string = wire });
    {
        var doc = try std.json.parseFromSlice(std.json.Value, a, wire, .{ .allocate = .alloc_always });
        defer doc.deinit();
        try client.pushEvent(doc.value);
    }
    @memset(wire, 0);
    try testing.expectEqual(@as(usize, 2), client.pending.items.len);
    var first = (try Client.pollFn(@ptrCast(client), a)) orelse return error.TestUnexpectedResult;
    defer first.deinit();
    var second = (try Client.pollFn(@ptrCast(client), a)) orelse return error.TestUnexpectedResult;
    defer second.deinit();
    try testing.expectEqual(@as(usize, 0), client.pending.items.len);
    client.loseView();
    for ([_]*const session_client.Item{ &first, &second }) |item| {
        try testing.expectEqual(@as(u64, 5), item.epoch);
        try testing.expect(item.display_truncated);
        try testing.expect(!item.canonical_complete);
        const blocks = item.event.assistant_committed;
        try testing.expectEqual(@as(usize, 4), blocks.len);
        try testing.expectEqualStrings("answer", blocks[0].text);
        try testing.expectEqualStrings("because", blocks[1].reasoning);
        try testing.expectEqualStrings("call-1", blocks[2].tool_call.id);
        try testing.expectEqualStrings("search", blocks[2].tool_call.name);
        try testing.expectEqualStrings("q=1", blocks[2].tool_call.arguments);
        try testing.expectEqualStrings("item-1", blocks[2].tool_call.item_id.?);
        try testing.expectEqualStrings("call-1", blocks[3].tool_result.call_id);
        try testing.expectEqualStrings("done", blocks[3].tool_result.text);
        try testing.expect(blocks[3].tool_result.is_error);
        try testing.expect(blocks[3].tool_result.canceled);
        try testing.expect(blocks[3].tool_result.truncated);
    }
}
test "real host settings reply projects providers flags and pending effort" {
    const a = testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const project_len = try tmp.dir.realPath(io, &path_buffer);
    const project = path_buffer[0..project_len];
    var environ = std.process.Environ.Map.init(a);
    defer environ.deinit();
    try environ.put("HOME", project);

    const host_id = try ids.generate(io);
    const session_host = @import("../app/session_host.zig");
    const host = try session_host.SessionHost.init(a, io, &environ, .{ .project = project, .id = host_id, .owner = .daemon });
    defer host.deinit();

    const models = [_]core_config.Model{
        .{ .name = "native/official-model", .context_tokens = 32_000, .output_tokens = 4_000 },
        .{ .name = "native/disabled-model", .context_tokens = 64_000 },
    };
    const official = [_]bool{ true, false };
    const disabled = [_]bool{ false, true };
    const providers = [_]picker_module.Provider{
        .{ .name = "native", .allow_custom = true },
        .{ .name = "family", .allow_custom = true },
    };
    var view = HostSettingsView{
        .prev_fn = host.connection.current_fn,
        .prev_context = host.connection.context,
        .models = &models,
        .official = &official,
        .disabled = &disabled,
        .providers = &providers,
    };
    defer {
        host.connection.current_fn = view.prev_fn;
        host.connection.context = view.prev_context;
    }
    host.connection.current_fn = HostSettingsView.current;
    host.connection.context = &view;

    // The real owner frame, not a hand-written fixture object.
    var request = try protocol.parseRequest(a, "{\"v\":20,\"id\":60,\"op\":\"settings\"}");
    defer request.deinit();
    const frame = try host.dispatch(a, &request, 7, true);
    defer a.free(frame);
    var doc = try std.json.parseFromSlice(std.json.Value, a, frame, .{});
    defer doc.deinit();
    const object = switch (doc.value) {
        .object => |map| map,
        else => return error.ProtocolError,
    };

    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    try client.adoptSettings(object, .worker);

    // The owner publishes `providers`, so the picker can match model prefixes.
    try std.testing.expectEqual(@as(usize, 2), client.pubcfg.providers.len);
    try std.testing.expectEqualStrings("native", client.pubcfg.providers[0].name);
    try std.testing.expect(client.pubcfg.providers[0].allow_custom);
    try std.testing.expectEqual(@as(usize, 3), settings_model_picker.count(.off, client.pubcfg.models, client.pubcfg.providers, ""));
    try std.testing.expectEqual(@as(usize, 1), settings_model_picker.indexOf(.off, client.pubcfg.models, client.pubcfg.providers, "", "native/official-model"));
    try std.testing.expectEqual(@as(usize, 2), settings_model_picker.indexOf(.off, client.pubcfg.models, client.pubcfg.providers, "", "native/disabled-model"));

    // Both inline flags are index-aligned with the accepted model rows.
    try std.testing.expectEqual(@as(usize, 2), client.pubcfg.context_official.len);
    try std.testing.expectEqual(@as(usize, 2), client.pubcfg.disabled.len);
    for (client.pubcfg.models, 0..) |model, index| {
        if (std.mem.eql(u8, model.name, "native/official-model")) {
            try std.testing.expect(client.pubcfg.context_official[index] and !client.pubcfg.disabled[index]);
            try std.testing.expectEqual(@as(?u32, 4_000), model.output_tokens);
            try std.testing.expectEqual(core_config.ReasoningSource.metadata, model.output_source);
        } else {
            try std.testing.expect(!client.pubcfg.context_official[index] and client.pubcfg.disabled[index]);
            try std.testing.expectEqual(@as(?u32, null), model.output_tokens);
        }
    }

    try std.testing.expectEqual(shared.ReasoningEffort.medium, client.pubcfg.pending_effort.?);

    // The owned UI projection includes every parsed settings field.
    const projection = try client.exportProjection();
    defer projection.deinit();
    const state = projection.state;
    try std.testing.expectEqual(@as(usize, 2), state.models.len);
    try std.testing.expectEqualStrings("native/disabled-model", state.models[1].name);
    try std.testing.expect(state.model_disabled[1] and !state.model_context_official[1]);
    try std.testing.expectEqual(@as(usize, 2), state.model_providers.len);
    try std.testing.expectEqualStrings("native", state.model_providers[0].name);
    try std.testing.expectEqual(shared.ReasoningEffort.medium, state.pending_default_effort.?);

    // The real limits object carries the owner's request/task budgets, so the
    // client keeps them instead of the base defaults the decoder started from.
    const limits_object = switch (object.get("limits") orelse return error.ProtocolError) {
        .object => |map| map,
        else => return error.ProtocolError,
    };
    // A missing field or a wrong type is a protocol failure here, never a
    // silent zero that the real Host settings would otherwise pass.
    const decoded_request_timeout_ms = valueU64(limits_object.get("request_timeout_ms") orelse return error.ProtocolError) orelse return error.ProtocolError;
    const decoded_command_timeout_ms = valueU64(limits_object.get("command_timeout_ms") orelse return error.ProtocolError) orelse return error.ProtocolError;
    try std.testing.expectEqual(@as(u64, client.pubcfg.limits.request_timeout_ms), decoded_request_timeout_ms);
    try std.testing.expectEqual(@as(u64, client.pubcfg.limits.command_timeout_ms), decoded_command_timeout_ms);
    try std.testing.expect(client.pubcfg.limits.request_timeout_ms != 0 and client.pubcfg.limits.command_timeout_ms != 0);

    // Neither the exported selection nor a candidate name borrows from the
    // settings document, even after replacing the entire settings cache.
    try adoptTestSettings(client, "{\"suggestion_model\":null,\"suggestion_models\":[]}");
    try testing.expect(client.pubcfg.suggestion_model == null and client.pubcfg.suggestion_models.len == 0);
    try testing.expectEqualStrings(HostSettingsView.helper, state.suggestion_model.?);
    try testing.expectEqual(@as(usize, 1), state.suggestion_models.len);
    try testing.expectEqualStrings(HostSettingsView.helper, state.suggestion_models[0].name);
    try testing.expectEqual(@as(?u32, 4_000), state.suggestion_models[0].output_tokens);
}
test "limits decode the request and task budgets with the strict u32 rule" {
    const base = core_config.Limits{
        .command_timeout_ms = 1_000,
        .request_timeout_ms = 300_000,
    };
    const Decoder = struct {
        fn limits(text: []const u8, start: core_config.Limits) !core_config.Limits {
            var doc = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, text, .{});
            defer doc.deinit();
            return parseLimits(doc.value, start);
        }
    };

    // Non-default budgets decode next to the limits already handled inline.
    const decoded = try Decoder.limits("{\"request_timeout_ms\":10000,\"command_timeout_ms\":123456}", base);
    try std.testing.expectEqual(@as(u32, 10_000), decoded.request_timeout_ms);
    try std.testing.expectEqual(@as(u32, 123_456), decoded.command_timeout_ms);
    const hidden = try Decoder.limits("{\"show_reported_usage\":false}", base);
    try std.testing.expect(!hidden.show_reported_usage);

    // A larger configured pair is decoded exactly, not clamped by the base.
    const raised = try Decoder.limits("{\"request_timeout_ms\":60000,\"command_timeout_ms\":900000}", base);
    try std.testing.expectEqual(@as(u32, 60_000), raised.request_timeout_ms);
    try std.testing.expectEqual(@as(u32, 900_000), raised.command_timeout_ms);

    // Unparsable text, null, and a negative number keep the inherited values.
    const junk = try Decoder.limits("{\"request_timeout_ms\":\"abc\",\"command_timeout_ms\":null}", base);
    try std.testing.expectEqual(@as(u32, 300_000), junk.request_timeout_ms);
    try std.testing.expectEqual(@as(u32, 1_000), junk.command_timeout_ms);
    const negative = try Decoder.limits("{\"request_timeout_ms\":-1,\"command_timeout_ms\":-1}", base);
    try std.testing.expectEqual(@as(u32, 300_000), negative.request_timeout_ms);
    try std.testing.expectEqual(@as(u32, 1_000), negative.command_timeout_ms);

    // A non-object limits value leaves every field at its base value.
    const missing = try Decoder.limits("null", base);
    try std.testing.expectEqual(@as(u32, 300_000), missing.request_timeout_ms);
    try std.testing.expectEqual(@as(u32, 1_000), missing.command_timeout_ms);
}
test "accepted submit protects its echo and input history from an already staged baseline" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;

    var watch = try TestWatch.start(client, 0);
    defer watch.peer.close();
    const context = try protocol.encodeEvent(a, .{ .context_snapshot = .{ .tokens = 0, .limit = 32768 } });
    defer a.free(context);
    try watch.baseline(0, context);
    try testing.expect(client.pending.items[0].history_display_reset and client.pending.items[0].history_reset);

    try pair.reply(client.next_req + 1, "\"accepted\":true,\"duplicate\":false,\"task\":1,\"through\":1");
    try Client.submitFn(@ptrCast(client), client.epoch, .prompt, "first prompt");
    var item = (try client.nextDisplay()).?;
    defer item.deinit();
    try testing.expect(item.history_replay and item.event == .context_snapshot);
    try testing.expect(!item.history_display_reset and !item.history_reset);
    try testing.expectEqual(@as(u64, 0), client.cursor);

    // A later authoritative baseline must still reconstruct the conversation.
    var fresh = try TestWatch.start(client, 1);
    defer fresh.peer.close();
    const user = try protocol.encodeEvent(a, .{ .user_committed = .{ .id = 1, .text = "first prompt" } });
    defer a.free(user);
    try fresh.baseline(1, user);
    try testing.expect(client.pending.items[0].history_display_reset and client.pending.items[0].history_reset);
}

test "fresh watch baseline resets owned history and ordered deltas resume at its cutoff" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;

    var watch = try TestWatch.start(client, 42);
    defer watch.peer.close();
    try testing.expect(client.need_history and client.pending.items.len == 0);

    const user = try protocol.encodeEvent(a, .{ .user_committed = .{ .id = 1, .text = "hello" } });
    defer a.free(user);
    const assistant = try protocol.encodeEvent(a, .{ .assistant_committed = &.{.{ .text = "hi" }} });
    defer a.free(assistant);
    const permission = try protocol.encodeEvent(a, .{ .permission = .{ .id = 9, .tool_name = "bash", .description = "run" } });
    defer a.free(permission);
    const history = try std.fmt.allocPrint(a, "{s},{s},{s}", .{ user, assistant, permission });
    defer a.free(history);
    try watch.baseline(42, history);
    try testing.expect(!client.need_history);
    try std.testing.expectEqual(@as(u64, 42), client.cursor);
    try std.testing.expectEqual(@as(usize, 3), client.pending.items.len);
    // A snapshot page is local replay metadata: the whole page is marked and
    // only its first item announces the reset.
    try std.testing.expect(client.pending.items[0].history_replay);
    try std.testing.expect(client.pending.items[0].history_reset);
    try std.testing.expect(client.pending.items[1].history_replay and !client.pending.items[1].history_reset);
    try std.testing.expect(client.pending.items[2].history_replay and !client.pending.items[2].history_reset);

    var first = client.pending.orderedRemove(0);
    defer first.deinit();
    try std.testing.expectEqual(@as(u64, 5), first.epoch);
    // Moving the owned item preserves its local history metadata.
    try std.testing.expect(first.history_replay and first.history_reset);
    try std.testing.expectEqualStrings("hello", first.event.user_committed.text);
    var second = client.pending.orderedRemove(0);
    defer second.deinit();
    try std.testing.expectEqualStrings("hi", second.event.assistant_committed[0].text);
    var third = client.pending.orderedRemove(0);
    defer third.deinit();
    try std.testing.expectEqualStrings("run", third.event.permission.description);
    try std.testing.expect(third.event.permission.interrupt == null);

    const page = try readyPage(a, 42, 43, &.{43}, "more");
    defer a.free(page);
    try watch.deliver(page);
    try testing.expectEqual(@as(u64, 43), client.pending.items[0].delivery_sequence);
    try expectNoFrame(&pair);
    try std.testing.expectEqual(@as(u64, 43), client.cursor);
    try std.testing.expectEqual(@as(usize, 1), client.pending.items.len);
    try std.testing.expectEqualStrings("more", client.pending.items[0].event.text);
    // A live delta is display-only: it must never enter input history.
    try std.testing.expect(!client.pending.items[0].history_replay);
    try std.testing.expect(!client.pending.items[0].history_reset);
}
test "a watch baseline preserves codec provenance and an empty replacement marks nothing" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;

    // Codec provenance (truncation, incomplete canonical list) travels beside
    // the local history markers instead of replacing them.
    const clipped = try protocol.encodeEventMeta(a, .{ .text = "partial" }, .{ .epoch = 5, .truncated = true, .canonical_complete = false });
    defer a.free(clipped);
    var watch = try TestWatch.start(client, 12);
    defer watch.peer.close();
    try watch.baseline(12, clipped);
    try std.testing.expectEqual(@as(usize, 1), client.pending.items.len);
    try std.testing.expect(client.pending.items[0].history_replay);
    try std.testing.expect(client.pending.items[0].history_reset);
    try std.testing.expect(client.pending.items[0].display_truncated);
    try std.testing.expect(!client.pending.items[0].canonical_complete);

    // An empty page replaces the queue and fabricates no content event; the UI
    // already resets on the epoch switch, so nothing needs a fake "reset" item.
    var replacement = try TestWatch.start(client, 13);
    defer replacement.peer.close();
    try replacement.baseline(13, "");
    try std.testing.expectEqual(@as(u64, 13), client.cursor);
    try std.testing.expectEqual(@as(usize, 0), client.pending.items.len);
}
test "a malformed watch baseline does not partially publish and a fresh watch can replay it" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;

    // A known resume point: a broken page must not move it forward.
    client.cursor = 7;
    const user = try protocol.encodeEvent(a, .{ .user_committed = .{ .id = 1, .text = "kept" } });
    defer a.free(user);
    // The valid entry decodes first, then a numeric entry is rejected by
    // `pushEvent`: the earlier decoded item is already sitting in the queue.
    var watch = try TestWatch.start(client, 11);
    defer watch.peer.close();
    const broken = try std.fmt.allocPrint(a, "{s},7", .{user});
    defer a.free(broken);
    try testing.expectError(error.ProtocolError, watch.baseline(11, broken));
    try testing.expect(client.need_history and !client.cache.valid);
    try std.testing.expectEqual(@as(usize, 0), client.pending.items.len);
    try std.testing.expectEqual(@as(u64, 7), client.cursor);

    // The same page, now whole, replays from scratch and marks its first item.
    var replacement = try TestWatch.start(client, 11);
    defer replacement.peer.close();
    try replacement.baseline(11, user);
    try std.testing.expectEqual(@as(u64, 11), client.cursor);
    try std.testing.expectEqual(@as(usize, 1), client.pending.items.len);
    try std.testing.expect(client.pending.items[0].history_replay);
    try std.testing.expect(client.pending.items[0].history_reset);
    try std.testing.expectEqualStrings("kept", client.pending.items[0].event.user_committed.text);
}
test "suggestion model save owns the reference and sends only the independent helper operation" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    var draft = "helper/nested/name".*;
    const owned = try remote_action.Owned.create(a, 1, 1, client.epoch, .{ .suggestion_model = .{ .model = &draft } });
    defer owned.deinit();
    @memset(&draft, 'x');
    const old = suggestion.View{ .generation = 1, .status = .ready, .text = .from("previous offer") };
    client.cache.suggestion = old;
    const first_stamp = client.suggestion_fence.load(.acquire);
    for ([_]remote_action.Action{ owned.action, .{ .suggestion_model = .off } }, 0..) |action, index| {
        const id = pair.nextId();
        try pair.reply(id, if (index == 0) "\"suggestion_floor\":2" else "\"suggestion_floor\":3");
        try pair.reply(id + 1, if (index == 0) "\"model\":\"primary\",\"suggestion_model\":\"helper/nested/name\"" else "\"model\":\"primary\",\"suggestion_model\":null");
        _ = try client.perform(client.epoch, action);
        var mutation = try readFrameJson(&pair, a);
        defer mutation.deinit();
        const body = mutation.value.object;
        try testing.expectEqualStrings("suggestion_model", body.get("op").?.string);
        try testing.expectEqual(@as(i64, 5), body.get("epoch").?.integer);
        try testing.expectEqual(index == 1, body.get("off").?.bool);
        if (index == 0) {
            try testing.expectEqualStrings("helper/nested/name", body.get("name").?.string);
            try testing.expectEqualStrings("helper/nested/name", client.state.suggestion_model.?);
        } else try testing.expect(body.get("name") == null and client.state.suggestion_model == null);
        try testing.expectEqualStrings("primary", client.state.model);
        try testing.expect(client.state.image_model == null);
        var refresh = try readFrameJson(&pair, a);
        defer refresh.deinit();
        try testing.expectEqualStrings("settings", refresh.value.object.get("op").?.string);
    }
    try testing.expect(client.suggestion_fence.load(.acquire) != first_stamp);
    try testing.expectEqualDeep(suggestion.View{ .generation = 3 }, client.cache.suggestion);
    const newer: suggestion.View = .{ .generation = 4, .status = .ready, .text = .from("new offer") };
    client.session = "0123456789abcdef0123456789abcdef".*;
    for ([_]suggestion.View{ old, .{ .generation = 2, .status = .channel_unavailable }, newer }) |hint| {
        var out = protocol.Out.init(a);
        defer out.deinit();
        try out.ok(1);
        try protocol.encodeSnapshot(&out, .{ .session = client.session.?, .owner = .foreground, .project = "/p", .epoch = client.epoch, .suggestion = hint });
        const bytes = try out.finish();
        defer a.free(bytes);
        var page = try parseObject(a, bytes);
        defer page.deinit();
        try client.adoptSnapshotMode(&page, true);
        try testing.expectEqualDeep(if (hint.generation > 3) newer else suggestion.View{ .generation = 3 }, client.cache.suggestion);
    }
    const stamp = client.suggestion_fence.load(.acquire);
    try pair.replyErrorNamed(pair.nextId(), "invalid_input", "UnknownSuggestionModel");
    try testing.expectError(error.UnknownSuggestionModel, client.perform(client.epoch, owned.action));
    try testing.expectEqual(stamp, client.suggestion_fence.load(.acquire));
    try testing.expectEqualDeep(newer, client.cache.suggestion);
    try testing.expect(client.state.suggestion_model == null);
}

test "proxy allowlist mutation carries the exact model id and publishes an owned list" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;

    // The mutation frame and the settings refresh the adapter sends right after
    // it are both queued before the call reads them.
    try pair.reply(1, "\"note\":0");
    try pair.reply(2, "\"proxy_configured\":true,\"proxy_models\":[\"opencode-go/deepseek-v3\",\"deepseek/deepseek-chat\"],\"proxy_models_truncated\":false");
    try Client.proxyFn(@ptrCast(client), "opencode-go/deepseek-v3", true);

    var mutation = try readFrameJson(&pair, a);
    defer mutation.deinit();
    const root = mutation.value.object;
    try std.testing.expectEqualStrings("proxy_model", root.get("op").?.string);
    try std.testing.expectEqual(@as(i64, 5), root.get("epoch").?.integer);
    try std.testing.expectEqualStrings("opencode-go/deepseek-v3", root.get("name").?.string);
    try std.testing.expectEqual(true, root.get("enabled").?.bool);

    var refresh = try readFrameJson(&pair, a);
    defer refresh.deinit();
    try std.testing.expectEqualStrings("settings", refresh.value.object.get("op").?.string);

    // The published projection owns exact copies of the bounded name list.
    try std.testing.expect(client.state.proxy_configured);
    try std.testing.expectEqual(@as(usize, 2), client.state.proxy_models.len);
    try std.testing.expectEqualStrings("opencode-go/deepseek-v3", client.state.proxy_models[0]);
    try std.testing.expectEqualStrings("deepseek/deepseek-chat", client.state.proxy_models[1]);
}
