test "codex rejects missing source and forged endpoint" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    const kind = std.meta.stringToEnum(cfg.providers.Id, "openai_codex") orelse return;
    var config: cfg.Config = .{ .provider = .{ .base_url = codex_base, .kind = kind }, .selected_provider = "codex", .model = .{ .name = "fixture", .context_tokens = 32768, .protocol = .responses } };
    try std.testing.expectError(error.MissingCredentialSource, Client.initCodexWithEnv(std.testing.allocator, std.testing.io, &config, .{}, &env));
    try std.testing.expectError(error.UnsupportedProtocol, Client.init(std.testing.allocator, std.testing.io, &config, "fake"));
    for ([_][]const u8{
        "https://chatgpt.com.evil/backend-api/codex",
        "https://chatgpt.com/backend-api/codex/",
        "https://chatgpt.com/backend-api/codex?x=1",
        "https://chatgpt.com/backend-api/codex-lookalike",
    }) |address| {
        config.provider.base_url = address;
        try std.testing.expectError(error.UnsupportedProtocol, Client.initCodexWithEnv(std.testing.allocator, std.testing.io, &config, .{}, &env));
    }
}
test "codex clone keeps source and acquires using child alias" {
    const Fake = struct {
        calls: usize = 0,
        fn acquire(ctx: ?*anyopaque, a: std.mem.Allocator, alias: []const u8, _: ?*const p.Cancellation, _: u32) !codex_auth.RequestCredential {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            if (self.calls == 1) {
                try std.testing.expectEqualStrings("parent", alias);
            } else {
                try std.testing.expectEqualStrings("child", alias);
            }
            const token = try a.dupe(u8, if (self.calls == 1) "first-access" else "second-access");
            errdefer a.free(token);
            const account = try a.dupe(u8, "account");
            return .{ .access_token = token, .account_id = account };
        }
    };
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const parent_config: cfg.Config = .{ .provider = .{ .base_url = codex_base, .kind = .openai_codex }, .selected_provider = "parent", .model = .{ .name = "fixture", .context_tokens = 17000, .protocol = .responses } };
    var child_config = parent_config;
    child_config.selected_provider = "child";
    var fake: Fake = .{};
    var parent = try Client.initCodexWithEnv(a, std.testing.io, &parent_config, .{ .context = &fake, .acquire_fn = Fake.acquire }, &env);
    defer parent.deinit();
    var child = try parent.cloneForConfig(a, std.testing.io, &child_config);
    defer child.deinit();
    var first = try parent.codex_source.?.acquire(a, parent.config.selected_provider.?, null, 1000);
    defer first.deinit(a);
    var second = try child.codex_source.?.acquire(a, child.config.selected_provider.?, null, 1000);
    defer second.deinit(a);
    try std.testing.expectEqualStrings("first-access", first.access_token);
    try std.testing.expectEqualStrings("second-access", second.access_token);
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
    try std.testing.expect(child.config == &child_config);
}
test "codex perform gates credential acquisition on request budget and cancellation" {
    const Fake = struct {
        calls: usize = 0,
        remaining: u32 = 0,
        alias: []const u8 = "",
        fn acquire(ctx: ?*anyopaque, _: std.mem.Allocator, alias: []const u8, _: ?*const p.Cancellation, remaining: u32) !codex_auth.RequestCredential {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            self.alias = alias;
            self.remaining = remaining;
            return error.LocalCaptureOnly;
        }
    };
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const config: cfg.Config = .{ .provider = .{ .base_url = codex_base, .kind = .openai_codex }, .selected_provider = "capture-alias", .model = .{ .name = "fixture", .context_tokens = 32768, .protocol = .responses }, .limits = .{ .request_timeout_ms = 60000 } };
    var fake: Fake = .{};
    var client = try Client.initCodexWithEnv(a, std.testing.io, &config, .{ .context = &fake, .acquire_fn = Fake.acquire }, &env);
    defer client.deinit();
    var cancel: p.Cancellation = .{};
    var request = @import("../tests/adapter_test_support.zig").request(.responses);
    request.cancellation = &cancel;
    var job: Client.Job = .{ .client = &client, .allocator = a, .request = request, .sink = .{}, .start = Io.Clock.awake.now(std.testing.io) };

    cancel.cancel();
    try std.testing.expectError(error.Canceled, Client.perform(&job));
    try std.testing.expect(job.done.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), fake.calls);

    job.done.store(false, .release);
    job.request.cancellation = null;
    job.start = Io.Clock.awake.now(std.testing.io).subDuration(.fromMilliseconds(60000));
    try std.testing.expectError(error.RequestTimeout, Client.perform(&job));
    try std.testing.expect(job.done.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), fake.calls);

    job.done.store(false, .release);
    job.start = Io.Clock.awake.now(std.testing.io).subDuration(.fromMilliseconds(1000));
    try std.testing.expectError(error.LocalCaptureOnly, Client.perform(&job));
    try std.testing.expect(job.done.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqualStrings("capture-alias", fake.alias);
    try std.testing.expect(fake.remaining > 0 and fake.remaining < config.limits.request_timeout_ms);
}
test "next suggestion Codex proof uses the actual request credential only on successful normal completion" {
    const t = std.testing;
    const Fake = struct {
        fn acquire(_: ?*anyopaque, a: std.mem.Allocator, _: []const u8, _: ?*const p.Cancellation, _: u32) !codex_auth.RequestCredential {
            const token = try a.dupe(u8, "fixture-token");
            errdefer a.free(token);
            return .{ .access_token = token, .account_id = try a.dupe(u8, "B") };
        }
    };
    const c: cfg.Config = .{ .provider = .{ .base_url = codex_base, .kind = .openai_codex }, .selected_provider = "cx", .model = .{ .name = "fixture", .context_tokens = 8192, .protocol = .responses } };
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    var client = try Client.initCodexWithEnv(t.allocator, t.io, &c, .{ .acquire_fn = Fake.acquire }, &env);
    defer client.deinit();
    client.codex_turn = .{};
    var req = @import("../tests/adapter_test_support.zig").request(.responses);
    req.scope = .{ .connection = codex_base, .model = "fixture", .protocol = .responses };
    req.system = ""; // Stop the real perform path after credential acquisition, before any transport.
    const success: p.Outcome = .{ .success = .{ .message = .{ .role = .assistant, .blocks = &.{} }, .finish = .stop } };
    for ([_]p.Purpose{ .summary, .normal }) |purpose| {
        req.purpose = purpose;
        var job: Client.Job = .{ .client = &client, .request = req, .allocator = t.allocator, .sink = .{}, .start = Io.Clock.awake.now(t.io) };
        try t.expectError(error.EmptyInstructions, Client.perform(&job));
        _ = job.complete(failure(.transport, "fixture", null, false));
        try t.expect(client.codex_turn.?.proof() == null);
        _ = job.complete(success); // Synthetic terminal outcome, same account as the actual header.
        if (purpose == .summary) try t.expect(client.codex_turn.?.proof() == null) else try t.expectEqual(accountDigest("B"), client.codex_turn.?.proof().?);
    }
    var cancel: p.Cancellation = .{};
    cancel.cancel();
    req.cancellation = &cancel;
    const canceled = try client.model().call(t.allocator, req, .{});
    try t.expect(canceled == .failure and canceled.failure.kind == .canceled);
    try t.expect(client.codex_turn.?.proof() == null);
}

test "manual retry binds the actual Codex credential before an origin request" {
    const t = std.testing;
    const Fake = struct {
        fn acquire(_: ?*anyopaque, a: std.mem.Allocator, _: []const u8, _: ?*const p.Cancellation, _: u32) !codex_auth.RequestCredential {
            const token = try a.dupe(u8, "fixture-token");
            errdefer a.free(token);
            return .{ .access_token = token, .account_id = try a.dupe(u8, "new-account") };
        }
    };
    const c: cfg.Config = .{ .provider = .{ .base_url = codex_base, .kind = .openai_codex }, .selected_provider = "cx", .model = .{ .name = "fixture", .context_tokens = 8192, .protocol = .responses } };
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    var client = try Client.initCodexWithEnv(t.allocator, t.io, &c, .{ .acquire_fn = Fake.acquire }, &env);
    defer client.deinit();
    var req = @import("../tests/adapter_test_support.zig").request(.responses);
    req.scope = .{ .connection = codex_base, .model = "fixture", .protocol = .responses };
    req.system = ""; // Matched-account control still cannot reach the network.
    req.retry_account = accountDigest("old-account");
    try t.expectError(error.NoRetryAvailable, client.model().call(t.allocator, req, .{}));
    req.retry_account = accountDigest("new-account");
    var job: Client.Job = .{ .client = &client, .request = req, .allocator = t.allocator, .sink = .{}, .start = Io.Clock.awake.now(t.io) };
    try t.expectError(error.EmptyInstructions, Client.perform(&job));
    try t.expectEqual(@as(u8, 0), job.facts.attempts);
    job.exhausted_pre_send = .pre_connect;
    const failure_with_proof = job.complete(failure(.transport, "fixture", null, false));
    try t.expectEqualDeep(req.retry_account, failure_with_proof.failure.retry_account);
}

test "codex refresh redaction material is absent from headers and body" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const config: cfg.Config = .{ .provider = .{ .base_url = codex_base, .kind = .openai_codex }, .selected_provider = "codex", .model = .{ .name = "fixture", .context_tokens = 17000, .protocol = .responses } };
    const Fake = struct {
        fn acquire(_: ?*anyopaque, _: std.mem.Allocator, _: []const u8, _: ?*const p.Cancellation, _: u32) !codex_auth.RequestCredential {
            return error.Unused;
        }
    };
    var client = try Client.initCodexWithEnv(a, std.testing.io, &config, .{ .acquire_fn = Fake.acquire }, &env);
    defer client.deinit();
    const canary = "refresh-secret-canary";
    var credential: codex_auth.RequestCredential = .{ .access_token = try a.dupe(u8, "access"), .account_id = try a.dupe(u8, "account"), .redaction_refresh_token = try a.dupe(u8, canary) };
    defer credential.deinit(a);
    var header_buffer: [8]std.http.Header = undefined;
    const headers = try client.requestHeaders(.responses, &credential, &header_buffer);
    for (headers) |header| {
        try std.testing.expect(std.mem.indexOf(u8, header.name, canary) == null);
        try std.testing.expect(std.mem.indexOf(u8, header.value, canary) == null);
    }
    const authorization = try std.fmt.allocPrint(a, "Bearer {s}", .{credential.access_token});
    defer a.free(authorization);
    try std.testing.expect(std.mem.indexOf(u8, authorization, canary) == null);
    const req = @import("../tests/adapter_test_support.zig").request(.responses);
    const body = try responses.encodeCodex(a, req);
    defer a.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, canary) == null);
}
test "wire payload requires an explicit matching codec" {
    const a = std.testing.allocator;
    var config: cfg.Config = .{
        .provider = .{ .base_url = "https://fixture.invalid/v1", .api_key = "fake-key" },
        .model = .{ .name = "fixture", .context_tokens = 32768, .protocol = .responses },
        .limits = .{ .request_timeout_ms = 60000 },
    };
    var client = try Client.init(a, std.testing.io, &config, "fake-key");
    defer client.deinit();
    var request = @import("../tests/adapter_test_support.zig").request(.responses);
    request.wire = try a.dupe(u8, "{}");
    defer a.free(request.wire.?);
    var job: Client.Job = .{ .client = &client, .allocator = a, .request = request, .sink = .{}, .start = Io.Clock.awake.now(std.testing.io) };
    try std.testing.expectError(error.IncompatibleModelProtocol, Client.perform(&job));
}
test "codex header values reject control characters" {
    for ([_][]const u8{ "", "bad\rvalue", "bad\nvalue", "bad\x00value", "bad\x7fvalue" }) |value| {
        try std.testing.expectError(error.InvalidCredential, validateHeaderValue(value));
    }
    try validateHeaderValue("valid-token_123");
}
test "SSE callback consumes each chunk immediately and a later sink error cannot invalidate the first delta" {
    const t = std.testing;
    const Collect = struct {
        events: usize = 0,
        fn emit(raw: *anyopaque, _: []const u8, value: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.events == 1) return error.FixtureSinkRejected;
            try t.expectEqualStrings("first", value);
            self.events += 1;
        }
    };
    var c: cfg.Config = .{ .provider = .{ .base_url = "http://127.0.0.1" }, .model = .{ .name = "fixture", .context_tokens = 32768 } };
    var client = try Client.init(t.allocator, t.io, &c, "fake");
    defer client.deinit();
    var job: Client.Job = .{ .client = &client, .allocator = t.allocator, .request = @import("../tests/adapter_test_support.zig").request(.chat), .sink = .{}, .start = Io.Clock.awake.now(t.io) };
    var collect = Collect{};
    var decoder = sse.Decoder.init(t.allocator, null, .{ .context = &collect, .emit_fn = Collect.emit });
    defer decoder.deinit();
    var body: Client.ResponseBody = .{ .job = &job, .codec = .chat, .decoder = &decoder, .allocator = t.allocator };
    defer body.error_body.deinit(t.allocator);
    const head: curl.StreamHead = .{ .status = 200, .is_sse = true };
    try Client.ResponseBody.write(&body, head, "data: fir");
    try t.expectEqual(@as(usize, 0), collect.events);
    try Client.ResponseBody.write(&body, head, "st\r\n\r\n");
    try t.expectEqual(@as(usize, 1), collect.events); // no EOF or second callback needed
    try t.expectError(error.FixtureSinkRejected, Client.ResponseBody.write(&body, head, "data: second\n\n"));
    try t.expectEqual(error.FixtureSinkRejected, body.decode_error.?);
    try t.expectEqual(@as(usize, 1), collect.events);
}
test "connection retry focused: transient allowlist rejects TLS DNS callbacks permissions and admitted requests" {
    const Boundary = struct {
        // Shared with the real C classifier (CURLcode + OS_ERRNO + prereq latch).
        extern fn thin_curl_can_retry(curl_code: c_int, os_errno: c_long, admitted: c_int) c_int;
    };
    const E = std.posix.E;
    for ([_]E{ .CONNREFUSED, .TIMEDOUT, .CONNRESET, .NETDOWN, .NETUNREACH, .HOSTUNREACH }) |e| {
        try std.testing.expect(Boundary.thin_curl_can_retry(7, @backingInt(e), 0) != 0);
        try std.testing.expectEqual(@as(c_int, 0), Boundary.thin_curl_can_retry(7, @backingInt(e), 1));
    }
    for ([_]E{ .SUCCESS, .ACCES, .PERM, .NOMEM, .INVAL, .IO }) |e| {
        try std.testing.expectEqual(@as(c_int, 0), Boundary.thin_curl_can_retry(7, @backingInt(e), 0));
    }
    // Unsupported protocol / malformed URL / proxy DNS / host DNS / partial
    // file / callback write / OOM / timeout / TLS / aborted / empty reply /
    // send / recv / certificate. Even a stale ECONNREFUSED must not allow any.
    for ([_]c_int{ 1, 3, 5, 6, 18, 23, 27, 28, 35, 42, 52, 55, 56, 60 }) |code| {
        try std.testing.expectEqual(@as(c_int, 0), Boundary.thin_curl_can_retry(code, @backingInt(E.CONNREFUSED), 0));
    }
}
test "completed worker cannot publish late tools or hide usage at the final deadline gate" {
    var config: cfg.Config = .{ .provider = .{ .base_url = "https://example.invalid/v1" }, .model = .{ .name = "fixture", .context_tokens = 32768 }, .limits = .{ .request_timeout_ms = 1 } };
    var client = try Client.init(std.testing.allocator, std.testing.io, &config, "fake");
    defer client.deinit();
    var cancel: p.Cancellation = .{};
    var job: Client.Job = .{
        .client = &client,
        .allocator = std.testing.allocator,
        .request = .{ .scope = .{ .connection = config.provider.base_url, .model = config.model.name, .protocol = .chat }, .system = "fixed", .tools = &.{}, .messages = &.{}, .cancellation = &cancel },
        .sink = .{},
        .start = Io.Clock.awake.now(std.testing.io),
        .last_usage = .{ .output_tokens = 2 },
    };
    const response: p.Outcome = .{ .success = .{
        .message = .{ .role = .assistant, .blocks = &.{.{ .tool_call = .{ .id = "complete", .name = "lookup", .arguments = "{}" } }} },
        .finish = .tool_calls,
        .usage = .{ .input_tokens = 7, .output_tokens = 3 },
    } };
    try Io.sleep(std.testing.io, .fromMilliseconds(3), .awake);
    job.done.store(true, .release); // The polling loop would not run again.
    const late = job.complete(response);
    try std.testing.expect(late == .failure and late.failure.kind == .timeout);
    try std.testing.expectEqual(@as(?u64, 7), late.failure.usage.input_tokens);
    try std.testing.expectEqual(@as(?u64, 3), late.failure.usage.output_tokens);
    cancel.cancel();
    try std.testing.expect(job.complete(response).failure.kind == .canceled);
}
test "request cancellation or overall deadline supersedes final pre-send exhaustion evidence" {
    var config: cfg.Config = .{ .provider = .{ .base_url = "https://example.invalid/v1" }, .model = .{ .name = "fixture", .context_tokens = 32768 }, .limits = .{ .request_timeout_ms = 60000 } };
    var client = try Client.init(std.testing.allocator, std.testing.io, &config, "fake");
    defer client.deinit();
    var cancel: p.Cancellation = .{};
    var req = @import("../tests/adapter_test_support.zig").request(.chat);
    req.cancellation = &cancel;
    var job: Client.Job = .{ .client = &client, .allocator = std.testing.allocator, .request = req, .sink = .{}, .start = Io.Clock.awake.now(std.testing.io), .exhausted_pre_send = .pre_timeout };
    const outcome = job.failed(error.PreSendTimeout);
    try std.testing.expectEqual(@as(?p.PreSendFailure, .pre_timeout), job.complete(outcome).failure.exhausted_pre_send);
    job.start = job.start.subDuration(.fromMilliseconds(config.limits.request_timeout_ms));
    const expired = job.complete(outcome).failure;
    try std.testing.expect(expired.kind == .timeout and expired.exhausted_pre_send == null);
    cancel.cancel();
    const canceled = job.complete(outcome).failure;
    try std.testing.expect(canceled.kind == .canceled and canceled.exhausted_pre_send == null);
}

test "child keeps the parent's system proxy and refuses a different destination scheme" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HTTPS_PROXY", "http://127.0.0.1:7890");
    try env.put("NO_PROXY", "localhost");
    var config: cfg.Config = .{ .provider = .{ .base_url = "https://example.invalid" }, .model = .{ .name = "fixture", .context_tokens = 32768 } };
    var parent = try Client.initWithEnv(a, std.testing.io, &config, "fake", &env);
    defer parent.deinit();
    try env.put("HTTPS_PROXY", "http://127.0.0.1:1");
    var child = try parent.cloneForConfig(a, std.testing.io, &config);
    defer child.deinit();
    // The frozen proxy URL, NO_PROXY and CA of actual child requests are
    // independently verified by proxy_mock's exact forward/CONNECT/origin counts.
    try child.checkProxyRoute(&config);
    config.provider.base_url = "http://example.invalid";
    try std.testing.expectError(error.ProxyRouteChanged, parent.cloneForConfig(a, std.testing.io, &config));
}

test "child bearer clone refuses another endpoint or account on the same destination scheme" {
    const a = std.testing.allocator;
    const original: cfg.Config = .{ .provider = .{ .base_url = "https://first.invalid/v1" }, .selected_provider = "first", .model = .{ .name = "fixture", .context_tokens = 32768 } };
    var client = try Client.init(a, std.testing.io, &original, "fixture-key");
    defer client.deinit();
    var other = original;
    other.provider.base_url = "https://second.invalid/v1";
    try std.testing.expectError(error.CredentialRouteChanged, client.cloneForConfig(a, std.testing.io, &other));
    other = original;
    other.selected_provider = "second";
    try std.testing.expectError(error.CredentialRouteChanged, client.cloneForConfig(a, std.testing.io, &other));
}

test "model proxy route cannot silently reuse a stale direct client after alias change" {
    var config: cfg.Config = .{
        .provider = .{ .base_url = "https://example.invalid/v1" },
        .selected_provider = "other",
        .model = .{ .name = "vendor/id", .context_tokens = 32768 },
        .proxy = .{ .address = "127.0.0.1", .port = 7890, .models = &.{"listed/vendor/id"} },
    };
    var client = try Client.init(std.testing.allocator, std.testing.io, &config, "fake");
    defer client.deinit();
    try client.checkProxyRoute(&config);
    config.selected_provider = "listed";
    try std.testing.expectError(error.ProxyRouteChanged, client.checkProxyRoute(&config));
    var listed = try Client.init(std.testing.allocator, std.testing.io, &config, "fake");
    defer listed.deinit();
    try listed.checkProxyRoute(&config);
    config.proxy.?.port = 7891;
    try std.testing.expectError(error.ProxyRouteChanged, listed.checkProxyRoute(&config));
    config.selected_provider = "other";
    try std.testing.expectError(error.ProxyRouteChanged, listed.checkProxyRoute(&config));
}
test "OpenAI platform uses the standard Responses endpoint and API key without ChatGPT headers" {
    const a = std.testing.allocator;
    const config: cfg.Config = .{ .provider = .{ .base_url = cfg.providers.Id.openai.baseUrl(), .kind = .openai }, .model = .{ .name = "fixture", .context_tokens = 32768, .protocol = .responses } };
    try std.testing.expectEqual(p.WireCodec.responses, try cfg.wireCodec(config, .responses));
    const url = try requestAddress(a, config.provider.base_url, .responses);
    defer a.free(url);
    try std.testing.expectEqualStrings("https://api.openai.com/v1/responses", url);
    var client = try Client.init(a, std.testing.io, &config, "fixture-platform-key");
    defer client.deinit();
    try std.testing.expectEqualStrings("Bearer fixture-platform-key", client.authorization);
    var headers: [8]std.http.Header = undefined;
    const extra = try client.requestHeaders(.responses, null, &headers);
    try std.testing.expectEqual(@as(usize, 1), extra.len);
    try std.testing.expectEqualStrings("accept", extra[0].name);
}

test "OpenCode routing headers are stable explicit and absent on other services" {
    for (cfg.providers.Id.all) |id| {
        if (std.mem.eql(u8, @tagName(id), "openai_codex")) continue;
        const config: cfg.Config = .{ .provider = .{ .base_url = id.baseUrl(), .kind = id }, .model = .{ .name = "fixture", .context_tokens = 32768 } };
        var client = try Client.init(std.testing.allocator, std.testing.io, &config, "fake-key");
        defer client.deinit();
        var headers: [8]std.http.Header = undefined;
        const first = try client.requestHeaders(.chat, null, &headers);
        try std.testing.expectEqual(@as(usize, if (id.usesSessionHeader()) 2 else 1), first.len);
        if (id.usesSessionHeader()) {
            const generated = client.session_id.?;
            try std.testing.expectEqualStrings("x-opencode-session", first[1].name);
            try std.testing.expectEqualStrings(&generated, first[1].value);
            try std.testing.expectEqualStrings(&generated, (try client.requestHeaders(.chat, null, &headers))[1].value);
        }
        client.session_id = @splat('a');
        const pinned = try client.requestHeaders(.chat, null, &headers);
        if (id.usesSessionHeader()) {
            try std.testing.expectEqualStrings(&@as([32]u8, @splat('a')), pinned[1].value);
            client.session_id = @splat('\n');
            try std.testing.expectError(error.InvalidSessionIdentity, client.requestHeaders(.chat, null, &headers));
            client.session_id = null;
            try std.testing.expectError(error.MissingSessionIdentity, client.requestHeaders(.chat, null, &headers));
        } else try std.testing.expectEqual(@as(usize, 1), pinned.len);
    }
}
test "Anthropic exact routing and separate native authentication headers" {
    const cases = [_]struct { base: []const u8, expected: []const u8 }{
        .{ .base = "https://opencode.ai/zen/go/v1", .expected = "https://opencode.ai/inference/go/v1/messages" },
        .{ .base = "https://opencode.ai/inference/go/v1/", .expected = "https://opencode.ai/inference/go/v1/messages" },
        .{ .base = "https://opencode.ai/zen/v1", .expected = "https://opencode.ai/inference/v1/messages" },
        .{ .base = "https://api.anthropic.com/v1", .expected = "https://api.anthropic.com/v1/messages" },
        .{ .base = "https://proxy.invalid/v1", .expected = "https://proxy.invalid/v1/messages" },
        .{ .base = "https://opencode.ai.evil/zen/go/v1", .expected = "https://opencode.ai.evil/zen/go/v1/messages" },
    };
    for (cases) |case| {
        const address = try requestAddress(std.testing.allocator, case.base, .anthropic);
        defer std.testing.allocator.free(address);
        try std.testing.expectEqualStrings(case.expected, address);
        const config: cfg.Config = .{ .provider = .{ .base_url = case.base }, .model = .{ .name = "fixture", .context_tokens = 32768, .protocol = .anthropic } };
        var client = try Client.init(std.testing.allocator, std.testing.io, &config, "fake-key");
        defer client.deinit();
        var buffer: [8]std.http.Header = undefined;
        const headers = try client.requestHeaders(.anthropic, null, &buffer);
        const has_session = cfg.providers.Id.fromUrl(case.base) != null;
        try std.testing.expectEqual(@as(usize, if (has_session) 4 else 3), headers.len);
        try std.testing.expectEqualStrings("x-api-key", headers[headers.len - 2].name);
        try std.testing.expectEqualStrings("fake-key", headers[headers.len - 2].value);
        try std.testing.expectEqualStrings("anthropic-version", headers[headers.len - 1].name);
        try std.testing.expectEqualStrings("2023-06-01", headers[headers.len - 1].value);
    }
    const old = try requestAddress(std.testing.allocator, cfg.providers.Id.opencode_go.baseUrl(), .chat);
    defer std.testing.allocator.free(old);
    try std.testing.expectEqualStrings("https://opencode.ai/inference/go/v1/chat/completions", old);
}
test "auto fallback requires explicit machine-readable endpoint evidence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(p.FailureKind.unsupported_protocol, classifyHttpError(a, 404, "{\"error\":{\"code\":\"unsupported_endpoint\"}}").failure.kind);
    try std.testing.expectEqual(p.FailureKind.invalid_argument, classifyHttpError(a, 404, "{\"error\":{\"message\":\"not supported fake-secret\"}}").failure.kind);
    try std.testing.expectEqual(p.FailureKind.authentication, classifyHttpError(a, 401, "{\"error\":{\"code\":\"unsupported_protocol\"}}").failure.kind);
    try std.testing.expectEqual(p.FailureKind.server, classifyHttpError(a, 500, "{\"error\":{\"code\":\"unsupported_protocol\"}}").failure.kind);

    // 原始原因直接上行：有 message 用它，否则给出 body 原文，不做分类翻译。
    const r = classifyHttpError(a, 400, "{\"error\":{\"code\":\"unsupported_protocol\",\"param\":\"response_format\"}}");
    try std.testing.expectEqual(p.FailureKind.invalid_argument, r.failure.kind);
    try std.testing.expectEqualStrings("{\"error\":{\"code\":\"unsupported_protocol\",\"param\":\"response_format\"}}", r.failure.message);

    const denied = classifyHttpError(a, 401, "{\"error\":{\"message\":\"Incorrect API key provided: sk-fake\",\"type\":\"invalid_request_error\"}}");
    try std.testing.expectEqual(p.FailureKind.authentication, denied.failure.kind);
    try std.testing.expectEqualStrings("Incorrect API key provided: sk-fake", denied.failure.message);

    const plain = classifyHttpError(a, 502, "upstream connect error");
    try std.testing.expectEqual(p.FailureKind.server, plain.failure.kind);
    try std.testing.expectEqualStrings("upstream connect error", plain.failure.message);

    const empty = classifyHttpError(a, 500, "");
    try std.testing.expectEqualStrings("empty error response body", empty.failure.message);
}
