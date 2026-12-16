test "connection retry focused: real direct and proxy refusal recovery cap cancel timeout and no POST replay" {
    const Case = struct {
        // null stays refused; 0 starts listening immediately; N starts after
        // the real Nth refusal, at entry to (not instead of) its backoff.
        enable_on: ?usize = null,
        cancel_on: ?usize = null,
        mode: @FieldType(Server, "mode") = .success,
        timeout_ms: u32 = 4000,
        kind: ?p.FailureKind = null,
        attempts: u8,
        sleeps: usize,
        retries: usize = test_delays_ms.len,
        exhausted: ?p.PreSendFailure = null,
    };
    const cases = [_]Case{
        .{ .enable_on = 1, .attempts = 2, .sleeps = 1 },
        .{ .kind = .transport, .attempts = 2, .sleeps = 1, .retries = 1, .exhausted = .pre_connect },
        .{ .enable_on = 2, .attempts = 3, .sleeps = 2 },
        .{ .enable_on = 3, .attempts = 4, .sleeps = 3 },
        .{ .kind = .transport, .attempts = 4, .sleeps = 3, .exhausted = .pre_connect },
        .{ .enable_on = 2, .mode = .before_head, .kind = .transport, .attempts = 3, .sleeps = 2 },
        .{ .kind = .transport, .attempts = 1, .sleeps = 0, .retries = 0 },
        .{ .kind = .canceled, .cancel_on = 1, .attempts = 1, .sleeps = 1 },
        .{ .kind = .canceled, .cancel_on = 2, .attempts = 2, .sleeps = 2 },
        .{ .kind = .canceled, .cancel_on = 3, .attempts = 3, .sleeps = 3 },
        .{ .kind = .timeout, .timeout_ms = 450, .attempts = 3, .sleeps = 3 },
        .{ .kind = .timeout, .timeout_ms = 40, .attempts = 1, .sleeps = 1 },
        .{ .kind = .timeout, .timeout_ms = 155, .attempts = 2, .sleeps = 2 },
        .{ .enable_on = 0, .mode = .before_head, .kind = .transport, .attempts = 1, .sleeps = 0 },
        .{ .enable_on = 0, .mode = .mid_stream, .kind = .transport, .attempts = 1, .sleeps = 0 },
        .{ .enable_on = 0, .mode = .rate_limit, .kind = .rate_limit, .attempts = 1, .sleeps = 0 },
        .{ .enable_on = 0, .mode = .server_error, .kind = .server, .attempts = 1, .sleeps = 0 },
    };
    for ([_]bool{ false, true }) |proxy| for (cases) |case| {
        var backend = Io.Threaded.init(t.allocator, .{ .concurrent_limit = .limited(8) });
        defer backend.deinit();
        const real = backend.io();
        var table = real.vtable.*;
        table.sleep = observeSleep;
        const io: Io = .{ .userdata = real.userdata, .vtable = &table };
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const socket = try bound(real);
        var listener: Io.net.Server = .{ .socket = socket, .options = {} };
        defer listener.deinit(real);
        const origin = try bound(real);
        defer origin.close(real);
        const port = socket.address.getPort();
        // The forward proxy terminates HTTP itself. Its apparent destination
        // is a different reserved port which never listens, not an external URL.
        const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{if (proxy) origin.address.getPort() else port});
        const target = try std.fmt.allocPrint(a, "{s}/chat/completions", .{if (proxy) url else ""});
        var server: Server = .{ .io = real, .listener = listener, .target = target, .mode = case.mode };
        if (case.enable_on == 0) try server.enable();
        var sf = try Io.concurrent(real, Server.run, .{&server});
        defer sf.cancel(real) catch {};
        var cancel: p.Cancellation = .{};
        var gate: Gate = .{ .server = &server, .enable_on = case.enable_on, .cancel_on = case.cancel_on, .cancellation = &cancel };
        active = &gate;
        var c: cfg.Config = .{
            .provider = .{ .base_url = url },
            .selected_provider = "local",
            .model = .{ .name = "fixture", .context_tokens = 32768 },
            .limits = .{ .request_timeout_ms = case.timeout_ms },
            .proxy = if (proxy) .{ .address = "127.0.0.1", .port = port, .models = &.{"local/fixture"} } else null,
        };
        var client = try Client.init(t.allocator, io, &c, "fake-offline-key");
        defer client.deinit();
        // Exercise cancellation and deadline boundaries quickly; the terminal
        // acceptance test observes the actual production schedule.
        client.retry_delays_ms = test_delays_ms[0..case.retries];
        const started = Io.Clock.awake.now(real);
        const out = try client.model().call(a, request(&c, &cancel), .{ .retry_progress = .{ .context = &gate, .notify = Gate.progress } });
        const elapsed = started.untilNow(real, .awake).toMilliseconds();
        try t.expect(!gate.failed);
        try t.expectEqual(case.sleeps, gate.count);
        try t.expectEqual(case.sleeps, gate.notices);
        for (test_delays_ms[0..case.sleeps], gate.delays[0..gate.count]) |expected, actual| try t.expectEqual(@as(i64, expected), actual);
        const served = case.enable_on != null;
        try t.expectEqual(served, client.last_request_finish != null);
        try t.expectEqual(@as(usize, @intFromBool(served)), server.posts.load(.acquire));
        if (served) try sf.await(real);
        if (case.kind) |kind| {
            try t.expect(out == .failure);
            try t.expectEqual(kind, out.failure.kind);
            try t.expectEqual(case.exhausted, out.failure.exhausted_pre_send);
            const diagnostic = out.failure.transport_diagnostic orelse return error.MissingTransportEvidence;
            try t.expectEqual(case.attempts, diagnostic.attempts);
            try t.expectEqual(served, diagnostic.request_admitted);
            try t.expectEqual(@as(?bool, if (served) false else null), diagnostic.connection_reused);
            try t.expect(!diagnostic.replay_blocked);
            try t.expectEqual(case.mode == .mid_stream, out.failure.observed_content);
            const status: ?u16 = switch (case.mode) {
                .mid_stream => 200,
                .rate_limit => 429,
                .server_error => 503,
                else => null,
            };
            try t.expectEqual(status, out.failure.http_status);
            try t.expectEqual(status != null, diagnostic.response_head_seen);
            try t.expectEqual(status != null, diagnostic.response_body_seen);
            if (served) try t.expectEqual(@as(@FieldType(p.TransportDiagnostic, "route"), if (proxy) .proxy else .direct), diagnostic.route);
            if (kind == .transport and !served) try t.expectEqual(@as(?u32, 7), diagnostic.curl_code); // CURLE_COULDNT_CONNECT
            if (kind == .rate_limit or kind == .server) try t.expectEqual(@as(?u32, 0), diagnostic.curl_code); // successful HTTP transfer, not transport failure
            if (kind == .timeout or kind == .canceled) {
                // A worker that sleeps out the current backoff cannot pass.
                try t.expect(elapsed < ([_]i64{ 95, 300, 750 })[case.sleeps - 1]);
            }
        } else {
            try t.expect(out == .success and out.success.finish == .stop);
            const min_elapsed = ([_]i64{ 100, 350, 850 })[case.sleeps - 1];
            try t.expect(elapsed >= min_elapsed);
        }
        if (!served) {
            // No worker is left behind: open the refused port after return and
            // cross the full configured backoff schedule. A late connection cannot disappear
            // unnoticed (the server, if it accepts, counts the complete POST).
            try server.enable();
            try Io.sleep(real, .fromMilliseconds(875), .awake);
            try t.expectEqual(@as(usize, 0), server.posts.load(.acquire));
        }
        try t.expectEqual(@as(usize, @intFromBool(served)), server.accepts.load(.acquire));
        var fds = [_]std.c.pollfd{.{ .fd = socket.handle, .events = std.c.POLL.IN, .revents = 0 }};
        try t.expectEqual(@as(c_int, 0), std.c.poll(&fds, fds.len, 0));
    };
}
