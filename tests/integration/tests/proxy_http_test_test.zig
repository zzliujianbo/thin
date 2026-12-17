test "proxy: auxiliary HTTPS methods, TLS, complete bounded bodies and post-arrival cancellation" {
    const Case = enum { get, form, empty, redirect, length_over, chunked_over, incomplete, cancel, wrong_ca, hostname };
    var backend = Io.Threaded.init(t.allocator, .{ .concurrent_limit = .limited(4) });
    defer backend.deinit();
    const io = backend.io();
    const get_headers = [_]std.http.Header{
        .{ .name = "Authorization", .value = "Bearer fixture-aux-token" },
        .{ .name = "ChatGPT-Account-Id", .value = "fixture-account" },
        .{ .name = "Accept", .value = "application/json" },
    };
    const form_headers = [_]std.http.Header{.{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" }};
    const proxy = try origin("THIN_AUX_PROXY", "http", "127.0.0.1");
    for ([_]bool{ false, true }) |proxied| for (std.enums.values(Case)) |case| {
        const base = if (case == .hostname) try origin("THIN_PROXY_MISMATCH", "https", "localhost") else try origin("THIN_PROXY_HTTPS", "https", "127.0.0.1");
        const url = try std.fmt.allocPrint(t.allocator, "{s}/aux/{s}/{s}{s}", .{ base, if (proxied) "proxy" else "direct", @tagName(case), if (case == .get) "?client_id=fixture%2Fid&v=2" else "" });
        defer t.allocator.free(url);
        var env = try transportEnv(t.allocator, case != .wrong_ca);
        defer env.deinit();
        var client = try AuxClient.initModel(t.allocator, io, &env, base, if (proxied) proxy else null, false);
        defer client.deinit();
        var cancel = p.Cancellation{};
        const payload: ?[]const u8 = switch (case) {
            .get, .wrong_ca, .hostname => null,
            .empty => "",
            else => "code=fixture%2Bcode&scope=a+b",
        };
        const limit: usize = if (case == .empty) 0 else 4;
        const headers: []const std.http.Header = if (payload == null) &get_headers else &form_headers;
        var waiter = if (case == .cancel) try Io.concurrent(io, cancelOnArrival, .{ io, try envValue(if (proxied) "THIN_AUX_CANCEL_PROXY" else "THIN_AUX_CANCEL_DIRECT"), &cancel }) else null;
        const result = client.request(t.allocator, url, headers, payload, 5000, limit, &cancel);
        if (waiter) |*f| try f.await(io);
        switch (case) {
            .get, .form, .empty, .redirect => {
                const response = try result;
                defer response.deinit(t.allocator);
                try t.expectEqual(@as(u16, if (case == .redirect) 307 else if (case == .empty) 204 else 200), response.status);
                try t.expectEqualStrings(if (case == .empty) "" else "\n200", response.body);
            },
            .length_over, .chunked_over => try t.expectError(error.CurlResponseTooLarge, result),
            .cancel => try t.expectError(error.Canceled, result),
            .wrong_ca, .hostname, .incomplete => {
                try t.expectError(error.CurlTransport, result);
                // PEER_FAILED_VERIFICATION vs PARTIAL_FILE: a valid-looking
                // prefix alone must not turn a short body into a response.
                try t.expectEqual(@as(?u32, if (case == .incomplete) 18 else 60), client.last_curl_code);
            },
        }
    };
}

test "proxy: Chat Responses Anthropic headers scope summary and delta-tail handshake" {
    var backend = Io.Threaded.init(t.allocator, .{ .concurrent_limit = .limited(8) });
    defer backend.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try transportEnv(t.allocator, true);
    defer env.deinit();
    for ([_]p.Protocol{ .chat, .responses, .anthropic }) |protocol| {
        var c = try config(a, @tagName(protocol), protocol, false, false);
        const before = c.provider.base_url;
        var client = try Client.initWithEnv(t.allocator, backend.io(), &c, "fake-proxy-key", &env);
        defer client.deinit();
        var rec = Recorder{ .io = backend.io(), .marker = if (protocol == .chat) try envValue("THIN_PROXY_DELTA_MARKER") else null };
        var req = request(c, protocol);
        const out = try successful(try client.model().call(a, req, rec.sink()));
        try t.expect(out.finish == .stop and rec.text == 2);
        try t.expectEqualStrings(before, c.provider.base_url);
        try t.expectEqualStrings(before, req.scope.connection);
        try t.expectEqualStrings("raw/id", req.scope.model);
        req.purpose = .summary;
        _ = try successful(try client.model().call(a, req, .{}));
        // Proxy selection never changes canonical replay scope validation.
        req.scope.connection = "http://127.0.0.1:1/not-the-scope";
        try t.expectError(error.ReplayScopeMismatch, client.model().call(a, req, .{}));
    }
}
test "proxy: direct delta arrives before server is permitted to send terminal event" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try transportEnv(t.allocator, true);
    defer env.deinit();
    var c = try config(a, "stream-direct-chat", .chat, true, false);
    var client = try Client.initWithEnv(t.allocator, t.io, &c, "fake-proxy-key", &env);
    defer client.deinit();
    var rec: Recorder = .{ .io = t.io, .marker = try envValue("THIN_DIRECT_DELTA_MARKER") };
    try t.expectEqual(p.Finish.stop, (try successful(try client.model().call(a, request(c, .chat), rec.sink()))).finish);
    try t.expectEqual(@as(usize, 2), rec.text);
}

test "proxy: warmed direct and CONNECT sockets never replay an admitted POST" {
    var env = try transportEnv(t.allocator, true);
    defer env.deinit();
    for ([_]bool{ true, false }) |direct| for ([_][]const u8{ "close", "rate", "server", "stale" }) |mode| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const scenario = try std.mem.join(a, "-", &.{ "warm", if (direct) "direct" else "proxy", mode });
        var c = try config(a, scenario, .chat, direct, false);
        var client = try Client.initWithEnv(t.allocator, t.io, &c, "fake-proxy-key", &env);
        defer client.deinit();
        const req = request(c, .chat);
        var rec = Recorder{ .io = t.io };
        try t.expectEqual(p.Finish.stop, (try successful(try client.model().call(a, req, rec.sink()))).finish);
        try t.expectEqual(@as(usize, 2), rec.text);
        rec.text = 0;
        const stale = std.mem.eql(u8, mode, "stale");
        if (stale) try Io.sleep(t.io, .fromMilliseconds(100), .awake);
        const second = try client.model().call(a, req, rec.sink());
        if (stale) {
            try t.expectEqual(p.Finish.stop, (try successful(second)).finish);
            try t.expectEqual(@as(usize, 2), rec.text);
        } else {
            const rate = std.mem.eql(u8, mode, "rate");
            const closed = std.mem.eql(u8, mode, "close");
            try t.expect(second == .failure);
            try t.expectEqual(if (closed) p.FailureKind.transport else if (rate) p.FailureKind.rate_limit else p.FailureKind.server, second.failure.kind);
            try t.expectEqual(@as(?u16, if (closed) null else if (rate) 429 else 503), second.failure.http_status);
            try t.expect(!second.failure.observed_content and rec.text == 0 and rec.tool == 0);
            const d = second.failure.transport_diagnostic orelse return error.MissingTransportEvidence;
            try t.expect(d.attempts == 1 and d.request_admitted);
            try t.expectEqual(@as(?bool, true), d.connection_reused);
            try t.expect(d.pool_idle_ms != null and second.failure.exhausted_pre_send == null);
            // Some libcurl builds report the receive failure directly instead
            // of trying a reconnect. Neither outcome may admit a second POST.
            try t.expectEqual(closed and d.curl_code == 42, d.replay_blocked);
            try t.expectEqual(closed, second.failure.connectionLost());
            if (closed) try t.expect(std.mem.startsWith(u8, second.failure.message, "CurlTransport"));
            try t.expectEqual(!closed, d.response_head_seen);
            try t.expectEqual(!closed, d.response_body_seen);
            try t.expectEqual(@as(@FieldType(p.TransportDiagnostic, "route"), if (direct) .direct else .proxy), d.route);
        }
    };
}

test "proxy: callback failure preserves exact error and stops before later delta or successful completion" {
    for ([_]bool{ false, true }) |direct| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var env = try transportEnv(t.allocator, true);
        defer env.deinit();
        var c = try config(a, if (direct) "reject-direct-sink" else "reject-proxy-sink", .chat, direct, false);
        var client = try Client.initWithEnv(t.allocator, t.io, &c, "fake-proxy-key", &env);
        defer client.deinit();
        var rec = Recorder{ .io = t.io, .reject_text = true };
        const out = try client.model().call(a, request(c, .chat), rec.sink());
        try t.expect(out == .failure);
        try t.expectEqual(p.FailureKind.protocol, out.failure.kind);
        try t.expectEqualStrings("FixtureSinkRejected", out.failure.message);
        try t.expectEqual(@as(?u16, 200), out.failure.http_status);
        try t.expectEqual(@as(usize, 2), rec.text);
        const d = out.failure.transport_diagnostic orelse return error.MissingTransportEvidence;
        try t.expectEqual(@as(u8, 1), d.attempts);
        try t.expect(d.request_admitted and d.response_head_seen and d.response_body_seen);
    }
}

test "proxy: per-client body budget counts direct and proxied SSE and error bytes before decoding" {
    var backend = Io.Threaded.init(t.allocator, .{ .concurrent_limit = .limited(8) });
    defer backend.deinit();
    var env = try transportEnv(t.allocator, true);
    defer env.deinit();
    for ([_]bool{ true, false }) |direct| for ([_]bool{ false, true }) |err_body| {
        for ([_]bool{ true, false }) |length| for ([_]bool{ false, true }) |over| {
            var arena = std.heap.ArenaAllocator.init(t.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const name = try std.mem.join(a, "-", &.{ "limit", if (direct) "direct" else "proxy", if (err_body) "error" else "sse", if (length) "length" else "chunked", if (over) "over" else "exact" });
            var c = try config(a, name, .chat, direct, false);
            var parent = try Client.initWithEnv(t.allocator, backend.io(), &c, "fake-proxy-key", &env);
            defer parent.deinit();
            var child = try parent.cloneForConfig(t.allocator, backend.io(), &c);
            defer child.deinit();
            child.response_body_limit = 64 * 1024;
            const out = try child.model().call(a, request(c, .chat), .{});
            if (over) {
                // Even a valid [DONE] before the overflow is not a completion.
                try t.expect(out == .failure);
                try t.expectEqual(p.FailureKind.protocol, out.failure.kind);
                try t.expectEqualStrings("ResponseBodyTooLarge", out.failure.message);
                const d = out.failure.transport_diagnostic orelse return error.MissingTransportEvidence;
                try t.expectEqual(@as(u8, 1), d.attempts);
                try t.expect(d.request_admitted and d.response_head_seen);
                try t.expectEqual(@as(?u16, if (err_body) 400 else 200), d.http_status);
                try t.expectEqual(!length, d.response_body_seen);
                if (!err_body and !length) {
                    // Same reply, ordinary client: no cap and no poisoned parent after helper failure.
                    const main = try successful(try parent.model().call(a, request(c, .chat), .{}));
                    try t.expectEqual(p.Finish.stop, main.finish);
                }
            } else if (err_body) {
                try t.expect(out == .failure);
                try t.expectEqual(p.FailureKind.context_limit, out.failure.kind);
            } else try t.expectEqual(p.Finish.stop, (try successful(out)).finish);
        };
    };
}
test "proxy: exact alias isolation and native direct ignores environment proxies" {
    var backend = Io.Threaded.init(t.allocator, .{});
    defer backend.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try transportEnv(t.allocator, true);
    defer env.deinit();
    // An empty bypass list is essential here: a buggy environment-driven
    // transport must reach the rejecting proxy rather than bypass it.
    try env.put("NO_PROXY", "");
    try env.put("no_proxy", "");
    var c = try config(a, "alias-direct", .chat, true, false);
    // Same exact endpoint/raw-ID, only the alias changes selection.
    try t.expect(c.proxyFor("listed", "raw/id") != null);
    try t.expect(c.proxyFor("other", "raw/id") == null);
    try t.expect(c.proxyFor("listed", "raw/id-suffix") == null);
    try t.expect(c.proxyFor(null, "raw/id") == null);
    var client = try Client.initWithEnv(t.allocator, backend.io(), &c, "fake-proxy-key", &env);
    defer client.deinit();
    _ = try successful(try client.model().call(a, request(c, .chat), .{}));
    // A listed alias with the *same* HTTP endpoint must use the forward proxy,
    // which rejects this owned route. It cannot silently go direct.
    c.selected_provider = "listed";
    var listed = try Client.initWithEnv(t.allocator, backend.io(), &c, "fake-proxy-key", &env);
    defer listed.deinit();
    try t.expect((try listed.model().call(a, request(c, .chat), .{})) == .failure);
}
test "proxy: absent config selects uppercase environment proxy by scheme and honors NO_PROXY" {
    var backend = Io.Threaded.init(t.allocator, .{ .concurrent_limit = .limited(8) });
    defer backend.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const proxy = try origin("THIN_ENV_PROXY", "http", "127.0.0.1");
    const down = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{try proxyPort(true)});
    const Case = struct { name: []const u8, http: bool = false, bypass: bool = false, wrong_ca: bool = false, mismatch: bool = false };
    for ([_]Case{
        .{ .name = "env-http", .http = true },
        .{ .name = "env-bypass", .http = true, .bypass = true },
        .{ .name = "env-https" },
        .{ .name = "env-wrong-ca", .wrong_ca = true },
        .{ .name = "env-hostname", .mismatch = true },
    }) |case| {
        var c = try config(a, case.name, .chat, case.http, case.mismatch);
        c.proxy = null;
        var env = std.process.Environ.Map.init(t.allocator);
        defer env.deinit();
        try env.put("HOME", try envValue("HOME"));
        try env.put("CURL_CA_BUNDLE", try envValue(if (case.wrong_ca) "THIN_PROXY_WRONG_CA" else "THIN_PROXY_CA"));
        // Only the matching uppercase variable can reach the recording proxy.
        try env.put("HTTP_PROXY", if (case.http) proxy else down);
        try env.put("HTTPS_PROXY", if (case.http) down else proxy);
        try env.put("NO_PROXY", if (case.bypass) "127.0.0.1" else "127.0.0.2");
        var parent = try Client.initWithEnv(t.allocator, backend.io(), &c, "fake-proxy-key", &env);
        defer parent.deinit();
        // The child inherits the *frozen* route, bypass and CA, not this mutated map.
        try env.put("HTTPS_PROXY", down);
        try env.put("HTTP_PROXY", down);
        try env.put("NO_PROXY", if (case.bypass) "" else "*");
        try env.put("CURL_CA_BUNDLE", try envValue(if (case.wrong_ca) "THIN_PROXY_CA" else "THIN_PROXY_WRONG_CA"));
        var child = try parent.cloneForConfig(t.allocator, backend.io(), &c);
        defer child.deinit();
        const out = try child.model().call(a, request(c, .chat), .{});
        if (case.wrong_ca or case.mismatch) {
            try expectTlsRejection(out);
        } else {
            try t.expect((try successful(out)).finish == .stop);
        }
    }
}
test "proxy: explicit direct TLS requires both fixture CA and matching IP SAN" {
    for ([_][]const u8{ "tls-ok", "tls-wrong-ca", "tls-hostname" }) |name| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const ok = std.mem.eql(u8, name, "tls-ok");
        var c = try config(a, name, .chat, false, std.mem.eql(u8, name, "tls-hostname"));
        c.selected_provider = "other"; // Explicit non-allowlisted route: must not go through any proxy.
        var env = try transportEnv(t.allocator, !std.mem.eql(u8, name, "tls-wrong-ca"));
        defer env.deinit();
        try env.put("NO_PROXY", "");
        try env.put("no_proxy", "");
        var client = try Client.initWithEnv(t.allocator, t.io, &c, "fake-proxy-key", &env);
        defer client.deinit();
        var rec = Recorder{ .io = t.io };
        const out = try client.model().call(a, request(c, .chat), rec.sink());
        if (ok) {
            try t.expectEqual(p.Finish.stop, (try successful(out)).finish);
            try t.expectEqual(@as(usize, 2), rec.text);
        } else {
            try expectTlsRejection(out);
            try t.expectEqual(@as(usize, 0), rec.text);
        }
    }
}

test "proxy: CONNECT rejection is not an origin 407 or retryable connect failure" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var c = try config(a, "connect-denied", .chat, false, false);
    c.proxy.?.port = try std.fmt.parseInt(u16, try envValue("THIN_DENY_PROXY_PORT"), 10);
    var env = try transportEnv(t.allocator, true);
    defer env.deinit();
    var client = try Client.initWithEnv(t.allocator, t.io, &c, "fake-proxy-key", &env);
    defer client.deinit();
    var rec = Recorder{ .io = t.io };
    const out = try client.model().call(a, request(c, .chat), rec.sink());
    try t.expect(out == .failure and out.failure.kind == .transport and out.failure.http_status == null);
    const d = out.failure.transport_diagnostic orelse return error.MissingTransportEvidence;
    try t.expect(d.attempts == 1 and !d.request_admitted and !d.response_head_seen and !d.response_body_seen);
    try t.expect(rec.text == 0 and rec.tool == 0);
}

test "proxy: down wrong CA hostname fail closed and partial streams never succeed or replay" {
    var backend = Io.Threaded.init(t.allocator, .{ .concurrent_limit = .limited(8) });
    defer backend.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "down", "wrong-ca", "hostname", "disconnect", "timeout", "cancel" }) |scenario| {
        const down = std.mem.eql(u8, scenario, "down");
        const timeout = std.mem.eql(u8, scenario, "timeout");
        const canceling = std.mem.eql(u8, scenario, "cancel");
        var c = try config(a, scenario, .chat, false, std.mem.eql(u8, scenario, "hostname"));
        if (down) c.proxy.?.port = try proxyPort(true);
        if (timeout) c.limits.request_timeout_ms = 350;
        var env = try transportEnv(t.allocator, !std.mem.eql(u8, scenario, "wrong-ca"));
        defer env.deinit();
        var client = try Client.initWithEnv(t.allocator, backend.io(), &c, "fake-proxy-key", &env);
        defer client.deinit();
        if (down) client.retry_delays_ms = &.{ 10, 30, 50 }; // Count refused attempts inside this fixture's 4s budget.
        var cancellation = p.Cancellation{};
        var req = request(c, .chat);
        req.cancellation = &cancellation;
        // Cancel only inside a delta callback: proves origin arrival, not a timer.
        var rec = Recorder{ .io = backend.io(), .cancel = if (canceling) &cancellation else null };
        const out = try client.model().call(a, req, rec.sink());
        try t.expect(out == .failure);
        const d = out.failure.transport_diagnostic orelse return error.MissingTransportEvidence;
        if (down) {
            try t.expect(d.attempts == 4 and !d.request_admitted and !d.response_head_seen and !d.response_body_seen);
            try t.expectEqual(@as(?u32, 7), d.curl_code);
        } else if (std.mem.eql(u8, scenario, "wrong-ca") or std.mem.eql(u8, scenario, "hostname")) {
            try expectTlsRejection(out);
        } else {
            try t.expect(d.attempts == 1 and d.request_admitted and d.response_head_seen and d.response_body_seen);
            try t.expectEqual(@as(?u16, 200), d.http_status);
        }
        if (!timeout and !canceling) try t.expectEqual(p.FailureKind.transport, out.failure.kind);
        if (timeout) try t.expect(out.failure.kind == .timeout);
        if (canceling) try t.expect(out.failure.kind == .canceled and rec.text > 0);
        if (std.mem.eql(u8, scenario, "disconnect") or timeout) try t.expect(rec.tool > 0);
    }
}
