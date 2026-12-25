test "proxy endpoint mutation is strict, epoch-bound and publishes only on success" {
    const a = std.testing.allocator;
    var fixture_host: TestHost = .{};
    const host = try fixture_host.open(.daemon);
    defer fixture_host.deinit();
    {
        const attached = try dispatchJson(host, a, "{\"v\":21,\"id\":1,\"op\":\"attach\",\"write\":true}", 7);
        defer a.free(attached);
        try std.testing.expect(std.mem.indexOf(u8, attached, "\"epoch\":1") != null);
    }

    const session_ctx: *anyopaque = @ptrCast(&host.session);
    var sink = ProxyAddressSink{};

    // A full IPv6 endpoint reaches the owner verbatim; a successful save also
    // republishes the session connection, so the test fake must disappear.
    {
        // Capture the real session connection before the fake view is installed
        // so the fake falls back to the live projection, then hand the same
        // connection back once this scope leaves.
        host.refreshConnection();
        var proxy = ProxyViewSink{
            .view = .{
                .prev_fn = host.connection.current_fn,
                .prev_context = host.connection.context,
                .configured = true,
                .names = &.{},
                .address = "stale.invalid",
                .port = 9,
            },
            .sink = &sink,
        };
        host.connection.current_fn = ProxyViewSink.current;
        host.connection.context = &proxy;
        host.connection.proxy_address_fn = ProxyViewSink.set;
        defer host.refreshConnection();
        const frame = try dispatchJson(host, a, "{\"v\":21,\"id\":2,\"op\":\"proxy_address\",\"epoch\":1,\"value\":\"[2001:db8::1]:8080\"}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"ok\":true") != null);
        try std.testing.expectEqual(@as(usize, 1), sink.calls);
        try std.testing.expectEqualStrings("[2001:db8::1]:8080", sink.recorded());
        try std.testing.expect(host.connection.context == session_ctx);
    }

    // An empty value is a real clear and still reaches the owner callback.
    {
        host.connection.proxy_address_fn = ProxyAddressSink.set;
        host.connection.context = &sink;
        const frame = try dispatchJson(host, a, "{\"v\":21,\"id\":3,\"op\":\"proxy_address\",\"epoch\":1,\"value\":\"\"}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"ok\":true") != null);
        try std.testing.expectEqual(@as(usize, 2), sink.calls);
        try std.testing.expectEqualStrings("", sink.recorded());
    }

    // Every malformed or loose shape is rejected before the callback.
    host.connection.proxy_address_fn = ProxyAddressSink.set;
    host.connection.context = &sink;
    for ([_][]const u8{
        "{\"v\":21,\"id\":4,\"op\":\"proxy_address\",\"epoch\":1}",
        "{\"v\":21,\"id\":5,\"op\":\"proxy_address\",\"epoch\":1,\"value\":null}",
        "{\"v\":21,\"id\":6,\"op\":\"proxy_address\",\"epoch\":1,\"value\":8080}",
        "{\"v\":21,\"id\":7,\"op\":\"proxy_address\",\"epoch\":1,\"value\":\"2001:db8::1\"}",
        "{\"v\":21,\"id\":8,\"op\":\"proxy_address\",\"epoch\":1,\"value\":\"host:0\"}",
        "{\"v\":21,\"id\":9,\"op\":\"proxy_address\",\"epoch\":1,\"value\":\"host:70000\"}",
        "{\"v\":21,\"id\":10,\"op\":\"proxy_address\",\"epoch\":1,\"value\":\"user@host:8080\"}",
        "{\"v\":21,\"id\":11,\"op\":\"proxy_address\",\"epoch\":1,\"value\":\"http://host:8080\"}",
    }) |json| {
        const frame = try dispatchJson(host, a, json, 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"ok\":false") != null);
        try std.testing.expect(std.mem.indexOf(u8, frame, "unsupported") == null);
        try std.testing.expectEqual(@as(usize, 2), sink.calls);
    }
    {
        var long_value: [cfg.max_proxy_endpoint_bytes + 1]u8 = undefined;
        @memset(&long_value, 'a');
        const too_long = try std.fmt.allocPrint(a, "{{\"v\":21,\"id\":12,\"op\":\"proxy_address\",\"epoch\":1,\"value\":\"{s}\"}}", .{long_value[0..]});
        defer a.free(too_long);
        const frame = try dispatchJson(host, a, too_long, 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "input_too_large") != null);
        try std.testing.expectEqual(@as(usize, 2), sink.calls);
    }

    // Socket and epoch binding, then the idle guard: none reach the callback.
    {
        const stale = try dispatchJson(host, a, "{\"v\":21,\"id\":13,\"op\":\"proxy_address\",\"epoch\":9,\"value\":\"host:8080\"}", 7);
        defer a.free(stale);
        try std.testing.expect(std.mem.indexOf(u8, stale, "stale_control") != null);
    }
    {
        const foreign = try dispatchJson(host, a, "{\"v\":21,\"id\":14,\"op\":\"proxy_address\",\"epoch\":1,\"value\":\"host:8080\"}", 8);
        defer a.free(foreign);
        try std.testing.expect(std.mem.indexOf(u8, foreign, "stale_control") != null);
    }
    {
        host.reset_failed = error.ResetFailed;
        defer host.reset_failed = null;
        const busy = try dispatchJson(host, a, "{\"v\":21,\"id\":15,\"op\":\"proxy_address\",\"epoch\":1,\"value\":\"host:8080\"}", 7);
        defer a.free(busy);
        try std.testing.expect(std.mem.indexOf(u8, busy, "busy") != null);
    }
    try std.testing.expectEqual(@as(usize, 2), sink.calls);

    // A failed owner save returns an error and must NOT republish the settings
    // projection: the installed view survives exactly as it was.
    {
        host.refreshConnection();
        var proxy = ProxyViewSink{
            .view = .{
                .prev_fn = host.connection.current_fn,
                .prev_context = host.connection.context,
                .configured = true,
                .names = &.{},
                .address = "old.invalid",
                .port = 1,
            },
            .sink = &sink,
        };
        host.connection.current_fn = ProxyViewSink.current;
        host.connection.context = &proxy;
        host.connection.proxy_address_fn = ProxyViewSink.set;
        sink.fail = true;
        defer sink.fail = false;
        defer host.refreshConnection();
        const frame = try dispatchJson(host, a, "{\"v\":21,\"id\":16,\"op\":\"proxy_address\",\"epoch\":1,\"value\":\"host:8080\"}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"ok\":false") != null);
        try std.testing.expectEqual(@as(usize, 3), sink.calls);
        try std.testing.expect(host.connection.context == @as(*anyopaque, @ptrCast(&proxy)));
    }

    // Without an owner callback the op is unsupported, never silently accepted.
    {
        host.connection.context = session_ctx;
        host.connection.proxy_address_fn = null;
        const frame = try dispatchJson(host, a, "{\"v\":21,\"id\":17,\"op\":\"proxy_address\",\"epoch\":1,\"value\":\"host:8080\"}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "unsupported") != null);
        try std.testing.expectEqual(@as(usize, 3), sink.calls);
    }
}
test "settings reply publishes the proxy allowlist without addresses or secrets" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const project = sandbox.path();

    const id = try ids.generate(io);
    const host = try SessionHost.init(a, io, &sandbox.env, .{ .project = project, .id = id, .owner = .daemon });
    defer host.deinit();

    const names = [_][]const u8{ "opencode-go/deepseek-v3", "deepseek/deepseek-chat" };
    var fake = FakeProxyView{
        .prev_fn = host.connection.current_fn,
        .prev_context = host.connection.context,
        .configured = true,
        .names = &names,
        .address = "2001:db8::1",
        .port = 8443,
    };
    {
        host.connection.current_fn = FakeProxyView.current;
        host.connection.context = &fake;
        defer {
            host.connection.current_fn = fake.prev_fn;
            host.connection.context = fake.prev_context;
        }
        const frame = try dispatchJson(host, a, "{\"v\":21,\"id\":20,\"op\":\"settings\"}", 7);
        defer a.free(frame);
        var doc = try parseWholeReply(a, frame);
        defer doc.deinit();
        const root = doc.value.object;
        try std.testing.expectEqual(true, root.get("proxy_configured").?.bool);
        // Only the non-secret host/port pair is published: no scheme, path,
        // credentials or headers, and a full IPv6 address stays verbatim.
        try std.testing.expectEqualStrings("2001:db8::1", root.get("proxy_address").?.string);
        try std.testing.expectEqual(@as(i64, 8443), root.get("proxy_port").?.integer);
        const list = root.get("proxy_models").?.array;
        try std.testing.expectEqual(names.len, list.items.len);
        try std.testing.expectEqualStrings(names[0], list.items[0].string);
        try std.testing.expectEqualStrings(names[1], list.items[1].string);
        try std.testing.expectEqual(false, root.get("proxy_models_truncated").?.bool);
        // A model id is projected verbatim: no endpoint, host or credential.
        for (list.items) |entry| {
            try std.testing.expect(std.mem.indexOf(u8, entry.string, "://") == null);
            try std.testing.expect(std.mem.indexOf(u8, entry.string, "@") == null);
        }
        for ([_][]const u8{ "\"key\"", "api_key", "credential", "sk-" }) |needle| {
            try std.testing.expect(std.mem.indexOf(u8, frame, needle) == null);
        }
    }

    // The catalog bound is reported, not silently truncated.
    var many: [257][]const u8 = undefined;
    for (&many) |*entry| entry.* = "p/m";
    fake.names = &many;
    fake.configured = true;
    {
        host.connection.current_fn = FakeProxyView.current;
        host.connection.context = &fake;
        defer {
            host.connection.current_fn = fake.prev_fn;
            host.connection.context = fake.prev_context;
        }
        const frame = try dispatchJson(host, a, "{\"v\":21,\"id\":21,\"op\":\"settings\"}", 7);
        defer a.free(frame);
        var doc = try parseWholeReply(a, frame);
        defer doc.deinit();
        const root = doc.value.object;
        try std.testing.expectEqual(many.len, root.get("proxy_models").?.array.items.len);
        for (root.get("proxy_models").?.array.items) |entry| try std.testing.expectEqualStrings("p/m", entry.string);
        try std.testing.expectEqual(false, root.get("proxy_models_truncated").?.bool);
    }

    // The real projection stays unconfigured with a real empty array.
    {
        const frame = try dispatchJson(host, a, "{\"v\":21,\"id\":22,\"op\":\"settings\"}", 7);
        defer a.free(frame);
        var doc = try parseWholeReply(a, frame);
        defer doc.deinit();
        const root = doc.value.object;
        try std.testing.expectEqual(false, root.get("proxy_configured").?.bool);
        try std.testing.expect(root.get("proxy_address").? == .null);
        try std.testing.expectEqual(@as(i64, 0), root.get("proxy_port").?.integer);
        try std.testing.expectEqual(@as(usize, 0), root.get("proxy_models").?.array.items.len);
    }
}
test "settings reply is one parseable JSON object with complete array elements" {
    const a = std.testing.allocator;
    var fixture_host: TestHost = .{};
    const host = try fixture_host.open(.daemon);
    defer fixture_host.deinit();

    const models = [_]cfg.Model{
        .{ .name = "fake-one", .context_tokens = 32_000, .output_tokens = 4_000 },
        .{ .name = "fake-two", .context_tokens = 64_000 },
    };
    const model_providers = [_]tui.ModelProvider{
        .{ .name = "fake-login" },
        .{ .name = "fake-proxy", .allow_custom = true },
    };
    // off | low | high: three levels, so the array needs two separators.
    const levels: activity.EffortSet = .{ .mask = 1 | 4 | 16 };

    var fake = FakeCatalogView{
        .prev_fn = host.connection.current_fn,
        .prev_context = host.connection.context,
        .models = &models,
        .providers = &model_providers,
        .levels = levels,
    };
    defer {
        host.connection.current_fn = fake.prev_fn;
        host.connection.context = fake.prev_context;
    }
    host.connection.current_fn = FakeCatalogView.current;
    host.connection.context = &fake;

    const frame = try dispatchJson(host, a, "{\"v\":21,\"id\":50,\"op\":\"settings\"}", 7);
    defer a.free(frame);

    var doc = try parseWholeReply(a, frame);
    defer doc.deinit();
    const root = doc.value.object;
    try std.testing.expectEqual(true, root.get("ok").?.bool);

    const allowed_json = root.get("allowed_providers").?.array;
    try std.testing.expectEqual(@as(usize, 6), allowed_json.items.len);
    try std.testing.expectEqualStrings("deepseek", allowed_json.items[0].string);
    try std.testing.expectEqualStrings("opencode-zen", allowed_json.items[1].string);
    try std.testing.expectEqualStrings("opencode-go", allowed_json.items[2].string);
    try std.testing.expectEqualStrings("openai", allowed_json.items[3].string);
    try std.testing.expectEqualStrings("openrouter", allowed_json.items[4].string);
    try std.testing.expectEqualStrings("bailian", allowed_json.items[5].string);

    const levels_json = root.get("effort_levels").?.array;
    try std.testing.expectEqual(@as(usize, 3), levels_json.items.len);
    try std.testing.expectEqualStrings("off", levels_json.items[0].string);
    try std.testing.expectEqualStrings("high", levels_json.items[2].string);

    const providers_json = root.get("providers").?.array;
    try std.testing.expectEqual(model_providers.len, providers_json.items.len);
    try std.testing.expectEqualStrings("fake-login", providers_json.items[0].object.get("name").?.string);
    try std.testing.expectEqual(true, providers_json.items[1].object.get("allow_custom").?.bool);

    for ([_][]const u8{ "models", "image_models" }) |name| {
        const list = root.get(name).?.array;
        try std.testing.expectEqual(models.len, list.items.len);
        try std.testing.expectEqualStrings("fake-one", list.items[0].object.get("name").?.string);
        try std.testing.expectEqualStrings("fake-two", list.items[1].object.get("name").?.string);
    }

    // A catalog reply never carries credential bytes or credential-shaped keys.
    for ([_][]const u8{ "\"key\"", "api_key", "credential", "sk-" }) |needle| {
        try std.testing.expect(std.mem.indexOf(u8, frame, needle) == null);
    }
}

test "watch stamp compares only visible authorization URL bytes" {
    var fixture_host: TestHost = .{};
    const host = try fixture_host.open(.foreground);
    defer fixture_host.deinit();
    var stamp = host.watchStamp();
    stamp.codex.url_len = 1;
    stamp.codex.url[0] = 'a';
    var changed = stamp;
    changed.codex.url[1] = 'b';
    try std.testing.expect(stamp.eql(changed));
    changed.codex.url_len = 2;
    try std.testing.expect(!stamp.eql(changed));
    changed.codex.url_len = 1;
    changed.codex.url[0] = 'x';
    try std.testing.expect(!stamp.eql(changed));
}
