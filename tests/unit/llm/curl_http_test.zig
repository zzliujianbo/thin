test "route snapshot selects by scheme, ignores CGI HTTP_PROXY, and clones only selected fields" {
    const t = std.testing;
    var env = Env.init(t.allocator);
    defer env.deinit();
    try env.put("HTTPS_PROXY", "http://upper.test");
    try env.put("https_proxy", "http://lower.test");
    try env.put("HTTP_PROXY", "http://header.test");
    try env.put("ALL_PROXY", "http://unused.test");
    try env.put("REQUEST_METHOD", "GET");
    try env.put("NO_PROXY", "localhost");
    try env.put("CURL_CA_BUNDLE", "/owned/ca");
    try t.expect(systemProxy(&env, "http://example.test") == null);
    var owner = try Client.initModel(t.allocator, t.io, &env, "https://example.test", null, true);
    var clone = owner.cloneRoute(t.allocator, t.io) catch |err| {
        owner.deinit();
        return err;
    };
    owner.deinit();
    defer clone.deinit();
    try env.put("https_proxy", "http://name:secret@example.test");
    try t.expectError(error.InvalidProxyEnvironment, Client.initModel(t.allocator, t.io, &env, "https://example.test", null, true));
    try t.expectEqualStrings("http://lower.test", clone.route.proxy_url.?);
    try t.expectEqualStrings("localhost", clone.route.no_proxy.?);
    try t.expectEqualStrings("/owned/ca", clone.route.ca_bundle.?);
    var direct = try Client.initModel(t.allocator, t.io, &env, "https://example.test", null, false);
    defer direct.deinit();
    try t.expect(direct.route.proxy_url == null and direct.route.no_proxy == null);
    var listed = try Client.initModel(t.allocator, t.io, &env, "https://example.test", "http://listed.test", true);
    defer listed.deinit();
    try t.expectEqualStrings("http://listed.test", listed.route.proxy_url.?);
    try t.expect(listed.route.no_proxy == null);
}

test "empty CA override uses default trust without changing route" {
    const t = std.testing;
    var env = Env.init(t.allocator);
    defer env.deinit();
    try env.put("CURL_CA_BUNDLE", "");
    try env.put("https_proxy", "http://proxy.test");
    for ([_][]const u8{ "http://plain.test", "https://secure.test" }, 0..) |base, i| {
        var route = try selectRoute(t.allocator, &env, base, null, true);
        defer freeRoute(t.allocator, &route);
        try t.expect(route.ca_bundle == null);
        if (i == 0) try t.expect(route.proxy_url == null) else try t.expectEqualStrings("http://proxy.test", route.proxy_url.?);
    }
    try env.put("CURL_CA_BUNDLE", "invalid\npath");
    try t.expectError(error.InvalidProxyEnvironment, selectRoute(t.allocator, &env, "https://secure.test", null, true));
}

test "only completed OAuth token responses win over late cancellation or deadline" {
    const t = std.testing;
    const head = StreamHead{ .status = 200, .is_sse = false };
    for ([_]bool{ false, true }) |canceled| {
        var cancel: protocol.Cancellation = .{};
        if (canceled) cancel.cancel();
        const expected = if (canceled) error.Canceled else error.Timeout;
        var buffer = Buffer{ .a = t.allocator, .policy = .oauth_tokens, .io = t.io, .cancel = &cancel, .start = std.Io.Clock.awake.now(t.io), .timeout_ms = 0 };
        defer buffer.bytes.deinit(t.allocator);
        // The callback still observes this state for an in-flight token POST.
        try t.expectError(expected, Buffer.check(&buffer));
        for ([_]Buffer.Policy{ .ordinary, .metadata }) |policy| {
            buffer.policy = policy;
            try buffer.bytes.appendSlice(t.allocator, "ordinary-body");
            try t.expectError(expected, buffer.finish(head));
        }
        buffer.policy = .oauth_tokens;
        try t.expectError(expected, buffer.finish(.{ .status = 400, .is_sse = false }));
        try buffer.bytes.appendSlice(t.allocator, "token-body");
        const response = try buffer.finish(head);
        defer response.deinit(t.allocator);
        try t.expectEqualStrings("token-body", response.body);
    }
}

test "auxiliary route copies release partial ownership on allocation failure" {
    const Case = struct {
        fn run(a: Allocator) !void {
            var route = try copyRoute(a, .{ .proxy_url = "http://owned.test", .no_proxy = "localhost", .ca_bundle = "/trust" });
            defer freeRoute(a, &route);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Case.run, .{});
}

test "buffered HTTPS rejects invalid endpoints headers and oversized requests without opening transport" {
    const t = std.testing;
    var env = Env.init(t.allocator);
    defer env.deinit();
    var client = try Client.initModel(t.allocator, t.io, &env, "https://example.invalid", null, false);
    defer client.deinit();
    var cancel: protocol.Cancellation = .{};
    for ([_][]const u8{ "http://example.invalid", "ftp://example.invalid", "https://u:p@example.invalid/path", "https://example.invalid/#fragment", "https://example.invalid/\r\nx" }) |url|
        try t.expectError(error.InvalidUrl, client.request(t.allocator, url, &.{}, null, 1000, 0, &cancel));
    try t.expectError(error.InvalidUrl, client.oauthTokenPost(t.allocator, "http://example.invalid/token", &.{}, "form", 1000, 0, &cancel));
    const url = "https://example.invalid?version=1";
    for ([_]std.http.Header{ .{ .name = "Host", .value = "other" }, .{ .name = "Content-Length", .value = "0" }, .{ .name = "Authorization", .value = "a\r\nb" } }) |header|
        try t.expectError(error.InvalidHeader, client.request(t.allocator, url, &.{header}, null, 1000, 0, &cancel));
    const large = try t.allocator.alloc(u8, 1024 * 1024 + 1);
    defer t.allocator.free(large);
    try t.expectError(error.InvalidPayload, client.request(t.allocator, url, &.{}, large, 1000, 0, &cancel));
    cancel.cancel();
    try t.expectError(error.Canceled, client.request(t.allocator, url, &.{}, null, 1000, 0, &cancel));
    try t.expectError(error.Canceled, client.oauthTokenPost(t.allocator, url, &.{}, "form", 1000, 0, &cancel));
    try t.expect(client.last_curl_code == null);
}
