test "provider quota preserves decimal balances and rejects unsafe or ambiguous values" {
    const body =
        \\{"is_available":false,"balance_infos":[{"currency":"USD","total_balance":"-0.0100"},{"currency":"CNY","total_balance":"9007199254740993.01","granted_balance":"0"}]}
    ;
    const v = try parse(std.testing.allocator, .deepseek, body, null);
    try std.testing.expect(v.provider == .deepseek and v.status == .ready and v.available == false);
    try std.testing.expectEqualStrings("-0.0100", v.usd.?.text());
    try std.testing.expectEqualStrings("9007199254740993.01", v.cny.?.text());
    try std.testing.expect(v.primary == null and v.updated_unix == null and !v.stale);
    for ([_][]const u8{ "", "-", "1.", ".1", "1e3", "1.2.3", "12\r3", "123456789012345678901234567890123" }) |bad|
        try std.testing.expectError(error.InvalidAmount, quota.Amount.parse(bad));
    const dup =
        \\{"is_available":true,"balance_infos":[{"currency":"USD","total_balance":"1"},{"currency":"USD","total_balance":"2"}]}
    ;
    try std.testing.expectError(error.InvalidQuota, parse(std.testing.allocator, .deepseek, dup, null));
    const oversized: [max_body + 1]u8 = @splat(' ');
    try std.testing.expectError(error.InvalidQuota, parse(std.testing.allocator, .deepseek, &oversized, null));
}

test "provider quota Codex validates account and never substitutes extra limits" {
    const body =
        \\{"account_id":"account-A","rate_limit":{"allowed":false,"primary_window":null,"secondary_window":{"used_percent":100,"limit_window_seconds":604800,"reset_at":1900000000}},"additional_rate_limits":[{"primary_window":{"used_percent":3}}],"credits":{"balance":"22"}}
    ;
    const v = try parse(std.testing.allocator, .openai_codex, body, "account-A");
    try std.testing.expect(v.primary == null and v.usd == null and v.available == false);
    try std.testing.expectEqual(@as(u8, 100), v.secondary.?.used_percent);
    try std.testing.expect(v.secondary.?.duration_seconds == 604800 and v.secondary.?.reset_unix == 1900000000);
    try std.testing.expectError(error.WrongQuotaAccount, parse(std.testing.allocator, .openai_codex, body, "account-B"));
    try std.testing.expectError(error.InvalidQuota, parse(std.testing.allocator, .openai_codex, "{\"additional_rate_limits\":[]}", "account-A"));
    const bad =
        \\{"rate_limit":{"allowed":true,"primary_window":{"used_percent":101,"limit_window_seconds":3600,"reset_at":100}}}
    ;
    try std.testing.expectError(error.InvalidQuota, parse(std.testing.allocator, .openai_codex, bad, "a"));
}

test "provider quota Go uses reported percentages, UTC resets and calendar month" {
    const body =
        \\{"usage":{"rolling":{"status":"ok","percent":30,"resetsAt":"2026-11-21T15:00:00.000Z"},"weekly":{"status":"rate-limited","percent":100,"resetsAt":"2026-11-23T00:00:00Z"},"monthly":{"status":"ok","percent":50,"resetsAt":"2026-12-01T00:00:00Z"}}}
    ;
    const v = try parse(std.testing.allocator, .opencode_go, body, null);
    try std.testing.expect(v.available == false and v.primary.?.used_percent == 30 and v.secondary.?.used_percent == 100 and v.monthly.?.used_percent == 50);
    try std.testing.expect(v.primary.?.duration_seconds == 18000 and v.primary.?.reset_unix == 1795273200);
    try std.testing.expect(v.monthly.?.duration_seconds == null and v.monthly.?.reset_unix == 1796083200);
    try std.testing.expectEqual(@as(i64, 951825600), try resetTime("2000-02-29T12:00:00Z"));
    try std.testing.expectError(error.InvalidQuota, resetTime("2100-02-29T12:00:00Z"));
    try std.testing.expectError(error.InvalidQuota, resetTime("2026-11-21T15:00:00.Z"));
    try std.testing.expectError(error.InvalidQuota, parse(std.testing.allocator, .opencode_go, "{\"usage\":{}}", null));
}

test "provider quota GET admits only official destinations and the matching credential type" {
    const Probe = struct {
        url: []const u8,
        codex: bool,
        calls: usize = 0,
        cancel_after: ?*Cancellation = null,
        timeout_on_request: bool = false,

        fn request(self: *@This(), a: std.mem.Allocator, url: []const u8, headers: []const std.http.Header, payload: ?[]const u8, timeout: u32, limit: usize, cancel: *const Cancellation) !curl.Response {
            self.calls += 1;
            try std.testing.expectEqualStrings(self.url, url);
            try std.testing.expect(payload == null and !cancel.isRequested() and timeout > 0 and timeout <= 5000 and limit == 64 * 1024);
            try std.testing.expectEqualStrings("Authorization", headers[0].name);
            try std.testing.expectEqualStrings(if (self.codex) "Bearer sample-token" else "Bearer sample-key", headers[0].value);
            try std.testing.expectEqual(@as(usize, if (self.codex) 4 else 3), headers.len);
            if (self.codex) {
                try std.testing.expectEqualStrings("ChatGPT-Account-Id", headers[3].name);
                try std.testing.expectEqualStrings("account-A", headers[3].value);
            }
            if (self.timeout_on_request) return error.Timeout;
            if (self.cancel_after) |c| c.cancel();
            // No second call on redirect and no attempt to parse the error body.
            return .{ .status = 302, .body = try a.dupe(u8, "not JSON") };
        }
    };
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var token = "sample-token".*;
    var account = "account-A".*;
    const pair: codex_auth.RequestCredential = .{ .access_token = &token, .account_id = &account };
    for ([_]struct { Id, []const u8 }{
        .{ .openai_codex, "https://chatgpt.com/backend-api/wham/usage" },
        .{ .deepseek, "https://api.deepseek.com/user/balance" },
        .{ .opencode_go, "https://opencode.ai/inference/go/v1/usage" },
    }) |case| {
        const id, const url = case;
        var client = try Client.init(a, std.testing.io, &env, id, id.baseUrl(), null);
        defer client.deinit();
        var probe: Probe = .{ .url = url, .codex = id == .openai_codex };
        const key: Credential = .{ .api_key = "sample-key" };
        const codex: Credential = .{ .codex = &pair };
        const good = if (probe.codex) codex else key;
        var cancel: Cancellation = .{};
        try std.testing.expectError(error.Timeout, client.fetchWith(&probe, good, &cancel, 0));
        try std.testing.expectError(error.InvalidCredential, client.fetchWith(&probe, if (probe.codex) key else codex, &cancel, 5000));
        if (!probe.codex) try std.testing.expectError(error.InvalidCredential, client.fetchWith(&probe, .{ .api_key = "x\r\nbad" }, &cancel, 5000));
        try std.testing.expectEqual(@as(usize, 0), probe.calls);
        try std.testing.expectError(error.QuotaHttpStatus, client.fetchWith(&probe, good, &cancel, 5000));
        probe.timeout_on_request = true;
        try std.testing.expectError(error.Timeout, client.fetchWith(&probe, good, &cancel, 5000));
        probe.timeout_on_request = false;
        probe.cancel_after = &cancel;
        try std.testing.expectError(error.Canceled, client.fetchWith(&probe, good, &cancel, 5000));
        try std.testing.expectError(error.Canceled, client.fetchWith(&probe, good, &cancel, 5000));
        try std.testing.expectEqual(@as(usize, 3), probe.calls);
    }
    for ([_]struct { Id, []const u8 }{
        .{ .opencode_zen, Id.opencode_zen.baseUrl() },                              .{ .openai, Id.openai.baseUrl() },
        .{ .openrouter, Id.openrouter.baseUrl() },                                  .{ .openrouter, Id.deepseek.baseUrl() },
        .{ .bailian, Id.bailian.baseUrl() },                                        .{ .bailian, Id.deepseek.baseUrl() },
        .{ .openai_codex, "https://chatgpt.com@mirror.invalid/backend-api/codex" }, .{ .deepseek, "https://api.deepseek.com.mirror.invalid/v1" },
        .{ .deepseek, Id.opencode_go.baseUrl() },                                   .{ .opencode_go, Id.opencode_zen.baseUrl() },
    }) |case| try std.testing.expectError(error.UnsupportedQuotaProvider, Client.init(a, std.testing.io, &env, case[0], case[1], null));
}
