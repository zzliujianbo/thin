const quota_credential = @import("provider_quota.zig").Credential;
const quota_test_key = "synthetic-quota-key-only";
const quota_test_config =
    \\{"llm":{"default":"one/m","providers":{"one":{"base_url":"https://api.deepseek.com","api_key":"synthetic-quota-key-only","models":{"m":{"protocol":"chat","context_tokens":8192}}},"two":{"base_url":"https://api.deepseek.com","api_key":"synthetic-second-key","models":{"n":{"protocol":"chat","context_tokens":8192}}}}}}
;

fn awaitQuota(session: *Session) !void {
    const start = std.Io.Clock.awake.now(session.io);
    while (true) {
        _ = session.pollQuota();
        if (session.quota_job == null) return;
        if (start.untilNow(session.io, .awake).toMilliseconds() > 3000) return error.QuotaTestTimeout;
        try std.Io.sleep(session.io, .fromMilliseconds(1), .awake);
    }
}

test "quota lifecycle competing owners share admission and stale data without replay" {
    const Fake = struct {
        var calls: std.atomic.Value(u32) = .init(0);
        var release: std.atomic.Value(bool) = .init(false);
        var fail: std.atomic.Value(bool) = .init(false);
        fn fetch(job: *quota_refresh.Job, credential: quota_credential) !quota.View {
            _ = calls.fetchAdd(1, .acq_rel);
            if (credential != .api_key or !std.mem.eql(u8, credential.api_key, quota_test_key)) return error.WrongAlias;
            const start = std.Io.Clock.awake.now(job.root.io);
            while (!release.load(.acquire)) {
                if (job.cancel.isRequested() or start.untilNow(job.root.io, .awake).toMilliseconds() > 3000) return error.Canceled;
                try std.Io.sleep(job.root.io, .fromMilliseconds(1), .awake);
            }
            if (fail.load(.acquire)) return error.SyntheticFailure;
            return .{ .provider = job.id, .status = .ready, .cny = try quota.Amount.parse("10.0100") };
        }
    };
    Fake.calls.store(0, .release);
    Fake.release.store(false, .release);
    Fake.fail.store(false, .release);
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    try writeSessionTestConfig(fixture.tmp.dir, quota_test_config);
    var first = try fixture.open(.{ .quota_fetch = Fake.fetch });
    defer first.deinit();
    var other = try fixture.open(.{ .quota_fetch = Fake.fetch });
    defer other.deinit();
    _ = first.pollQuota();
    _ = other.pollQuota();
    // Both startup owners returned before the fake GET finished.
    try std.testing.expect(first.quota_job != null and other.quota_job != null);
    try std.testing.expectEqual(.loading, first.connection().current().quota.status);
    Fake.release.store(true, .release);
    try awaitQuota(&first);
    try awaitQuota(&other);
    try std.testing.expectEqual(@as(u32, 1), Fake.calls.load(.acquire));
    try std.testing.expectEqualDeep(first.quotaView(), other.quotaView());
    const fresh = first.quotaView();
    try std.testing.expect(!fresh.stale and fresh.updated_unix != null);
    try std.testing.expectEqualStrings("10.0100", fresh.cny.?.text());

    first.requestQuota(); // viewer reattach rechecks disk without a GET
    try awaitQuota(&first);
    Session.persistNotify(&first, .{ .event = .{ .usage = .{ .purpose = .normal, .protocol = .chat, .value = .{} } } });
    _ = first.pollQuota();
    try std.testing.expect(first.quota_due and first.quota_job == null);
    try std.testing.expectEqual(@as(u32, 1), Fake.calls.load(.acquire));

    // Age only the durable claim; the model-result demand above will now run.
    const key = quota_cache.account(.deepseek, quota_test_key);
    var cancel: p.Cancellation = .{};
    {
        var lease = try quota_cache.Lease.open(first.store.root, key, &cancel);
        defer lease.close();
        const bytes = try lease.root.readBinary(first.allocator, "state.json", 8192);
        defer first.allocator.free(bytes);
        try std.testing.expect(std.mem.find(u8, bytes, quota_test_key) == null);
        try std.testing.expect(std.mem.find(u8, lease.root.path, quota_test_key) == null);
        var rec = (try lease.load(.deepseek)).?;
        rec.attempt_ms = 0;
        try lease.save(rec);
    }
    first.quota_next_ms = 0;
    Fake.fail.store(true, .release);
    try awaitQuota(&first);
    try std.testing.expectEqual(@as(u32, 2), Fake.calls.load(.acquire));
    const stale = first.quotaView();
    try std.testing.expectEqual(.ready, stale.status);
    try std.testing.expect(stale.stale);
    try std.testing.expectEqual(fresh.updated_unix, stale.updated_unix);
    try std.testing.expectEqualDeep(fresh.cny, stale.cny);
    other.requestQuota();
    try awaitQuota(&other);
    try std.testing.expectEqualDeep(stale, other.quotaView());
    try std.testing.expectEqual(@as(u32, 2), Fake.calls.load(.acquire));
}

test "quota lifecycle cancels on model change and joins exact second account on shutdown" {
    const Gate = struct {
        var entered: std.atomic.Value(u32) = .init(0);
        var canceled: std.atomic.Value(u32) = .init(0);
        fn fetch(job: *quota_refresh.Job, credential: quota_credential) !quota.View {
            const n = entered.fetchAdd(1, .acq_rel);
            if (!std.mem.eql(u8, credential.api_key, if (n == 0) quota_test_key else "synthetic-second-key")) return error.WrongAlias;
            const start = std.Io.Clock.awake.now(job.root.io);
            while (!job.cancel.isRequested()) {
                if (start.untilNow(job.root.io, .awake).toMilliseconds() > 2500) return error.QuotaTestTimeout;
                try std.Io.sleep(job.root.io, .fromMilliseconds(1), .awake);
            }
            _ = canceled.fetchAdd(1, .acq_rel);
            return .{ .provider = .deepseek, .status = .ready, .usd = try quota.Amount.parse("12345") }; // late response
        }
        fn wait(session: *Session, count: u32) !void {
            const start = std.Io.Clock.awake.now(session.io);
            while (entered.load(.acquire) != count) {
                _ = session.pollQuota();
                if (start.untilNow(session.io, .awake).toMilliseconds() > 1800) return error.QuotaTestTimeout;
                try std.Io.sleep(session.io, .fromMilliseconds(1), .awake);
            }
        }
    };
    Gate.entered.store(0, .release);
    Gate.canceled.store(0, .release);
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    try writeSessionTestConfig(fixture.tmp.dir, quota_test_config);
    var session = try fixture.open(.{ .quota_fetch = Gate.fetch });
    defer session.deinit();
    try Gate.wait(&session, 1);
    try session.selectRegistryModel("two/n");
    try Gate.wait(&session, 2);
    try std.testing.expect(session.connection().current().quota.usd == null);
    try session.closeQuota();
    try std.testing.expect(session.quota_job == null);
    try std.testing.expectEqual(@as(u32, 2), Gate.canceled.load(.acquire));
}

test "quota lifecycle rejects malformed cached projections before slicing or terminal display" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    var session = try fixture.open(.{});
    defer session.deinit();
    var cancel: p.Cancellation = .{};
    var lease = try quota_cache.Lease.open(session.store.root, quota_cache.account(.deepseek, quota_test_key), &cancel);
    defer lease.close();
    const amount = try quota.Amount.parse("1.23");
    const valid: quota.View = .{ .provider = .deepseek, .status = .ready, .updated_unix = 2, .usd = amount };
    for (0..7) |i| {
        var bad = valid;
        switch (i) {
            0 => bad.usd.?.len = 255,
            1 => bad.usd.?.bytes[0] = 0x1b,
            2 => bad.usd.?.bytes[31] = 0x1b,
            3 => bad.primary = .{ .used_percent = 101 },
            4 => bad.secondary = .{ .used_percent = 0, .reset_unix = -1 },
            5 => bad.updated_unix = -1,
            6 => bad.provider = .opencode_go,
            else => unreachable,
        }
        try lease.save(.{ .attempt_ms = 0, .view = bad });
        try std.testing.expectError(error.InvalidQuotaCache, lease.load(.deepseek));
    }
}

const QuotaCodexFixture = struct {
    const token_a = "fixture.eyJodHRwczovL2FwaS5vcGVuYWkuY29tL2F1dGgiOnsiY2hhdGdwdF9hY2NvdW50X2lkIjoiZml4dHVyZS1hY2NvdW50In19.sig";
    const token_b = "fixture.eyJodHRwczovL2FwaS5vcGVuYWkuY29tL2F1dGgiOnsiY2hhdGdwdF9hY2NvdW50X2lkIjoiZml4dHVyZS1hY2NvdW50LWIifX0.sig";
    fn config(comptime token: []const u8, comptime expires: []const u8) []const u8 {
        return "{\"llm\":{\"default\":\"cx/m\",\"providers\":{\"cx\":{\"base_url\":\"https://chatgpt.com/backend-api/codex\",\"kind\":\"openai_codex\",\"codex_oauth\":{\"access_token\":\"" ++ token ++ "\",\"refresh_token\":\"never-use-this-refresh\",\"expires_at_ms\":" ++ expires ++ "},\"models\":{\"m\":{\"protocol\":\"responses\",\"context_tokens\":8192}}}}}}";
    }
};

test "quota lifecycle Codex reads latest exact alias without rotating credentials" {
    const F = QuotaCodexFixture;
    const Fake = struct {
        var calls: std.atomic.Value(u32) = .init(0);
        fn fetch(job: *quota_refresh.Job, credential: quota_credential) !quota.View {
            _ = calls.fetchAdd(1, .acq_rel);
            if (job.id != .openai_codex or credential != .codex or credential.codex.redaction_refresh_token != null) return error.WrongCredential;
            const first = calls.load(.acquire) == 1;
            if (!std.mem.eql(u8, credential.codex.access_token, if (first) F.token_b else F.token_a) or
                !std.mem.eql(u8, credential.codex.account_id, if (first) "fixture-account-b" else "fixture-account")) return error.WrongCredential;
            return .{ .provider = .openai_codex, .status = .ready, .available = true, .primary = .{ .used_percent = 12 } };
        }
    };
    Fake.calls.store(0, .release);
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    try writeSessionTestConfig(fixture.tmp.dir, F.config(F.token_a, "4102444800000"));
    var session = try fixture.open(.{ .quota_fetch = Fake.fetch });
    defer session.deinit();
    try writeSessionTestConfig(fixture.tmp.dir, F.config(F.token_b, "4102444800000"));
    try awaitQuota(&session);
    try std.testing.expectEqual(.ready, session.quotaView().status);
    try std.testing.expectEqual(@as(u32, 1), Fake.calls.load(.acquire));
    // Same selected alias now resolves to account A with an expired access
    // token. Reattach never shows B's cached allowance or invokes token refresh.
    const expired = F.config(F.token_a, "1");
    try writeSessionTestConfig(fixture.tmp.dir, expired);
    const old_binding = session.quota_binding;
    session.requestQuota();
    try std.testing.expect(session.quota_binding != old_binding);
    try std.testing.expectEqual(.loading, session.quotaView().status);
    try std.testing.expect(session.quotaView().primary == null);
    try awaitQuota(&session);
    try std.testing.expectEqual(.unavailable, session.quotaView().status);
    try std.testing.expect(session.quotaView().primary == null);
    try std.testing.expectEqual(@as(u32, 1), Fake.calls.load(.acquire));
    const disk = try session.store.root.readBinary(session.allocator, cfg.file_name, 8192);
    defer session.allocator.free(disk);
    try std.testing.expectEqualStrings(expired, disk);
    // Primary renewed the same account. No claim or owner-local gate was spent
    // by the expired credential, so ordinary usage can fetch immediately.
    var cancel: p.Cancellation = .{};
    {
        var lease = try quota_cache.Lease.open(session.store.root, quota_cache.account(.openai_codex, "fixture-account"), &cancel);
        defer lease.close();
        try std.testing.expect((try lease.load(.openai_codex)) == null);
    }
    try writeSessionTestConfig(fixture.tmp.dir, F.config(F.token_a, "4102444800000"));
    session.quota_request_completed.store(true, .release);
    try awaitQuota(&session);
    try std.testing.expectEqual(.ready, session.quotaView().status);
    try std.testing.expectEqual(@as(u32, 2), Fake.calls.load(.acquire));
}

test "quota lifecycle a Codex attach fences an in-flight account and coalesces same-account reads" {
    const F = QuotaCodexFixture;
    const Gate = struct {
        var entered: std.atomic.Value(u32) = .init(0);
        var release: std.atomic.Value(u32) = .init(0);
        fn fetch(job: *quota_refresh.Job, c: quota_credential) !quota.View {
            const n = entered.fetchAdd(1, .acq_rel) + 1;
            if (n > 2 or c != .codex or !std.mem.eql(u8, c.codex.access_token, if (n == 1) F.token_a else F.token_b)) return error.WrongCredential;
            const start = std.Io.Clock.awake.now(job.root.io);
            while (release.load(.acquire) < n) {
                if (job.cancel.isRequested() or start.untilNow(job.root.io, .awake).toMilliseconds() > 3000) return error.Canceled;
                try std.Io.sleep(job.root.io, .fromMilliseconds(1), .awake);
            }
            return .{ .provider = job.id, .status = .ready, .primary = .{ .used_percent = @intCast(n) } };
        }
        fn wait(s: *Session, n: u32) !void {
            const start = std.Io.Clock.awake.now(s.io);
            while (entered.load(.acquire) < n) {
                _ = s.pollQuota();
                try std.testing.expect(s.quotaView().primary == null);
                if (start.untilNow(s.io, .awake).toMilliseconds() > 2500) return error.QuotaTestTimeout;
                try std.Io.sleep(s.io, .fromMilliseconds(1), .awake);
            }
        }
    };
    Gate.entered.store(0, .release);
    Gate.release.store(0, .release);
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    try writeSessionTestConfig(fixture.tmp.dir, F.config(F.token_a, "4102444800000"));
    var session = try fixture.open(.{ .quota_fetch = Gate.fetch });
    defer session.deinit();
    // While auth is locked, repeated attaches revoke only the pre-admission
    // worker. The owner must neither join it inline nor start overlapping jobs.
    {
        var tx = try session.store.beginTransaction(null, 1000);
        defer tx.deinit();
        _ = session.pollQuota();
        const pending = session.quota_job.?;
        for (0..8) |_| session.requestQuota();
        try std.testing.expect(pending == session.quota_job.? and pending.cancel.isRequested() and session.quota_due);
        try std.testing.expectEqual(@as(u32, 0), Gate.entered.load(.acquire));
    }
    try Gate.wait(&session, 1);
    try writeSessionTestConfig(fixture.tmp.dir, F.config(F.token_b, "4102444800000"));
    session.quota_binding = std.math.maxInt(u64);
    session.requestQuota();
    try std.testing.expectEqual(@as(u64, 1), session.quota_binding);
    // Even identical loading snapshots must advance the host watch revision.
    try std.testing.expect(session.pollQuota());
    try std.testing.expect(!session.pollQuota());
    Gate.release.store(1, .release);
    try Gate.wait(&session, 2);
    try std.testing.expect(session.quotaView().primary == null);
    const admitted = session.quota_job.?;
    for (0..8) |_| session.requestQuota();
    try std.testing.expect(admitted == session.quota_job.? and session.quota_due);
    Gate.release.store(2, .release);
    try awaitQuota(&session);
    try std.testing.expectEqual(@as(u8, 2), session.quotaView().primary.?.used_percent);
    try std.testing.expectEqual(@as(u32, 2), Gate.entered.load(.acquire));
}

test "quota lifecycle repairs malformed data after a shared cooldown but never repairs read refusals" {
    const Fake = struct {
        var calls: std.atomic.Value(u32) = .init(0);
        fn fetch(job: *quota_refresh.Job, _: quota_credential) !quota.View {
            _ = calls.fetchAdd(1, .acq_rel);
            return .{ .provider = job.id, .status = .ready, .available = true };
        }
    };
    Fake.calls.store(0, .release);
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    try writeSessionTestConfig(fixture.tmp.dir, quota_test_config);
    var session = try fixture.open(.{ .quota_fetch = Fake.fetch });
    defer session.deinit();
    const key = quota_cache.account(.deepseek, quota_test_key);
    var cancel: p.Cancellation = .{};
    for ([_][]const u8{ "{", "{\"attempt_ms\":0}", "{\"attempt_ms\":0,\"view\":{\"provider\":\"openai\",\"status\":\"ready\",\"available\":true}}" }) |bad| {
        {
            var lease = try quota_cache.Lease.open(session.store.root, key, &cancel);
            defer lease.close();
            try lease.root.writeMode("state.json", bad, true, 0o600);
        }
        session.requestQuota();
        try awaitQuota(&session);
        try std.testing.expectEqual(.unavailable, session.quotaView().status);
        try std.testing.expect(session.quotaView().available == null and session.quota_due);
    }
    var other = try fixture.open(.{ .quota_fetch = Fake.fetch });
    defer other.deinit();
    try awaitQuota(&other);
    try std.testing.expect(other.quota_due and other.quota_next_ms == session.quota_next_ms);
    try std.testing.expectEqual(@as(u32, 0), Fake.calls.load(.acquire));
    {
        var lease = try quota_cache.Lease.open(session.store.root, key, &cancel);
        defer lease.close();
        var rec = (try lease.load(.deepseek)).?;
        try std.testing.expect(rec.retry_after_cooldown and rec.attempt_ms != 0);
        rec.attempt_ms = 0; // simulate expiry without waiting a minute
        try lease.save(rec);
    }
    session.quota_next_ms = 0;
    other.quota_next_ms = 0;
    try awaitQuota(&session);
    try awaitQuota(&other);
    try std.testing.expectEqual(.ready, session.quotaView().status);
    try std.testing.expectEqualDeep(session.quotaView(), other.quotaView());
    try std.testing.expectEqual(@as(u32, 1), Fake.calls.load(.acquire));
    const oversized: [8193]u8 = @splat('x');
    {
        var lease = try quota_cache.Lease.open(session.store.root, key, &cancel);
        defer lease.close();
        try lease.root.writeMode("state.json", &oversized, true, 0o600);
    }
    session.requestQuota();
    try awaitQuota(&session);
    try std.testing.expectEqual(.unavailable, session.quotaView().status);
    try std.testing.expect(session.quotaView().available == null and !session.quota_due);
    try std.testing.expectEqual(@as(u32, 1), Fake.calls.load(.acquire));
    var lease = try quota_cache.Lease.open(session.store.root, key, &cancel);
    defer lease.close();
    try std.testing.expectError(error.FileTooLarge, lease.load(.deepseek));
}

test "quota lifecycle expires a window locally without manufacturing fresh usage" {
    var view: quota.View = .{ .provider = .opencode_go, .status = .ready, .available = false, .primary = .{ .used_percent = 100, .reset_unix = 10 }, .secondary = .{ .used_percent = 52, .reset_unix = 30 }, .updated_unix = 5 };
    try std.testing.expect(!quota_refresh.expire(&view, 9));
    try std.testing.expect(quota_refresh.expire(&view, 10));
    try std.testing.expect(view.primary == null and view.available == null and view.stale);
    try std.testing.expectEqual(@as(u8, 52), view.secondary.?.used_percent);
    try std.testing.expectEqual(@as(?i64, 5), view.updated_unix);
    try std.testing.expect(!quota_refresh.expire(&view, 29));
}
