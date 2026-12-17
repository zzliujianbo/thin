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
        failure: anyerror = error.LocalCaptureOnly,
        fn acquire(ctx: ?*anyopaque, _: std.mem.Allocator, alias: []const u8, _: ?*const p.Cancellation, remaining: u32) !codex_auth.RequestCredential {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            self.alias = alias;
            self.remaining = remaining;
            return self.failure;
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
    request.scope = .{ .connection = codex_base, .model = config.model.name, .protocol = .responses };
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
    const credential_failure = job.failed(error.LocalCaptureOnly).failure;
    defer a.free(credential_failure.message);
    try std.testing.expectEqualStrings("Obtaining Codex credentials: LocalCaptureOnly", credential_failure.message);
    try std.testing.expectEqual(@as(u8, 0), credential_failure.transport_diagnostic.?.attempts);
    try std.testing.expectEqualStrings("capture-alias", fake.alias);
    try std.testing.expect(fake.remaining > 0 and fake.remaining < config.limits.request_timeout_ms);

    const cases = [_]struct { err: anyerror, kind: p.FailureKind }{
        .{ .err = error.CodexCredentialMissing, .kind = .authentication },
        .{ .err = error.InvalidCodexCredential, .kind = .authentication },
        .{ .err = error.InvalidCodexAccount, .kind = .authentication },
        .{ .err = error.OAuthReauthenticationRequired, .kind = .authentication },
        .{ .err = error.ReadFailed, .kind = .transport },
        .{ .err = error.Timeout, .kind = .timeout },
    };
    for (cases) |case| {
        fake.failure = case.err;
        const outcome = try client.model().call(a, job.request, .{});
        defer a.free(outcome.failure.message);
        try std.testing.expectEqual(case.kind, outcome.failure.kind);
        try std.testing.expect(std.mem.endsWith(u8, outcome.failure.message, @errorName(case.err)));
        try std.testing.expectEqual(@as(u8, 0), outcome.failure.transport_diagnostic.?.attempts);
        try std.testing.expect(outcome.failure.exhausted_pre_send == null);
    }
    // Both the poll/stop-and-join path and final deadline gate preserve the
    // stage after joining a canceled credential worker. No actual transfer.
    job.start = job.start.subDuration(.fromMilliseconds(config.limits.request_timeout_ms));
    const after_join = job.stopped(error.RequestTimeout, null).failure;
    defer a.free(after_join.message);
    const after_completion = job.complete(.{ .failure = credential_failure }).failure;
    defer a.free(after_completion.message);
    for ([_]p.Failure{ after_join, after_completion }) |f| {
        try std.testing.expectEqual(p.FailureKind.timeout, f.kind);
        try std.testing.expectEqualStrings("Obtaining Codex credentials: RequestTimeout", f.message);
    }
    try std.testing.expectEqualStrings("Canceled", job.stopped(error.Canceled, null).failure.message);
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
test "inference transport failure message uses CURLcode and only observed transfer milestones" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c: cfg.Config = .{ .provider = .{ .base_url = "https://private-endpoint.invalid/v1" }, .model = .{ .name = "fixture", .context_tokens = 32768 } };
    var client = try Client.init(t.allocator, t.io, &c, "private-key-canary");
    defer client.deinit();
    var job: Client.Job = .{ .client = &client, .allocator = a, .request = @import("../tests/adapter_test_support.zig").request(.chat), .sink = .{}, .start = Io.Clock.awake.now(t.io) };
    const cases = [_]struct { err: anyerror = error.CurlTransport, code: u32, admitted: bool = false, head: bool = false, body: bool = false, suffix: []const u8 }{
        .{ .code = 5, .suffix = "no request admission recorded" }, // proxy DNS
        .{ .code = 6, .suffix = "no request admission recorded" }, // host DNS
        .{ .err = error.PreSendConnect, .code = 7, .suffix = "no request admission recorded" },
        .{ .code = 35, .suffix = "no request admission recorded" }, // TLS connection
        .{ .code = 60, .suffix = "no request admission recorded" }, // certificate verification
        .{ .code = 55, .admitted = true, .suffix = "request admitted, no response headers completed" },
        .{ .code = 26, .admitted = true, .suffix = "request admitted, no response headers completed" }, // libcurl reading local input, NOT receiving the response
        .{ .code = 56, .suffix = "no request admission recorded" }, // receive may fail on CONNECT, not necessarily on the origin response
        .{ .code = 56, .admitted = true, .head = true, .suffix = "response headers received (HTTP 503)" },
        .{ .code = 18, .admitted = true, .head = true, .body = true, .suffix = "response body started (HTTP 503)" },
        .{ .err = error.PreSendTimeout, .code = 28, .suffix = "no request admission recorded" },
        .{ .err = error.Timeout, .code = 28, .admitted = true, .suffix = "request admitted, no response headers completed" },
    };
    for (cases) |case| {
        job.facts = .{ .attempts = 1, .curl_code = case.code, .request_admitted = case.admitted, .response_head_seen = case.head, .response_body_seen = case.body, .http_status = if (case.head) 503 else null };
        const f = job.failed(case.err).failure;
        const expected = try std.fmt.allocPrint(a, "{s}: libcurl {d}: {s}; {s}", .{ @errorName(case.err), case.code, libcurl.codeDescription(case.code), case.suffix });
        try t.expectEqualStrings(expected, f.message);
        try t.expect(f.message.len <= 256);
        try t.expectEqual(if (case.code == 28) p.FailureKind.timeout else p.FailureKind.transport, f.kind);
    }
    // A local deadline during backoff must not report the prior refusal as its cause.
    for ([_]u32{ 7, 28 }) |prior| {
        job.facts = .{ .attempts = 1, .curl_code = prior };
        const deadline = job.stopped(error.RequestTimeout, null).failure;
        try t.expectEqualStrings("RequestTimeout; no request admission recorded", deadline.message);
        try t.expectEqual(@as(?u32, prior), deadline.transport_diagnostic.?.curl_code);
        try t.expect(deadline.exhausted_pre_send == null);
    }
    job.facts = .{ .attempts = 1, .request_admitted = true };
    try t.expectEqualStrings("CurlTransport; request admitted, no response headers completed", job.failed(error.CurlTransport).failure.message);
    job.facts.curl_code = 42;
    job.facts.replay_blocked = true;
    const blocked = job.failed(error.CurlTransport).failure;
    try t.expect(std.mem.startsWith(u8, blocked.message, "CurlTransport: libcurl 42:"));
    try t.expect(blocked.transport_diagnostic.?.replay_blocked and blocked.connectionLost());
    try t.expect(blocked.kind == .transport and blocked.exhausted_pre_send == null);
    try t.expectEqualStrings("Canceled", job.failed(error.Canceled).failure.message);
    job.facts = .{};
    try t.expectEqualStrings("ReadFailed", job.failed(error.ReadFailed).failure.message); // no HTTP transfer evidence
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

test "OpenRouter Chat posts bearer and exact model, then replays streamed tool results on loopback" {
    const t = std.testing;
    const io = t.io;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const support = @import("../tests/adapter_test_support.zig");
    const Fixture = struct {
        const model = "openai/gpt-4o-mini";
        fn serve(server: *Io.net.Server) !void {
            for (0..3) |round| {
                const conn = try server.accept(t.io);
                defer conn.close(t.io);
                var rb: [8192]u8 = undefined;
                var wb: [2048]u8 = undefined;
                var r = conn.reader(t.io, &rb);
                var w = conn.writer(t.io, &wb);
                var origin = std.http.Server.init(&r.interface, &w.interface);
                var req = try origin.receiveHead();
                try t.expectEqual(std.http.Method.POST, req.head.method);
                try t.expectEqualStrings("/api/v1/chat/completions", req.head.target);
                try t.expectEqualStrings("application/json", req.head.content_type orelse return error.MissingContentType);
                var auth: usize = 0;
                var accepts_sse = false;
                var headers = req.iterateHeaders();
                while (headers.next()) |h| {
                    if (std.ascii.eqlIgnoreCase(h.name, "accept")) accepts_sse = std.mem.eql(u8, h.value, "text/event-stream");
                    if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
                        try t.expectEqualStrings("Bearer fixture-router-key", h.value);
                        auth += 1;
                    }
                    inline for (.{ "x-opencode-session", "chatgpt-account-id", "originator", "openai-beta", "session-id", "x-client-request-id", "x-api-key", "anthropic-version" }) |name|
                        try t.expect(!std.ascii.eqlIgnoreCase(h.name, name));
                }
                try t.expectEqual(@as(usize, 1), auth);
                try t.expect(accepts_sse);
                const n = req.head.content_length orelse return error.MissingLength;
                var body: [4096]u8 = undefined;
                try t.expect(n <= body.len);
                try req.readerExpectNone(&.{}).readSliceAll(body[0..@intCast(n)]);
                const parsed = try std.json.parseFromSlice(j.Value, t.allocator, body[0..@intCast(n)], .{});
                defer parsed.deinit();
                const v = parsed.value;
                try t.expect(common.onlyKeys(v, &.{ "model", "stream", "stream_options", "tools", "messages" }));
                try t.expectEqualStrings(model, try common.text(v, "model"));
                try t.expect(j.get(v, "stream").?.bool and j.get(j.get(v, "stream_options").?, "include_usage").?.bool);
                const spec = (try common.list(j.get(v, "tools").?))[0];
                try t.expectEqualStrings("function", try common.text(spec, "type"));
                try t.expectEqualStrings("lookup", try common.text(j.get(spec, "function").?, "name"));
                const msgs = try common.list(j.get(v, "messages").?);
                try t.expectEqual(@as(usize, if (round == 0) 2 else 4), msgs.len);
                try t.expectEqualStrings("system", try common.text(msgs[0], "role"));
                try t.expectEqualStrings("hello", try common.text(msgs[1], "content"));
                if (round == 1) {
                    const call = (try common.list(j.get(msgs[2], "tool_calls").?))[0];
                    try t.expectEqualStrings("call_1", try common.text(call, "id"));
                    try t.expectEqualStrings("{\"q\":1}", try common.text(j.get(call, "function").?, "arguments"));
                    try t.expectEqualStrings("tool", try common.text(msgs[3], "role"));
                    try t.expectEqualStrings("call_1", try common.text(msgs[3], "tool_call_id"));
                    try t.expectEqualStrings("found", try common.text(msgs[3], "content"));
                }
                if (round == 2) {
                    try req.respond(
                        \\{"error":{"message":"Provider returned error","metadata":{"raw":"This model is not available in your region. fixture-router-key"}}}
                    , .{ .status = .forbidden, .keep_alive = false });
                    continue;
                }
                const response = if (round == 0)
                    ": OPENROUTER PROCESSING\n\ndata: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"lookup\",\"arguments\":\"{\\\"q\\\":\"}}]}}]}\n\n" ++
                        "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"1}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\ndata: [DONE]\n\n"
                else
                    "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"answer\"},\"finish_reason\":\"stop\"}]}\n\n" ++
                        "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":12,\"completion_tokens\":3,\"total_tokens\":15}}\n\ndata: [DONE]\n\n";
                try req.respond(response, .{ .keep_alive = false, .extra_headers = &.{.{ .name = "content-type", .value = "text/event-stream" }} });
            }
        }
    };
    const official = try requestAddress(a, cfg.providers.Id.openrouter.baseUrl(), .chat);
    try t.expectEqualStrings("https://openrouter.ai/api/v1/chat/completions", official);
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const base = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/api/v1", .{server.socket.address.getPort()});
    const config: cfg.Config = .{ .provider = .{ .base_url = base, .kind = .openrouter }, .model = .{ .name = Fixture.model, .context_tokens = 128000, .protocol = .chat }, .limits = .{ .request_timeout_ms = 5000 } };
    var client = try Client.init(t.allocator, io, &config, "fixture-router-key");
    defer client.deinit();
    client.session_id = @splat('a'); // Even an attached Thin session must not be identified as OpenCode/Codex.
    var fixture = try Io.concurrent(io, Fixture.serve, .{&server});
    defer fixture.cancel(io) catch {};
    var req = support.request(.chat);
    req.scope = .{ .connection = base, .model = Fixture.model, .protocol = .chat };
    const user: p.Message = .{ .role = .user, .blocks = &.{.{ .text = "hello" }} };
    req.messages = &.{user};
    var events: support.Recorder = .{};
    const first = try client.model().call(a, req, events.sink());
    try t.expect(first == .success and first.success.finish == .tool_calls);
    try t.expectEqual(@as(usize, 2), events.drafts);
    try t.expectEqualStrings("call_1", first.success.message.blocks[0].tool_call.id);
    req.messages = &.{ user, first.success.message, .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "call_1", .text = "found" } }} } };
    const answer = try client.model().call(a, req, events.sink());
    try t.expect(answer == .success and answer.success.finish == .stop);
    const denied = try client.model().call(a, req, events.sink());
    try t.expect(denied == .failure and denied.failure.kind == .model and denied.failure.http_status == 403);
    try t.expect(std.mem.find(u8, denied.failure.message, "unavailable in your region") != null);
    try t.expect(std.mem.find(u8, denied.failure.message, "fixture-router-key") == null);
    try fixture.await(io);
    try t.expectEqualStrings("answer", answer.success.message.blocks[0].text);
    try t.expectEqual(@as(?u64, 15), answer.success.usage.total());
    try t.expectEqual(@as(usize, 3), events.drafts);
    try t.expectEqual(@as(?u64, 12), events.usage.input_tokens);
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
test "HTTP error details check actual Codex secrets before clipping and fail closed on escaped unknown shapes" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const credential: codex_auth.RequestCredential = .{ .access_token = try a.dupe(u8, "rotated-token"), .account_id = try a.dupe(u8, "account-secret"), .redaction_refresh_token = try a.dupe(u8, "refresh-secret") };
    const secrets = requestSecrets("Bearer rotated-token", &credential);
    const policy: common.ErrorText = .{ .secrets = &secrets };
    const prefix: [common.raw_max - 4]u8 = @splat('x');
    for ([_][]const u8{
        "{\"error\":{\"message\":\"" ++ prefix ++ "rotated-token\"}}",
        "{\"error\":{\"message\":\"account-\\u0073ecret\"}}",
        "{\"response\":{\"error\":{\"message\":\"refresh-secret\"}}}",
        "plain " ++ prefix ++ "refresh-secret",
        "{\"unrecognized\":\"account-\\nsecret\"}",
        "{\"message\":\"refresh-\\u0073ecret\"", // malformed JSON, never a literal fallback
    }) |body| {
        const f = classifyHttpErrorWith(a, 401, body, policy).failure;
        try t.expectEqualStrings(common.ErrorText.withheld, f.message);
        try t.expectEqual(p.FailureKind.authentication, f.kind);
    }
    const safe = classifyHttpErrorWith(a, 403, "{\"error\":{\"message\":\"quota unavailable\"},\"usage\":{\"output_tokens\":2,\"debug\":\"rotated-token\"}}", policy).failure;
    try t.expectEqualStrings("quota unavailable", safe.message);
    try t.expectEqual(@as(?u64, 2), safe.usage.output_tokens);
    try t.expect(safe.raw_usage_json == null);
    try t.expectEqualStrings("plain upstream cause", classifyHttpErrorWith(a, 502, "\nplain upstream cause\r\nsecond", policy).failure.message);
}

test "Anthropic SSE preserves ordinary provider messages but not the request key in an escaped message" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const secrets = requestSecrets("Bearer example-key", null);
    for ([_]struct { body: []const u8, message: []const u8 }{
        .{ .body = "ordinary \\u539f\\u56e0", .message = "ordinary 原因" },
        .{ .body = "example-\\u006bey", .message = common.ErrorText.withheld },
    }) |case| {
        var stream = anthropic.Stream.init(a, .{ .connection = "fixture", .model = "fixture", .protocol = .anthropic }, .{});
        stream.error_policy = .{ .secrets = &secrets };
        const data = try std.mem.concat(a, u8, &.{ "{\"type\":\"error\",\"error\":{\"type\":\"authentication_error\",\"message\":\"", case.body, "\"}}" });
        try stream.feed("error", data);
        const f = (try stream.finish()).failure;
        try t.expectEqual(p.FailureKind.authentication, f.kind);
        try t.expectEqualStrings(case.message, f.message);
    }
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

test "OpenRouter regional denial preserves status and usage without exposing raw provider data" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body =
        \\{"error":{"message":"Provider returned error","metadata":{"raw":"This model is not available in your region. fixture-token"}},"usage":{"prompt_tokens":3}}
    ;
    for ([_]u16{ 403, 502 }) |status| {
        const f = classifyProviderError(a, status, body, .{ .secrets = &.{"fixture-token"} }, .openrouter).failure;
        try std.testing.expect(f.kind == .model and f.http_status == status and f.usage.input_tokens == 3);
        try std.testing.expect(std.mem.find(u8, f.message, "/model") != null and std.mem.find(u8, f.message, "fixture-token") == null);
    }
    try std.testing.expect(classifyProviderError(a, 502, "{\"error\":{\"message\":\"Regional gateway returned 502\"}}", .{}, .openrouter).failure.kind == .server);
    try std.testing.expect(classifyProviderError(a, 401, body, .{}, .openrouter).failure.kind == .authentication);
    try std.testing.expect(classifyProviderError(a, 403, body, .{}, .openai).failure.kind == .authentication);
    try std.testing.expect(classifyProviderError(a, 403, "{\"error\":{\"message\":\"key rejected\"}}", .{}, .openrouter).failure.kind == .authentication);
}

test "all streaming protocols reject input after a parse error or failed finish" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ chat, responses, anthropic }, [_]p.Protocol{ .chat, .responses, .anthropic }) |codec, protocol| {
        const scope: p.ReplayScope = .{ .connection = "fixture", .model = "fixture", .protocol = protocol };
        var invalid = codec.Stream.init(arena.allocator(), scope, .{});
        try std.testing.expectError(error.InvalidEvent, invalid.feed("", "[]"));
        try std.testing.expectError(error.InvalidStreamState, invalid.feed("", "{}"));
        try std.testing.expectError(error.InvalidStreamState, invalid.finish());

        var truncated = codec.Stream.init(arena.allocator(), scope, .{});
        try std.testing.expectError(error.TruncatedStream, truncated.finish());
        try std.testing.expectError(error.InvalidStreamState, truncated.feed("", "{}"));
        try std.testing.expectError(error.InvalidStreamState, truncated.finish());
    }
}
