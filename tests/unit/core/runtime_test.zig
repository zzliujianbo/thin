const RetryFixture = struct {
    tool_first: bool = false,
    fail: bool = true,
    cancel_on_end: ?*p.Cancellation = null,
    calls: usize = 0,
    executions: usize = 0,
    success_usage: p.Usage = .{},
    reject_retry_account: bool = false,
    call_error: ?anyerror = null,
    cleanup_error: ?anyerror = null,
    last_wire: [32]u8 = undefined,
    failure: p.Failure = .{ .kind = .transport, .exhausted_pre_send = .pre_connect, .message = "fixture" },

    fn init(self: *@This(), config: *cfg.Config) !Runtime {
        return Runtime.init(std.testing.allocator, std.testing.io, config, .{ .context = self, .call_fn = call }, .{
            .context = self,
            .schemas = &.{.{ .name = "read_file", .description = "test", .parameters_json = "{}" }},
            .prepare_fn = prepare,
            .execute_fn = execute,
            .end_task_fn = end,
        }, .{}, "");
    }
    fn configForTest() cfg.Config {
        return .{ .provider = .{ .base_url = "http://unused.invalid" }, .model = .{ .name = "test", .context_tokens = 65536, .protocol = .chat } };
    }
    fn call(raw: *anyopaque, _: std.mem.Allocator, req: p.Request, _: p.ModelSink) !p.Outcome {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.calls += 1;
        try std.testing.expectEqual(p.Purpose.normal, req.purpose);
        std.crypto.hash.sha2.Sha256.hash(req.wire.?, &self.last_wire, .{});
        if (self.tool_first and self.calls == 1) return .{ .success = .{ .message = .{ .role = .assistant, .blocks = &.{.{ .tool_call = .{ .id = "one", .name = "read_file", .arguments = "{}" } }} }, .finish = .tool_calls, .usage = self.success_usage } };
        if (self.call_error) |err| return err;
        if (self.reject_retry_account and req.retry_account != null) return error.NoRetryAvailable;
        if (self.fail) return .{ .failure = self.failure };
        try std.testing.expectEqualDeep(self.failure.retry_account, req.retry_account);
        return .{ .success = .{ .message = .{ .role = .assistant, .blocks = &.{.{ .text = "done" }} }, .finish = .stop, .usage = self.success_usage } };
    }
    fn prepare(raw: *anyopaque, _: std.mem.Allocator, _: p.ToolCall) !Prepared {
        return .{ .payload = raw, .description = "fixture" };
    }
    fn execute(raw: *anyopaque, _: std.mem.Allocator, _: Prepared, _: *const p.Cancellation) !Execution {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.executions += 1;
        return .{ .text = "committed result" };
    }
    fn end(raw: *anyopaque, _: *const p.Cancellation) !void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (self.cancel_on_end) |token| token.cancel();
        if (self.cleanup_error) |err| return err;
    }
};

test "review origin marks only the submitted instruction, not identical prompts or steering" {
    const text = "Review these changes:\n  keep the full instruction.";
    for ([_]p.Message.Origin{ .ordinary, .review_instruction }) |origin| {
        var f = RetryFixture{ .tool_first = true, .fail = false, .success_usage = .{ .input_tokens = 17 } };
        var config = RetryFixture.configForTest();
        var box = Inbox{};
        defer box.deinit();
        var rt = try f.init(&config);
        defer rt.deinit();
        rt.inbox = &box;
        _ = try box.enqueue(std.testing.allocator, .steering, text);
        var cancel: p.Cancellation = .{};
        var job = @import("task.zig").Job{ .runtime = &rt, .cancel = &cancel, .prompt = text, .kind = if (origin == .ordinary) .prompt else .review };
        job.run();
        const terminal = try job.result();
        try std.testing.expectEqualStrings(if (origin == .ordinary) text else "/review", job.suggestionQuestion().?);
        try std.testing.expectEqual(Status.success, terminal.status);
        try std.testing.expectEqual(@as(usize, 1), f.executions);
        try std.testing.expectEqual(@as(?u64, 34), terminal.usage.normal.input_tokens);
        var users: usize = 0;
        for (rt.messages()) |message| {
            try std.testing.expectEqual(if (message.role == .user and users == 0) origin else .ordinary, message.origin);
            if (message.role == .user) {
                try std.testing.expectEqualStrings(text, message.blocks[0].text);
                users += 1;
            }
        }
        try std.testing.expectEqual(@as(usize, 2), users);
    }
}

test "thrown model errors identify the failing operation without blaming a completed tool" {
    const Case = struct { err: anyerror, tool: bool, cleanup: bool = false, expected: []const u8 };
    for ([_]Case{
        .{ .err = error.ReadFailed, .tool = true, .expected = "Calling model after tool execution: ReadFailed (underlying cause unavailable)" },
        .{ .err = error.PermissionDenied, .tool = false, .expected = "Calling model: PermissionDenied" },
        .{ .err = error.ReadFailed, .tool = true, .cleanup = true, .expected = "Task cleanup: ChildOwnershipLost" },
    }) |case| {
        var f: RetryFixture = .{ .tool_first = case.tool, .call_error = case.err, .cleanup_error = if (case.cleanup) error.ChildOwnershipLost else null };
        var config = RetryFixture.configForTest();
        var rt = try f.init(&config);
        defer rt.deinit();
        var cancel: p.Cancellation = .{};
        const result = try rt.run("private input", &cancel);
        try std.testing.expectEqual(@as(usize, @intFromBool(case.tool)), f.executions);
        try std.testing.expectEqual(if (case.cleanup) error.CleanupFailed else case.err, result.detail.?);
        try std.testing.expectEqualStrings(case.expected, result.failureText());
        try std.testing.expect(!result.retry_available);
    }
}

test "terminal cleanup failure does not inherit the preceding HTTP 503 classification" {
    var f = RetryFixture{ .failure = .{ .kind = .server, .http_status = 503, .message = "unavailable" }, .cleanup_error = error.ChildOwnershipLost };
    var config = RetryFixture.configForTest();
    var rt = try f.init(&config);
    defer rt.deinit();
    var token: p.Cancellation = .{};
    const result = try rt.run("test", &token);
    try std.testing.expectEqual(error.CleanupFailed, result.detail.?);
    try std.testing.expect(result.model_failure == null and result.http_status == null and !result.retry_available);
    try std.testing.expectEqualStrings("Task cleanup: ChildOwnershipLost", result.failureText());
}

fn expectTerminalRow(row: checkpoint_mod.TurnStat, before: usize, after: usize, terminal: Terminal) !void {
    try std.testing.expectEqualDeep(checkpoint_mod.TurnStat{
        .before_messages = before,
        .after_messages = after,
        .status = terminal.status,
        .tool_calls = terminal.tool_calls,
        .files_edited = terminal.files_edited,
        .duration_ms = terminal.duration_ms.?,
    }, row);
}

test "manual retry reissues only the failed normal request, not committed prompt or tools" {
    for ([_]bool{ false, true }) |tool_first| {
        var f: RetryFixture = .{ .tool_first = tool_first };
        f.failure.retry_account = @splat(7);
        var config = RetryFixture.configForTest();
        var rt = try f.init(&config);
        defer rt.deinit();
        var token: p.Cancellation = .{};
        const failed = try rt.run("original", &token);
        try std.testing.expectEqual(error.ModelRequestFailed, failed.detail.?);
        try std.testing.expect(failed.retry_available and rt.canRetry());
        try std.testing.expectEqualStrings(if (tool_first) "Model request after tool execution: fixture" else "Model request: fixture", failed.failureText());
        const history_len = rt.messages().len;
        const original_wire = f.last_wire;
        // Another exhausted manual request gets its own one-shot capability.
        const again = try rt.retry(&token);
        try std.testing.expect(again.retry_available);
        try std.testing.expectEqual(history_len, rt.messages().len);
        try std.testing.expectEqualDeep(original_wire, f.last_wire);
        f.fail = false;
        const done = try rt.retry(&token);
        try std.testing.expectEqual(Status.success, done.status);
        try std.testing.expect(!done.retry_available and !rt.canRetry());
        try std.testing.expectEqual(@as(u32, 1), done.usage.normal_calls);
        try std.testing.expectEqualDeep(original_wire, f.last_wire);
        try std.testing.expectEqual(history_len + 1, rt.messages().len);
        try std.testing.expectEqual(@as(usize, @intFromBool(tool_first)), f.executions);
        try std.testing.expectError(error.NoRetryAvailable, rt.retry(&token));
        try std.testing.expectEqual(@as(usize, 3) + @intFromBool(tool_first), f.calls);
        const rows = (try rt.checkpoint()).turn_stats;
        try std.testing.expectEqual(@as(usize, 3), rows.len);
        try expectTerminalRow(rows[0], 0, history_len, failed);
        try expectTerminalRow(rows[1], history_len, history_len, again);
        try expectTerminalRow(rows[2], history_len, history_len + 1, done);
    }
}

test "proven unsent failures preserve paid round totals without making ambiguous failures free" {
    const paid: p.Usage = .{ .input_tokens = 10, .output_tokens = 5, .total_tokens = 15, .cached_input_tokens = 3, .reasoning_tokens = 2, .cache_write_tokens = 0 };
    for (0..3) |case| {
        var f: RetryFixture = .{ .tool_first = true, .success_usage = paid };
        if (case == 1) f.failure.usage = .{ .input_tokens = 4, .total_tokens = 6 };
        if (case == 2) f.failure.transport_diagnostic = .{ .request_admitted = true };
        var config = RetryFixture.configForTest();
        var rt = try f.init(&config);
        defer rt.deinit();
        var cancel: p.Cancellation = .{};
        const failed = try rt.run("original", &cancel);
        try std.testing.expectEqual(@as(u32, 2), failed.usage.normal_calls);
        const totals = rt.session_usage.snapshot(rt.io);
        try std.testing.expectEqual(case != 0, totals.incomplete);
        try std.testing.expectEqual(@as(u64, if (case == 1) 21 else 15), totals.total);
        switch (case) {
            0 => {
                try std.testing.expectEqualDeep(paid, failed.usage.normal);
                f.fail = false;
                const done = try rt.retry(&cancel);
                try std.testing.expectEqual(@as(u32, 1), done.usage.normal_calls);
                try std.testing.expectEqualDeep(paid, done.usage.normal);
                const final = rt.session_usage.snapshot(rt.io);
                try std.testing.expect(!final.incomplete and final.input == 20 and final.output == 10 and final.total == 30);
                try std.testing.expectEqual(@as(usize, 1), f.executions);
            },
            1 => try std.testing.expect(failed.usage.normal.input_tokens == 14 and failed.usage.normal.total_tokens == 21 and failed.usage.normal.output_tokens == null),
            else => try std.testing.expect(!failed.retry_available and failed.usage.normal.total_tokens == null),
        }
    }
}

test "retry account rejection before admission does not mark session usage incomplete" {
    var f = RetryFixture{ .reject_retry_account = true };
    f.failure.retry_account = @splat(7);
    var config = RetryFixture.configForTest();
    var rt = try f.init(&config);
    defer rt.deinit();
    var cancel: p.Cancellation = .{};
    try std.testing.expect((try rt.run("original", &cancel)).retry_available);
    const rejected = try rt.retry(&cancel);
    try std.testing.expectEqual(error.NoRetryAvailable, rejected.detail.?);
    try std.testing.expect(!rejected.retry_available and rejected.usage.normal_calls == 0);
    const totals = rt.session_usage.snapshot(rt.io);
    try std.testing.expect(!totals.incomplete and totals.total == 0);
}

test "manual retry rejects HTTP uncertain partial stop and unconfirmed failures" {
    const cases = [_]p.Failure{
        .{ .kind = .transport, .message = "PreSendConnect", .transport_diagnostic = .{ .attempts = 4 } },
        .{ .kind = .timeout, .message = "deadline", .transport_diagnostic = .{ .attempts = 2 } },
        .{ .kind = .transport, .exhausted_pre_send = .pre_connect, .message = "ambiguous", .transport_diagnostic = .{ .request_admitted = true } },
        .{ .kind = .transport, .exhausted_pre_send = .pre_connect, .message = "partial", .observed_content = true },
        .{ .kind = .server, .http_status = 503, .message = "HTTP failure" },
        .{ .kind = .canceled, .message = "stopped" },
    };
    for (cases) |failure| {
        var f: RetryFixture = .{ .failure = failure };
        var config = RetryFixture.configForTest();
        var rt = try f.init(&config);
        defer rt.deinit();
        var cancel: p.Cancellation = .{};
        try std.testing.expect(!(try rt.run("goal", &cancel)).retry_available);
        try std.testing.expectError(error.NoRetryAvailable, rt.retry(&cancel));
        try std.testing.expectEqual(@as(usize, 1), f.calls);
    }
    var token: p.Cancellation = .{};
    var f: RetryFixture = .{ .cancel_on_end = &token };
    var config = RetryFixture.configForTest();
    var rt = try f.init(&config);
    defer rt.deinit();
    try std.testing.expect(!(try rt.run("goal", &token)).retry_available);
    try std.testing.expect(!rt.canRetry());
}

test "manual retry is live-only and revoked by new tasks history settings and identity" {
    var config = RetryFixture.configForTest();
    var f: RetryFixture = .{};
    var rt = try f.init(&config);
    defer rt.deinit();
    var token: p.Cancellation = .{};
    try std.testing.expect((try rt.run("original", &token)).retry_available);
    var restored = try f.init(&config);
    defer restored.deinit();
    try restored.restoreCheckpoint(try rt.checkpoint());
    try std.testing.expectError(error.NoRetryAvailable, restored.retry(&token));
    rt.busy.store(true, .release);
    try std.testing.expect(!rt.canRetry());
    try std.testing.expectError(error.Busy, rt.retry(&token));
    rt.busy.store(false, .release);
    try std.testing.expect(rt.canRetry());
    try rt.reportSink().append("late canonical update");
    try std.testing.expectError(error.NoRetryAvailable, rt.retry(&token));
    try std.testing.expect((try rt.run("later", &token)).retry_available);
    config.limits.request_timeout_ms += 1;
    try std.testing.expectError(error.NoRetryAvailable, rt.retry(&token));
    try std.testing.expect((try rt.run("current", &token)).retry_available);
    config.provider.api_key = "new-test-identity";
    try std.testing.expectError(error.NoRetryAvailable, rt.retry(&token));
    try std.testing.expect((try rt.run("last", &token)).retry_available);
    f.fail = false;
    try std.testing.expectEqual(Status.success, (try rt.run("replacement", &token)).status);
    try std.testing.expectError(error.NoRetryAvailable, rt.retry(&token));
    try std.testing.expectEqual(@as(usize, 5), f.calls);
}

const RequestGateStub = struct {
    fn call(_: *anyopaque, _: std.mem.Allocator, _: p.Request, _: p.ModelSink) !p.Outcome {
        return error.UnexpectedRequest;
    }
    fn prepare(_: *anyopaque, _: std.mem.Allocator, _: p.ToolCall) !Prepared {
        return error.UnexpectedTool;
    }
    fn execute(_: *anyopaque, _: std.mem.Allocator, _: Prepared, _: *const p.Cancellation) !Execution {
        return error.UnexpectedTool;
    }
};

test "local bash errors report preparation versus execution without copying command arguments" {
    const F = struct {
        prepared: bool,
        executions: usize = 0,
        fn prepare(raw: *anyopaque, _: std.mem.Allocator, _: p.ToolCall) !Prepared {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (!self.prepared) return error.InvalidArguments;
            return .{ .description = "fixture", .payload = raw };
        }
        fn execute(raw: *anyopaque, _: std.mem.Allocator, _: Prepared, _: *const p.Cancellation) !Execution {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.executions += 1;
            return error.PipeReadFailed;
        }
    };
    for ([_]bool{ false, true }) |prepared| {
        var f: F = .{ .prepared = prepared };
        var config = RetryFixture.configForTest();
        var rt = try Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &f, .call_fn = RequestGateStub.call }, .{ .context = &f, .schemas = &.{}, .prepare_fn = F.prepare, .execute_fn = F.execute }, .{}, "");
        defer rt.deinit();
        var cancel: p.Cancellation = .{};
        _ = try rt.executeCommand("!private-fixture-argument", &cancel);
        const msgs = rt.messages();
        const result = msgs[msgs.len - 1].blocks[0].tool_result;
        try std.testing.expect(result.is_error);
        try std.testing.expectEqualStrings(if (prepared) "{\"operation\":\"bash_execute\",\"error\":\"PipeReadFailed\"}" else "{\"operation\":\"bash_prepare\",\"error\":\"InvalidArguments\"}", result.text);
        try std.testing.expectEqual(@as(usize, @intFromBool(prepared)), f.executions);
    }
}

test "bash batch progress preserves cleanup failure even when result encoding fails" {
    const Fixture = struct {
        updates: BatchUpdates = .{ .io = std.testing.io, .commands = &.{.{ .command = "fixture" }} },
        terminal_seen: bool = false,
        fn call(_: *anyopaque, _: std.mem.Allocator, _: p.Request, _: p.ModelSink) !p.Outcome {
            return .{ .success = .{ .message = .{ .role = .assistant, .blocks = &.{.{ .tool_call = .{ .name = "bash", .id = "model-id", .arguments = "{}" } }} }, .finish = .tool_calls } };
        }
        fn prepare(raw: *anyopaque, _: std.mem.Allocator, _: p.ToolCall) !Prepared {
            const f: *@This() = @ptrCast(@alignCast(raw));
            return .{ .description = "fixture", .payload = raw, .batch_updates = &f.updates };
        }
        fn execute(_: *anyopaque, _: std.mem.Allocator, prepared: Prepared, _: *const p.Cancellation) !Execution {
            const updates = prepared.batch_updates.?;
            var start = updates.event(0, .running);
            start.started_ms = 1;
            updates.publish(start);
            var finish = start;
            finish.phase = .cleanup_failed;
            finish.duration_ms = 17;
            updates.publish(finish);
            return error.OutOfMemory;
        }
        fn emit(raw: ?*anyopaque, e: Event, _: *const p.Cancellation) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (e == .batch_progress and e.batch_progress.phase == .cleanup_failed) {
                self.terminal_seen = true;
                return error.Disconnected;
            }
        }
    };
    var f: Fixture = .{};
    var config: cfg.Config = .{ .provider = .{ .base_url = "http://unused.invalid" }, .model = .{ .name = "test", .context_tokens = 65536, .protocol = .chat } };
    var rt = try Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &f, .call_fn = Fixture.call }, .{ .context = &f, .schemas = &.{.{ .name = "bash", .description = "fixture", .parameters_json = "{}" }}, .prepare_fn = Fixture.prepare, .execute_fn = Fixture.execute }, .{ .context = &f, .emit_fn = Fixture.emit }, "");
    defer rt.deinit();
    var cancel: p.Cancellation = .{};
    const terminal = try rt.run("try", &cancel);
    try std.testing.expectEqual(error.CleanupFailed, terminal.detail.?);
    try std.testing.expect(terminal.status == .failed and rt.poisoned and f.terminal_seen);
}

test "subagent completion joins normal rounds without polling, and only committed steering is read" {
    const Fixture = struct {
        box: Inbox = .{},
        calls: usize = 0,
        begins: usize = 0,
        ends: usize = 0,
        drains: usize = 0,
        finish_checks: usize = 0,
        expected_steering: u64 = 0,

        fn from(raw: *anyopaque) *@This() {
            return @ptrCast(@alignCast(raw));
        }
        fn begin(raw: *anyopaque, _: *const p.Cancellation) void {
            from(raw).begins += 1;
        }
        fn end(raw: *anyopaque, _: *const p.Cancellation) !void {
            from(raw).ends += 1;
        }
        fn ready(raw: *anyopaque, _: std.mem.Allocator, _: *const p.Cancellation, sink: ReportSink) !void {
            const f = from(raw);
            f.drains += 1;
            // executeBatch reserved the queued steering in order to skip its tool.
            try std.testing.expectEqual(@as(u64, 0), f.box.lastCommittedSteeringId());
            try sink.append("ready child 1");
        }
        fn finish(raw: *anyopaque, _: std.mem.Allocator, _: *const p.Cancellation, sink: ReportSink) !void {
            const f = from(raw);
            f.finish_checks += 1;
            if (f.finish_checks == 1) try sink.append("final child 2");
        }
        fn call(raw: *anyopaque, _: std.mem.Allocator, req: p.Request, _: p.ModelSink) !p.Outcome {
            const f = from(raw);
            f.calls += 1;
            try std.testing.expect(std.mem.find(u8, req.system, "Collect and account for one terminal report per child") != null);
            if (f.calls == 1) {
                f.expected_steering = try f.box.enqueueForRun(std.testing.allocator, .steering, "new scope");
                return .{ .success = .{ .message = .{ .role = .assistant, .blocks = &.{.{ .tool_call = .{ .id = "skipped", .name = "subagent", .arguments = "{}" } }} }, .finish = .tool_calls } };
            }
            try std.testing.expectEqual(f.expected_steering, f.box.lastCommittedSteeringId());
            var reports: usize = 0;
            var steering: usize = 0;
            for (req.messages) |m| {
                if (m.role == .context and std.mem.startsWith(u8, m.blocks[0].text, "Child task update")) {
                    reports += 1;
                    try std.testing.expect(std.mem.endsWith(u8, m.blocks[0].text, if (reports == 1) "ready child 1" else "final child 2"));
                }
                if (m.role == .user and std.mem.eql(u8, m.blocks[0].text, "new scope")) steering += 1;
            }
            try std.testing.expectEqual(f.calls - 1, reports);
            try std.testing.expectEqual(@as(usize, 1), steering);
            return .{ .success = .{ .message = .{ .role = .assistant, .blocks = &.{.{ .text = "summary" }} }, .finish = .stop } };
        }
    };
    var f: Fixture = .{};
    defer f.box.deinit();
    var config: cfg.Config = .{ .provider = .{ .base_url = "http://unused.invalid" }, .model = .{ .name = "test", .context_tokens = 65536, .protocol = .chat } };
    var runtime = try Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &f, .call_fn = Fixture.call }, .{ .context = &f, .schemas = &.{.{ .name = "subagent", .description = "fixture", .parameters_json = "{}" }}, .prepare_fn = RequestGateStub.prepare, .execute_fn = RequestGateStub.execute, .begin_task_fn = Fixture.begin, .before_round_fn = Fixture.ready, .before_finish_fn = Fixture.finish, .end_task_fn = Fixture.end }, .{}, "");
    defer runtime.deinit();
    runtime.inbox = &f.box;
    var cancel: p.Cancellation = .{};
    runtime.busy.store(true, .release);
    try std.testing.expectError(error.Busy, runtime.run("busy", &cancel));
    runtime.busy.store(false, .release);
    const out = try runtime.run("start", &cancel);
    try std.testing.expectEqual(Status.success, out.status);
    try std.testing.expectEqual(@as(u32, 3), out.usage.normal_calls);
    try std.testing.expectEqual(@as(usize, 1), f.begins);
    try std.testing.expectEqual(@as(usize, 1), f.ends);
    try std.testing.expectEqual(@as(usize, 1), f.drains);
    try std.testing.expectEqual(@as(usize, 2), f.finish_checks);
}

test "steering interrupts the automatic child wait; withdrawal retries only the wait" {
    const Fixture = struct {
        box: Inbox = .{},
        withdraw: bool,
        waits: usize = 0,
        calls: usize = 0,
        fn finish(raw: *anyopaque, _: std.mem.Allocator, _: *const p.Cancellation, _: ReportSink) !void {
            const f: *@This() = @ptrCast(@alignCast(raw));
            f.waits += 1;
            if (f.waits != 1) return;
            const id = try f.box.enqueueForRun(std.testing.allocator, .steering, "stop child #1");
            if (f.withdraw) {
                var item = f.box.withdraw(id) orelse return error.ExpectedSteering;
                item.deinit();
            }
            return error.Steered;
        }
        fn call(raw: *anyopaque, _: std.mem.Allocator, req: p.Request, _: p.ModelSink) !p.Outcome {
            const f: *@This() = @ptrCast(@alignCast(raw));
            f.calls += 1;
            if (f.calls == 2) {
                const last = req.messages[req.messages.len - 1];
                try std.testing.expect(last.role == .user and std.mem.eql(u8, last.blocks[0].text, "stop child #1"));
            }
            return .{ .success = .{ .message = .{ .role = .assistant, .blocks = &.{.{ .text = "done" }} }, .finish = .stop } };
        }
    };
    for ([_]bool{ true, false }) |withdraw| {
        var f: Fixture = .{ .withdraw = withdraw };
        defer f.box.deinit();
        var config: cfg.Config = .{ .provider = .{ .base_url = "http://unused.invalid" }, .model = .{ .name = "test", .context_tokens = 65536, .protocol = .chat } };
        var rt = try Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &f, .call_fn = Fixture.call }, .{ .context = &f, .schemas = &.{}, .prepare_fn = RequestGateStub.prepare, .execute_fn = RequestGateStub.execute, .before_finish_fn = Fixture.finish }, .{}, "");
        defer rt.deinit();
        rt.inbox = &f.box;
        var cancel: p.Cancellation = .{};
        const out = try rt.run("start", &cancel);
        try std.testing.expectEqual(Status.success, out.status);
        try std.testing.expectEqual(@as(usize, 2), f.waits);
        try std.testing.expectEqual(if (withdraw) @as(usize, 1) else 2, f.calls);
    }
}

test "subagent report delivery retains producer on history OOM and empty drains do not allocate" {
    const Producer = struct {
        body: []u8,
        pending: bool = false,
        releases: usize = 0,

        fn deliver(raw: *anyopaque, _: std.mem.Allocator, _: *const p.Cancellation, sink: ReportSink) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (!self.pending) return;
            try sink.append(self.body);
            // Model a destructive service release, including invalidating the borrowed bytes.
            self.releases += 1;
            self.pending = false;
            @memset(self.body, 'x');
        }
    };
    const a = std.testing.allocator;
    var bytes: [65536]u8 = @splat('r');
    var source = Producer{ .body = &bytes };
    var config: cfg.Config = .{ .provider = .{ .base_url = "http://unused.invalid" }, .model = .{ .name = "test", .context_tokens = 65536, .protocol = .chat } };
    var faults = std.testing.FailingAllocator.init(a, .{ .fail_index = 0, .resize_fail_index = 0 });
    var rt = try Runtime.init(a, std.testing.io, &config, .{ .context = &source, .call_fn = RequestGateStub.call }, .{ .context = &source, .schemas = &.{}, .prepare_fn = RequestGateStub.prepare, .execute_fn = RequestGateStub.execute }, .{}, "");
    defer rt.deinit();
    rt.arena.child_allocator = faults.allocator();
    var token: p.Cancellation = .{};
    // Empty callbacks cannot even attempt a history allocation.
    for (0..32) |_| try std.testing.expect(!try rt.surfaceReports(Producer.deliver, a, &token));
    try std.testing.expect(!faults.has_induced_failure and rt.arena.queryCapacity() == 0);
    source.pending = true;
    try std.testing.expectError(error.OutOfMemory, rt.surfaceReports(Producer.deliver, a, &token));
    try std.testing.expect(source.pending and source.releases == 0 and rt.history.items.len == 0);
    // Header/block room exists; fail only when copying the large report. The producer
    // remains the owner, and neither a partial context nor its usage change was published.
    faults.fail_index = std.math.maxInt(usize);
    try rt.history.ensureUnusedCapacity(rt.arena.allocator(), 1);
    const scratch = try rt.arena.allocator().alloc(p.Block, 1);
    rt.arena.allocator().free(scratch);
    try std.testing.expect(rt.arena.queryCapacity() < bytes.len);
    faults.fail_index = faults.alloc_index;
    rt.last_context_tokens = 77;
    try std.testing.expectError(error.OutOfMemory, rt.surfaceReports(Producer.deliver, a, &token));
    try std.testing.expect(source.pending and source.releases == 0 and rt.history.items.len == 0);
    try std.testing.expectEqual(@as(?u64, 77), rt.last_context_tokens);
    faults.fail_index = std.math.maxInt(usize);
    try std.testing.expect(try rt.surfaceReports(Producer.deliver, a, &token));
    try std.testing.expect(!source.pending and source.releases == 1 and rt.history.items.len == 1);
    try std.testing.expect(rt.last_context_tokens == null);
    const m = rt.history.items[0];
    try std.testing.expect(m.role == .context and m.blocks.len == 1);
    const text = m.blocks[0].text;
    try std.testing.expect(text.len > bytes.len and std.mem.allEqual(u8, text[text.len - bytes.len ..], 'r'));
    try std.testing.expect(std.mem.allEqual(u8, &bytes, 'x'));
    try std.testing.expect(!try rt.surfaceReports(Producer.deliver, a, &token));
}

test "child report recovery acknowledges only the actual canonical get result, never an OOM placeholder" {
    const Ack = struct {
        count: usize = 0,
        fn commit(raw: *anyopaque, id: u64) void {
            const state: *@This() = @ptrCast(@alignCast(raw));
            std.debug.assert(id == 42);
            state.count += 1;
        }
    };
    var ack: Ack = .{};
    const a = std.testing.allocator;
    var config: cfg.Config = .{ .provider = .{ .base_url = "http://unused.invalid" }, .model = .{ .name = "test", .context_tokens = 65536, .protocol = .chat } };
    var faults = std.testing.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
    var rt = try Runtime.init(a, std.testing.io, &config, .{ .context = &ack, .call_fn = RequestGateStub.call }, .{ .context = &ack, .schemas = &.{}, .prepare_fn = RequestGateStub.prepare, .execute_fn = RequestGateStub.execute, .acknowledge_collection_fn = Ack.commit }, .{}, "");
    defer rt.deinit();
    rt.arena.child_allocator = faults.allocator();
    try rt.history.ensureUnusedCapacity(rt.arena.allocator(), 2);
    const bytes: [65536]u8 = @splat('r');
    try std.testing.expect(rt.arena.queryCapacity() < bytes.len);
    const result: Execution = .{ .text = &bytes, .collection_id = 42 };
    faults.fail_index = faults.alloc_index;
    try std.testing.expectError(error.OutOfMemory, rt.appendResult(.ordinary, "failed-get", result, null));
    try std.testing.expect(faults.has_induced_failure and ack.count == 0 and rt.messages().len == 0);
    faults.fail_index = std.math.maxInt(usize);
    try rt.appendResult(.ordinary, "failed-get", .{ .is_error = true, .text = "Result unavailable after execution started" }, null);
    try std.testing.expectEqual(@as(usize, 0), ack.count);
    try rt.appendResult(.ordinary, "retry-get", result, null);
    try std.testing.expectEqual(@as(usize, 1), ack.count);
    try std.testing.expectEqualStrings(&bytes, rt.messages()[1].blocks[0].tool_result.text);
}

test "subagent approval blocker never records a decision or dispatches a tool" {
    const Fixture = struct {
        calls: usize = 0,
        permissions: usize = 0,
        decisions: usize = 0,
        started: usize = 0,
        fn call(raw: *anyopaque, _: std.mem.Allocator, _: p.Request, _: p.ModelSink) !p.Outcome {
            const f: *@This() = @ptrCast(@alignCast(raw));
            f.calls += 1;
            if (f.calls > 1) return error.UnexpectedRequest;
            return .{ .success = .{ .message = .{ .role = .assistant, .blocks = &.{.{ .tool_call = .{ .id = "blocked", .name = "bash", .arguments = "{}" } }} }, .finish = .tool_calls } };
        }
        fn prepare(raw: *anyopaque, _: std.mem.Allocator, _: p.ToolCall) !Prepared {
            return .{ .payload = raw, .description = "synthetic protected action", .explicit_denial = "requires approval" };
        }
        fn blocked(raw: ?*anyopaque, _: Permission, _: *const p.Cancellation) !Decision {
            const f: *@This() = @ptrCast(@alignCast(raw.?));
            f.permissions += 1;
            return error.ApprovalRequired;
        }
        fn observe(raw: ?*anyopaque, ob: Observation) void {
            const f: *@This() = @ptrCast(@alignCast(raw.?));
            if (ob == .decision) f.decisions += 1;
            if (ob == .event and ob.event == .tool_started) f.started += 1;
        }
    };
    var f: Fixture = .{};
    var config: cfg.Config = .{ .provider = .{ .base_url = "http://unused.invalid" }, .model = .{ .name = "test", .context_tokens = 65536, .protocol = .chat } };
    var rt = try Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &f, .call_fn = Fixture.call }, .{ .context = &f, .schemas = &.{}, .prepare_fn = Fixture.prepare, .execute_fn = RequestGateStub.execute }, .{ .context = &f, .authorize_fn = Fixture.blocked }, "");
    defer rt.deinit();
    rt.observer = .{ .context = &f, .notify_fn = Fixture.observe };
    var token: p.Cancellation = .{};
    const terminal = try rt.run("synthetic child task", &token);
    try std.testing.expectEqual(Status.failed, terminal.status);
    try std.testing.expectEqual(@as(?anyerror, error.ApprovalRequired), terminal.detail);
    try std.testing.expectEqual(@as(usize, 1), f.permissions);
    try std.testing.expect(f.calls == 1 and f.started == 0 and f.decisions == 0);
    const last = rt.history.items[rt.history.items.len - 1].blocks[0].tool_result;
    try std.testing.expect(last.is_error and !last.canceled);
    try std.testing.expectEqualStrings("blocked", last.call_id);
}

test "subagent root teardown on canceled local command or compact does not poll or send" {
    const Hooks = struct {
        began: usize = 0,
        ended: usize = 0,
        poison: bool = false,
        fn begin(raw: *anyopaque, _: *const p.Cancellation) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.began += 1;
        }
        fn end(raw: *anyopaque, _: *const p.Cancellation) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.ended += 1;
            if (self.poison) return error.CleanupFailed;
        }
        fn unexpected(_: *anyopaque, _: std.mem.Allocator, _: *const p.Cancellation, _: ReportSink) !void {
            return error.UnexpectedReportCheck;
        }
    };
    var hooks: Hooks = .{};
    var config: cfg.Config = .{ .provider = .{ .base_url = "http://unused.invalid" }, .model = .{ .name = "test", .context_tokens = 65536, .protocol = .chat } };
    var runtime = try Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &hooks, .call_fn = RequestGateStub.call }, .{ .context = &hooks, .schemas = &.{}, .prepare_fn = RequestGateStub.prepare, .execute_fn = RequestGateStub.execute, .begin_task_fn = Hooks.begin, .before_round_fn = Hooks.unexpected, .before_finish_fn = Hooks.unexpected, .end_task_fn = Hooks.end }, .{}, "");
    defer runtime.deinit();
    var token: p.Cancellation = .{};
    token.cancel();
    const command = try runtime.executeCommand("!true", &token);
    try std.testing.expectEqual(Status.canceled, command.status);
    hooks.poison = true;
    const compact = try runtime.compactContext(&token);
    try std.testing.expectEqual(Status.failed, compact.status);
    try std.testing.expectEqual(@as(?anyerror, error.CleanupFailed), compact.detail);
    try std.testing.expect(runtime.poisoned);
    try std.testing.expectEqual(@as(usize, 2), hooks.began);
    try std.testing.expectEqual(@as(usize, 2), hooks.ended);
    try std.testing.expectEqual(@as(u32, 0), command.usage.normal_calls + compact.usage.summary_calls);
}

test "preflight shares the complete raw input but send checks the current estimate and window" {
    var dummy: u8 = 0;
    var config: cfg.Config = .{ .provider = .{ .base_url = "http://unused.invalid" }, .model = .{ .name = "test", .context_tokens = 65536, .protocol = .chat }, .limits = .{ .compaction_enabled = false } };
    const schemas = &[_]p.ToolSchema{.{ .name = "inspect", .description = "Inspect text", .parameters_json = "{}" }};
    var runtime = try Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &dummy, .call_fn = RequestGateStub.call }, .{ .context = &dummy, .schemas = schemas, .prepare_fn = RequestGateStub.prepare, .execute_fn = RequestGateStub.execute }, .{}, "");
    defer runtime.deinit();
    try runtime.history.append(runtime.arena.allocator(), .{ .role = .user, .blocks = &.{.{ .text = "count 字 and ASCII" }} });
    var cancel: p.Cancellation = .{};
    var task: Runtime.Task = .{};
    runtime.estimator.per_mille = 1500;
    const raw = try runtime.preflight(&cancel, &task);
    const req = try runtime.request(.normal, runtime.history.items, &cancel);
    try std.testing.expectEqual(context.rawTokens(req.system, req.tools, req.messages), raw);
    const estimate = runtime.estimator.tokens(raw);
    try std.testing.expectEqual(estimate, runtime.contextSnapshotFromRaw(raw).estimated);
    var gate: Runtime.SendGate = .{ .runtime = &runtime, .raw = raw, .task = &task };
    try std.testing.expectError(error.UnexpectedRequest, gate.model().call(std.testing.allocator, req, .{}));
    config.model.context_tokens = @intCast(estimate); // no room for the safety reserve and a reply
    try std.testing.expectError(error.ContextTooLarge, gate.model().call(std.testing.allocator, req, .{}));
    runtime.estimator.per_mille = 1000;
    try std.testing.expectError(error.UnexpectedRequest, gate.model().call(std.testing.allocator, req, .{})); // same bytes now fit
}

test "summary admission validates outgoing bytes before notifying and charges only a dispatched request" {
    const Fixture = struct {
        mode: enum { send, cancel, shrink },
        config: *cfg.Config,
        token: *p.Cancellation,
        notified: usize = 0,
        sent: usize = 0,

        fn emit(raw: ?*anyopaque, event: Event, _: *const p.Cancellation) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (event != .state or event.state != .compacting) return;
            self.notified += 1;
            switch (self.mode) {
                .cancel => self.token.cancel(),
                .shrink => self.config.model.context_tokens = 1,
                .send => {},
            }
        }
        fn call(raw: *anyopaque, _: std.mem.Allocator, req: p.Request, _: p.ModelSink) !p.Outcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.sent += 1;
            try std.testing.expectEqual(@as(usize, 1), self.notified);
            try std.testing.expectEqual(p.WireCodec.chat, req.codec.?);
            try std.testing.expect(std.mem.find(u8, req.wire.?, "validated summary input") != null);
            try std.testing.expect(std.mem.find(u8, req.wire.?, "UNVALIDATED") == null);
            return .{ .success = .{ .message = .{ .role = .assistant, .blocks = &.{} }, .finish = .stop } };
        }
    };
    inline for (.{ .send, .cancel, .shrink }) |mode| {
        var config: cfg.Config = .{ .provider = .{ .base_url = "http://unused.invalid" }, .model = .{ .name = "fixture", .context_tokens = 65536, .protocol = .chat } };
        var cancel: p.Cancellation = .{};
        var stub: Fixture = .{ .mode = mode, .config = &config, .token = &cancel };
        var runtime = try Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &stub, .call_fn = Fixture.call }, .{ .context = &stub, .schemas = &.{}, .prepare_fn = RequestGateStub.prepare, .execute_fn = RequestGateStub.execute }, .{ .context = &stub, .emit_fn = Fixture.emit }, "");
        defer runtime.deinit();
        var req = try runtime.request(.summary, &.{.{ .role = .user, .blocks = &.{.{ .text = "validated summary input" }} }}, &cancel);
        var unvalidated = "UNVALIDATED".*;
        req.wire = &unvalidated;
        var task: Runtime.Task = .{};
        var gate: Runtime.SendGate = .{ .runtime = &runtime, .raw = context.rawTokens(req.system, req.tools, req.messages), .task = &task };
        const result = gate.model().call(std.testing.allocator, req, .{});
        switch (mode) {
            .send => try std.testing.expect((try result) == .success),
            .cancel => try std.testing.expectError(error.Canceled, result),
            .shrink => try std.testing.expectError(error.ContextTooLarge, result),
            else => unreachable,
        }
        try std.testing.expectEqual(@as(usize, 1), stub.notified);
        try std.testing.expectEqual(@as(usize, @intFromBool(stub.mode == .send)), stub.sent);
        try std.testing.expectEqual(stub.sent, task.summary_attempts);
    }
}

test "thinking runtime normal and summary requests map current model" {
    const Stub = RequestGateStub;
    var dummy: u8 = 0;
    var config: cfg.Config = .{ .provider = .{ .base_url = "https://api.deepseek.com" }, .model = .{ .name = "deepseek-flash", .context_tokens = 32768, .protocol = .chat, .reasoning_effort = "medium", .reasoning = .{ .format = .deepseek, .map = .{ .off = "off", .low = "low", .high = "high", .max = "max" } } } };
    var runtime = try Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &dummy, .call_fn = Stub.call }, .{ .context = &dummy, .schemas = &.{}, .prepare_fn = Stub.prepare, .execute_fn = Stub.execute }, .{}, "");
    defer runtime.deinit();
    const cancel: p.Cancellation = .{};
    var control: ThinkingControl = .{};
    runtime.thinking_control = &control;
    const old_request = try runtime.request(.normal, &.{}, &cancel);
    var strings = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer strings.deinit();
    const opaque_wire = try strings.allocator().dupe(u8, "opaque-wire-value");
    control.publish(.{ .reasoning_effort = "off", .reasoning = .{ .map = .{ .off = "first" } } });
    control.publish(.{ .reasoning_effort = "high", .reasoning = .{ .map = .{ .max = opaque_wire } } });
    const next = try runtime.request(.normal, &.{}, &cancel);
    try std.testing.expectEqualStrings("high", old_request.reasoning_effort.?);
    try std.testing.expectEqualStrings(opaque_wire, next.reasoning_effort.?);
    try std.testing.expectEqualStrings("medium", config.model.reasoning_effort.?);
    // Both constructed requests cross the real model gate without network IO.
    var task: Runtime.Task = .{};
    var gate: Runtime.SendGate = .{ .runtime = &runtime, .raw = context.rawTokens(old_request.system, old_request.tools, old_request.messages), .task = &task };
    try std.testing.expectError(error.UnexpectedRequest, gate.model().call(std.testing.allocator, old_request, .{}));
    try std.testing.expectError(error.UnexpectedRequest, gate.model().call(std.testing.allocator, next, .{}));
    control.clear();
    try std.testing.expectEqualStrings(opaque_wire, next.reasoning_effort.?);
    try std.testing.expectEqualStrings("high", (try runtime.request(.normal, &.{}, &cancel)).reasoning_effort.?);
    for ([_]p.Purpose{ .normal, .summary }) |purpose| {
        const req = try runtime.request(purpose, &.{}, &cancel);
        try std.testing.expectEqualStrings("high", req.reasoning_effort.?);
        try std.testing.expect(req.thinking.?);
        try std.testing.expectEqual(thinking.Format.deepseek, req.reasoning_format);
    }
    config.model.reasoning_effort = null;
    try std.testing.expect((try runtime.request(.summary, &.{}, &cancel)).thinking == null);
    config.provider.base_url = "https://proxy";
    config.model.reasoning = .{ .map = .{ .off = "none", .max = "own-wire" } };
    config.model.reasoning_effort = "high";
    const req = try runtime.request(.normal, &.{}, &cancel);
    try std.testing.expectEqualStrings("own-wire", req.reasoning_effort.?);
    try std.testing.expect(req.thinking == null);
}
test "unlimited round counter saturates without imposing a hidden limit" {
    var task: Runtime.Task = .{ .rounds = std.math.maxInt(u16) };
    task.countRound();
    try std.testing.expectEqual(@as(u32, 65536), task.rounds);
    task.rounds = std.math.maxInt(u32) - 1;
    task.countRound();
    task.countRound();
    try std.testing.expectEqual(std.math.maxInt(u32), task.rounds);
    var usage: UsageTotals = .{ .normal_calls = std.math.maxInt(u32), .summary_calls = std.math.maxInt(u32) };
    usage.add(.normal, zeroUsage());
    usage.add(.summary, zeroUsage());
    try std.testing.expectEqual(std.math.maxInt(u32), usage.normal_calls);
    try std.testing.expectEqual(std.math.maxInt(u32), usage.summary_calls);
}
test "runtime checkpoint restore ignores archived policy poison and estimator without config mutation" {
    const Stub = struct {
        fn call(_: *anyopaque, _: std.mem.Allocator, _: p.Request, _: p.ModelSink) !p.Outcome {
            return error.UnexpectedRequest;
        }
        fn prepare(_: *anyopaque, _: std.mem.Allocator, _: p.ToolCall) !Prepared {
            return error.UnexpectedTool;
        }
        fn execute(_: *anyopaque, _: std.mem.Allocator, _: Prepared, _: *const p.Cancellation) !Execution {
            return error.UnexpectedTool;
        }
    };
    var dummy: u8 = 0;
    var config: cfg.Config = .{ .provider = .{ .base_url = "http://unused.invalid" }, .model = .{ .name = "test", .context_tokens = 65536, .protocol = .chat } };
    var runtime = try Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &dummy, .call_fn = Stub.call }, .{ .context = &dummy, .schemas = &.{}, .prepare_fn = Stub.prepare, .execute_fn = Stub.execute }, .{}, "original");
    defer runtime.deinit();
    var state = try runtime.checkpoint();
    try std.testing.expectEqual(@as(?u32, 65536), state.context_tokens);
    try std.testing.expect(!state.context_official);
    state.system = "restored";
    state.context_tokens = 32768;
    state.context_official = true;
    state.output_tokens = 0;
    state.output_budget_frozen = true;
    state.poisoned = true;
    state.permission_id = 999;
    state.estimator.per_mille = 0;
    try runtime.restoreCheckpoint(state);
    try std.testing.expect(!runtime.poisoned);
    try std.testing.expectEqual(@as(u64, 0), runtime.permission_id);
    try std.testing.expectEqual(@as(u64, 1000), runtime.estimator.per_mille);
    try std.testing.expectEqual(@as(u32, 65536), config.model.context_tokens);
    try std.testing.expectEqualStrings("restored", runtime.system);
    const restored = try runtime.checkpoint();
    try std.testing.expectEqual(@as(?u32, 65536), restored.context_tokens);
    try std.testing.expectEqual(config.model.output_tokens, restored.output_tokens);
    // Provenance belongs to Session rather than mutable Runtime state.
    try std.testing.expect(!restored.context_official);
    runtime.poisoned = true;
    _ = try runtime.checkpoint(); // Saving displayable history is not permission to send.
    try std.testing.expectError(error.UnsafeToContinue, runtime.restoreCheckpoint(state));
    try std.testing.expectEqualStrings("restored", runtime.system);
    try std.testing.expect(runtime.poisoned);
    runtime.poisoned = false;
    state.context_tokens = null;
    state.context_official = false;
    state.system = "legacy";
    state.messages = &.{ .{ .role = .user, .blocks = &.{.{ .text = "prior" }} }, .{ .role = .assistant, .blocks = &.{.{ .text = "reply" }} } };
    try runtime.restoreCheckpoint(state);
    try std.testing.expectEqual(@as(usize, 0), runtime.turnStats().len);
    try std.testing.expectEqual(@as(u32, 65536), config.model.context_tokens);
    try std.testing.expectEqualStrings("legacy", runtime.system);
}
test "restored foreign scope blocks normal replay but permits text-only summary data" {
    const Fake = struct {
        calls: usize = 0,
        tools: usize = 0,
        fn call(raw: *anyopaque, alloc: std.mem.Allocator, req: p.Request, _: p.ModelSink) !p.Outcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            try std.testing.expectEqual(p.Purpose.summary, req.purpose);
            const anthropic = req.scope.protocol == .anthropic;
            try std.testing.expectEqualStrings(if (anthropic) "high" else "summary-wire", req.reasoning_effort.?);
            try std.testing.expectEqual(if (anthropic) thinking.Format.anthropic else .standard, req.reasoning_format);
            try std.testing.expectEqual(if (anthropic) @as(?bool, true) else null, req.thinking);
            try std.testing.expectEqual(@as(usize, 0), req.tools.len);
            for (req.messages) |message| {
                try std.testing.expect(message.replay == null);
                for (message.blocks) |block| try std.testing.expect(block == .text);
            }
            return .{ .success = .{ .finish = .stop, .message = try p.textMessage(alloc, .assistant, "Old context summarized as background data.") } };
        }
        fn prepare(raw: *anyopaque, _: std.mem.Allocator, _: p.ToolCall) !Prepared {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.tools += 1;
            return error.UnexpectedTool;
        }
        fn execute(raw: *anyopaque, _: std.mem.Allocator, _: Prepared, _: *const p.Cancellation) !Execution {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.tools += 1;
            return error.UnexpectedTool;
        }
    };
    const a = std.testing.allocator;
    const archived = try a.alloc(u8, 4000);
    defer a.free(archived);
    @memset(archived, 'q');
    inline for (.{ p.Protocol.chat, p.Protocol.responses, p.Protocol.anthropic }) |proto| {
        var config: cfg.Config = .{ .provider = .{ .base_url = "https://current.invalid/v1" }, .model = .{ .name = "current", .context_tokens = 65536, .protocol = proto, .output_tokens = 8192 } };
        var fake: Fake = .{};
        var runtime = try Runtime.init(a, std.testing.io, &config, .{ .context = &fake, .call_fn = Fake.call }, .{ .context = &fake, .schemas = &.{}, .prepare_fn = Fake.prepare, .execute_fn = Fake.execute }, .{}, "");
        defer runtime.deinit();
        var control: ThinkingControl = .{};
        runtime.thinking_control = &control;
        // Keep the override legal at the actual protocol encoder boundary.
        control.publish(.{ .reasoning_effort = "high", .reasoning = .{
            .format = if (proto == .anthropic) .anthropic else .standard,
            .map = .{ .high = if (proto == .anthropic) "high" else "summary-wire" },
        } });
        const state: @import("checkpoint.zig").State = .{
            .system = "archive",
            .messages = &.{
                .{ .role = .user, .blocks = &.{.{ .text = archived }} },
                .{ .role = .assistant, .blocks = &.{.{ .text = "old" }}, .replay = .{ .scope = .{ .connection = "https://old.invalid/v1", .model = "old", .protocol = .chat }, .json = "{\"role\":\"assistant\",\"content\":\"old\"}" } },
                .{ .role = .user, .blocks = &.{.{ .text = "second old goal" }} },
                .{ .role = .assistant, .blocks = &.{.{ .text = "recent answer" }} },
                .{ .role = .user, .blocks = &.{.{ .text = "retained goal" }} },
            },
            .selector = .{ .configured = .auto, .selected = .chat },
            .estimator = .{},
            .last_context_tokens = 100,
            .permission_id = 999,
            .context_tokens = 0,
            .output_budget_frozen = true,
            .output_tokens = 0,
            .poisoned = true,
        };
        try runtime.restoreCheckpoint(state);
        const bytes = try @import("checkpoint.zig").encode(a, try runtime.checkpoint());
        defer a.free(bytes);
        const decoded = try @import("checkpoint.zig").decode(a, bytes);
        defer decoded.deinit();
        try std.testing.expectEqualStrings("old", runtime.messages()[1].blocks[0].text);
        var cancel: p.Cancellation = .{};
        const normal = try runtime.run("new goal", &cancel);
        try std.testing.expectEqual(error.ReplayScopeMismatch, normal.detail.?);
        if (proto == .anthropic) {
            const retained_count = runtime.messages().len;
            config.model.output_tokens = null;
            const unknown = try runtime.compactContext(&cancel);
            try std.testing.expectEqual(error.UnknownModelOutputCapacity, unknown.detail.?);
            try std.testing.expectEqual(@as(usize, 0), fake.calls);
            try std.testing.expectEqual(retained_count, runtime.messages().len);
            config.model.output_tokens = 8192;
        }
        const summary = try runtime.compactContext(&cancel);
        try std.testing.expectEqual(Status.success, summary.status);
        try std.testing.expectEqual(@as(usize, 1), fake.calls);
        try std.testing.expectEqual(@as(usize, 0), fake.tools);
        try std.testing.expect(config.model.reasoning_effort == null);
        try std.testing.expect(config.model.reasoning == null);
    }
}
test "compatible restored history sends under current budgets without any archived key binding" {
    const Fake = struct {
        calls: usize = 0,
        fn call(raw: *anyopaque, a: std.mem.Allocator, _: p.Request, _: p.ModelSink) !p.Outcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            return .{ .success = .{ .finish = .stop, .message = try p.textMessage(a, .assistant, "new answer") } };
        }
        fn prepare(_: *anyopaque, _: std.mem.Allocator, _: p.ToolCall) !Prepared {
            return error.UnexpectedTool;
        }
        fn execute(_: *anyopaque, _: std.mem.Allocator, _: Prepared, _: *const p.Cancellation) !Execution {
            return error.UnexpectedTool;
        }
    };
    const config: cfg.Config = .{ .provider = .{ .base_url = "https://fixture.invalid/v1", .api_key = "rotated-fake-key" }, .model = .{ .name = "fixture", .context_tokens = 65536, .protocol = .chat } };
    var fake: Fake = .{};
    var runtime = try Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &fake, .call_fn = Fake.call }, .{ .context = &fake, .schemas = &.{}, .prepare_fn = Fake.prepare, .execute_fn = Fake.execute }, .{}, "");
    defer runtime.deinit();
    var state = try runtime.checkpoint();
    state.context_tokens = 1;
    state.output_tokens = 0;
    state.messages = &.{
        .{ .role = .user, .blocks = &.{.{ .text = "previous goal" }} },
        .{ .role = .assistant, .blocks = &.{.{ .text = "old" }}, .replay = .{ .scope = .{ .connection = config.provider.base_url, .model = config.model.name, .protocol = .chat }, .json = "{\"role\":\"assistant\",\"content\":\"old\"}" } },
    };
    try runtime.restoreCheckpoint(state);
    var cancel: p.Cancellation = .{};
    const terminal = try runtime.run("new goal", &cancel);
    try std.testing.expectEqual(Status.success, terminal.status);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqual(@as(u32, 65536), config.model.context_tokens);
}
test "restored incomplete tool history never executes old tools or calls a fake model" {
    const Stub = struct {
        fn call(_: *anyopaque, _: std.mem.Allocator, _: p.Request, _: p.ModelSink) !p.Outcome {
            return error.UnexpectedRequest;
        }
        fn prepare(_: *anyopaque, _: std.mem.Allocator, _: p.ToolCall) !Prepared {
            return error.UnexpectedTool;
        }
        fn execute(_: *anyopaque, _: std.mem.Allocator, _: Prepared, _: *const p.Cancellation) !Execution {
            return error.UnexpectedTool;
        }
    };
    var dummy: u8 = 0;
    var config: cfg.Config = .{ .provider = .{ .base_url = "https://fixture.invalid/v1" }, .model = .{ .name = "fixture", .context_tokens = 65536, .protocol = .chat } };
    config.limits.compaction_enabled = false;
    var runtime = try Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &dummy, .call_fn = Stub.call }, .{ .context = &dummy, .schemas = &.{}, .prepare_fn = Stub.prepare, .execute_fn = Stub.execute }, .{}, "");
    defer runtime.deinit();
    var state = try runtime.checkpoint();
    state.messages = &.{
        .{ .role = .user, .blocks = &.{.{ .text = "old goal" }} },
        .{ .role = .assistant, .blocks = &.{.{ .tool_call = .{ .id = "old-call", .name = "never-execute", .arguments = "{}" } }} },
    };
    try runtime.restoreCheckpoint(state);
    const saved = try @import("checkpoint.zig").encode(std.testing.allocator, try runtime.checkpoint());
    defer std.testing.allocator.free(saved);
    var cancel: p.Cancellation = .{};
    const terminal = try runtime.run("new explicit goal", &cancel);
    try std.testing.expectEqual(error.IncompleteToolGroup, terminal.detail.?);
}
test "selection preserves canonical history and closes retained auto fallback" {
    const Stub = struct {
        fn call(_: *anyopaque, _: std.mem.Allocator, _: p.Request, _: p.ModelSink) !p.Outcome {
            return error.UnexpectedRequest;
        }
        fn prepare(_: *anyopaque, _: std.mem.Allocator, _: p.ToolCall) !Prepared {
            return error.UnexpectedTool;
        }
        fn execute(_: *anyopaque, _: std.mem.Allocator, _: Prepared, _: *const p.Cancellation) !Execution {
            return error.UnexpectedTool;
        }
    };
    var dummy: u8 = 0;
    var config: cfg.Config = .{ .provider = .{ .base_url = "http://unused.invalid" }, .model = .{ .name = "old", .context_tokens = 32768, .protocol = .chat } };
    var runtime = try Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &dummy, .call_fn = Stub.call }, .{ .context = &dummy, .schemas = &.{}, .prepare_fn = Stub.prepare, .execute_fn = Stub.execute }, .{}, "");
    defer runtime.deinit();
    const source: p.Message = .{ .role = .assistant, .blocks = &.{ .{ .reasoning = "native-only summary" }, .{ .text = "retained" }, .{ .tool_call = .{ .id = "id", .item_id = "old-native-item", .name = "test", .arguments = "{}" } } }, .replay = .{ .scope = .{ .connection = "c", .model = "old", .protocol = .chat }, .json = "[]" } };
    try runtime.history.append(runtime.arena.allocator(), try p.cloneMessage(runtime.arena.allocator(), source));
    try runtime.history.append(runtime.arena.allocator(), try p.cloneMessage(runtime.arena.allocator(), .{ .role = .assistant, .blocks = &.{.{ .reasoning = "native-only message" }}, .replay = source.replay }));
    try runtime.history.append(runtime.arena.allocator(), try p.cloneMessage(runtime.arena.allocator(), .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "id", .text = "ok" } }} }));
    runtime.protected_index = 2;
    runtime.estimator.per_mille = 2200;
    for ([_]?usize{ null, 0, 1, 2, 3 }, [_]usize{ 0, 1, 2, 3, 3 }, 0..) |start, boundary, id| try runtime.turn_stats.append(runtime.allocator, .{
        .before_messages = start,
        .after_messages = boundary,
        .status = .success,
        .duration_ms = @intCast(id),
        .tool_calls = 0,
        .files_edited = 0,
    });
    var next = config.model;
    next.reasoning_effort = "high";
    next.context_tokens = 65536;
    try runtime.prepareSelection(next);
    try std.testing.expect(runtime.history.items[0].replay != null);
    try std.testing.expectEqual(@as(u64, 2200), runtime.estimator.per_mille);
    config.model = next;
    next.name = "new";
    runtime.busy.store(true, .release);
    try std.testing.expectError(error.Busy, runtime.prepareSelection(next));
    runtime.busy.store(false, .release);
    runtime.poisoned = true;
    try std.testing.expectError(error.UnsafeToContinue, runtime.prepareSelection(next));
    runtime.poisoned = false;
    try std.testing.expect(runtime.history.items[0].replay != null);
    next.protocol = .auto;
    try runtime.prepareSelection(next);
    try std.testing.expect(runtime.history.items[0].replay == null);
    try std.testing.expectEqual(@as(usize, 2), runtime.history.items.len);
    try std.testing.expectEqual(@as(usize, 1), runtime.protected_index);
    try std.testing.expectEqualStrings("retained", runtime.history.items[0].blocks[0].text);
    try std.testing.expect(runtime.history.items[0].blocks[1].tool_call.item_id == null);
    try std.testing.expectEqualStrings("id", runtime.history.items[1].blocks[0].tool_result.call_id);
    for (runtime.turnStats(), [_]?usize{ null, 0, 1, 1, 2 }, [_]usize{ 0, 1, 1, 2, 2 }, 0..) |row, start, boundary, id| {
        try std.testing.expectEqual(start, row.before_messages);
        try std.testing.expectEqual(boundary, row.after_messages);
        try std.testing.expectEqual(@as(u64, @intCast(id)), row.duration_ms);
    }
    for ([_]p.Protocol{ .chat, .responses }) |protocol| {
        const request_: p.Request = .{ .scope = .{ .connection = "c", .model = next.name, .protocol = protocol }, .system = runtime.system, .tools = &.{}, .messages = runtime.messages() };
        const encoded = if (protocol == .chat) try @import("../llm/chat.zig").encode(std.testing.allocator, request_) else try @import("../llm/responses.zig").encode(std.testing.allocator, request_);
        defer std.testing.allocator.free(encoded);
        try std.testing.expect(std.mem.indexOf(u8, encoded, "old-native-item") == null);
        try std.testing.expect(std.mem.indexOf(u8, encoded, "native-only") == null);
        try std.testing.expect(std.mem.indexOf(u8, encoded, "retained") != null);
    }
    try std.testing.expectEqual(@as(u64, 1000), runtime.estimator.per_mille);
    try std.testing.expectEqual(p.Protocol.chat, runtime.selector.selected.?);
    try std.testing.expect(runtime.selector.initial_attempted);
    config.model = next;
    next.name = "another";
    const selector = runtime.selector;
    try runtime.prepareSelection(next);
    try std.testing.expectEqualDeep(selector, runtime.selector);
    config.model = next;
    next.protocol = .responses;
    try runtime.prepareSelection(next);
    try std.testing.expectEqual(p.Protocol.responses, runtime.selector.selected.?);
    config.model = next;
    runtime.truncateHistory(0);
    try std.testing.expectEqual(@as(usize, 1), runtime.turnStats().len);
    try std.testing.expectEqual(@as(usize, 0), runtime.turnStats()[0].after_messages);
    next.protocol = .auto;
    try runtime.prepareSelection(next);
    try std.testing.expect(runtime.selector.selected == null);
    try std.testing.expect(!runtime.selector.initial_attempted);
}
test "model with only a context window can run with default limits" {
    const Fake = struct {
        calls: usize = 0,
        fn call(raw: *anyopaque, a: std.mem.Allocator, _: p.Request, _: p.ModelSink) !p.Outcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            return .{ .success = .{ .finish = .stop, .message = try p.textMessage(a, .assistant, "fixture answer") } };
        }
        fn prepare(_: *anyopaque, _: std.mem.Allocator, _: p.ToolCall) !Prepared {
            return error.UnexpectedTool;
        }
        fn execute(_: *anyopaque, _: std.mem.Allocator, _: Prepared, _: *const p.Cancellation) !Execution {
            return error.UnexpectedTool;
        }
    };
    const config: cfg.Config = .{ .provider = .{ .base_url = "https://fixture.invalid/v1" }, .model = .{ .name = "fixture", .protocol = .chat, .context_tokens = 32768 } };
    var fake: Fake = .{};
    var runtime = try Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &fake, .call_fn = Fake.call }, .{ .context = &fake, .schemas = &.{}, .prepare_fn = Fake.prepare, .execute_fn = Fake.execute }, .{}, "");
    defer runtime.deinit();
    var cancel: p.Cancellation = .{};
    const result = try runtime.run("fixture goal", &cancel);
    try std.testing.expectEqual(Status.success, result.status);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqualStrings("fixture goal", runtime.messages()[0].blocks[0].text);
}
test "poisoned actual model gate wins over pre-cancellation and invalid request for either purpose" {
    const Stub = struct {
        calls: usize = 0,
        fn call(raw: *anyopaque, _: std.mem.Allocator, _: p.Request, _: p.ModelSink) !p.Outcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            return error.UnexpectedRequest;
        }
        fn prepare(_: *anyopaque, _: std.mem.Allocator, _: p.ToolCall) !Prepared {
            return error.UnexpectedTool;
        }
        fn execute(_: *anyopaque, _: std.mem.Allocator, _: Prepared, _: *const p.Cancellation) !Execution {
            return error.UnexpectedTool;
        }
    };
    var stub: Stub = .{};
    var config: cfg.Config = .{ .provider = .{ .base_url = "http://unused.invalid" }, .model = .{ .name = "test", .context_tokens = 65536, .protocol = .chat } };
    var runtime = try Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &stub, .call_fn = Stub.call }, .{
        .context = &stub,
        .schemas = &.{},
        .prepare_fn = Stub.prepare,
        .execute_fn = Stub.execute,
    }, .{}, "");
    defer runtime.deinit();
    runtime.poisoned = true;
    var cancel: p.Cancellation = .{};
    for ([_]bool{ false, true }) |canceled| {
        if (canceled) cancel.cancel();
        for ([_]p.Purpose{ .normal, .summary }) |purpose| {
            // Poison must win before request history or input validation.
            const req: p.Request = .{ .scope = .{ .connection = config.provider.base_url, .model = config.model.name, .protocol = .chat }, .system = "", .messages = &.{}, .tools = &.{}, .purpose = purpose, .cancellation = &cancel };
            var task: Runtime.Task = .{};
            var gate: Runtime.SendGate = .{ .runtime = &runtime, .raw = context.rawTokens(req.system, req.tools, req.messages), .task = &task };
            try std.testing.expectError(error.CleanupFailed, gate.model().call(std.testing.allocator, req, .{}));
        }
    }
    try std.testing.expectEqual(@as(usize, 0), stub.calls);
}
test "memory reference preserves latest primary usage while input safety estimates still grow" {
    const Stub = struct {
        calls: usize = 0,
        fn call(raw: *anyopaque, _: std.mem.Allocator, _: p.Request, _: p.ModelSink) !p.Outcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            return error.UnexpectedRequest;
        }
        fn prepare(_: *anyopaque, _: std.mem.Allocator, _: p.ToolCall) !Prepared {
            return error.UnexpectedTool;
        }
        fn execute(_: *anyopaque, _: std.mem.Allocator, _: Prepared, _: *const p.Cancellation) !Execution {
            return error.UnexpectedTool;
        }
    };
    for ([_]?u64{ 0, 1234, null }) |reported| {
        var stub: Stub = .{};
        var config: cfg.Config = .{ .provider = .{ .base_url = "http://unused.invalid" }, .model = .{ .name = "test", .context_tokens = 65536, .protocol = .chat } };
        var runtime = try Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &stub, .call_fn = Stub.call }, .{ .context = &stub, .schemas = &.{}, .prepare_fn = Stub.prepare, .execute_fn = Stub.execute }, .{}, "");
        defer runtime.deinit();
        runtime.last_context_tokens = reported;
        const snapshot = runtime.contextSnapshot();
        const estimate = runtime.estimatedTokens();
        var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer scratch.deinit();
        try runtime.appendMemoryReference(scratch.allocator(), "reference A");
        // The reported total stays put; the estimate for the next request grows.
        const grown = runtime.contextSnapshot();
        try std.testing.expectEqual(snapshot.tokens, grown.tokens);
        try std.testing.expectEqual(snapshot.known, grown.known);
        try std.testing.expect(grown.estimated > snapshot.estimated);
        try std.testing.expect(runtime.estimatedTokens() > estimate);
        const count = runtime.history.items.len;
        try runtime.appendMemoryReference(scratch.allocator(), "reference A");
        try std.testing.expectEqual(count, runtime.history.items.len);
        try runtime.appendMemoryReference(scratch.allocator(), "reference B");
        try std.testing.expectEqual(count + 1, runtime.history.items.len);
        try std.testing.expect(runtime.contextSnapshot().estimated > grown.estimated);
        try std.testing.expectEqual(@as(usize, 0), stub.calls);
    }
}
test "canceled context preserves only missing cancellation usage and remains per call" {
    const Fake = struct {
        const Mode = enum { thrown_cancel, canceled_empty, canceled_input, canceled_total, canceled_zero, other_error, success_missing };
        mode: Mode,
        calls: usize = 0,
        fn call(raw: *anyopaque, a: std.mem.Allocator, _: p.Request, sink: p.ModelSink) !p.Outcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            if (self.calls > 2) return error.UnexpectedRequest;
            if (self.calls == 2) return .{ .success = .{
                .finish = .stop,
                .message = try p.textMessage(a, .assistant, "answer"),
                .usage = .{ .input_tokens = 20, .output_tokens = 7 },
            } };
            // Stream usage is deliberately not authoritative.
            try sink.emit(.{ .usage = .{ .input_tokens = 999 } });
            return switch (self.mode) {
                .thrown_cancel => error.Canceled,
                .other_error => error.UnexpectedRequest,
                .canceled_empty => .{ .failure = .{ .kind = .canceled, .message = "canceled" } },
                .canceled_input => .{ .failure = .{ .kind = .canceled, .message = "canceled", .usage = .{ .input_tokens = 50 } } },
                .canceled_total => .{ .failure = .{ .kind = .canceled, .message = "canceled", .usage = .{ .input_tokens = 10, .output_tokens = 5 } } },
                .canceled_zero => .{ .failure = .{ .kind = .canceled, .message = "canceled", .usage = .{ .total_tokens = 0 } } },
                .success_missing => .{ .success = .{ .finish = .stop, .message = try p.textMessage(a, .assistant, "answer") } },
            };
        }
        fn prepare(_: *anyopaque, _: std.mem.Allocator, _: p.ToolCall) !Prepared {
            return error.UnexpectedTool;
        }
        fn execute(_: *anyopaque, _: std.mem.Allocator, _: Prepared, _: *const p.Cancellation) !Execution {
            return error.UnexpectedTool;
        }
    };
    for ([_]Fake.Mode{ .thrown_cancel, .canceled_empty, .canceled_input, .canceled_total, .canceled_zero, .other_error, .success_missing }) |mode| {
        for ([_]?u64{ 1234, 0, null }) |prior| {
            var fake: Fake = .{ .mode = mode };
            var config: cfg.Config = .{ .provider = .{ .base_url = "https://fixture.invalid/v1" }, .model = .{ .name = "fixture", .context_tokens = 65536, .protocol = .chat } };
            config.limits.compaction_enabled = false;
            var runtime = try Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &fake, .call_fn = Fake.call }, .{ .context = &fake, .schemas = &.{}, .prepare_fn = Fake.prepare, .execute_fn = Fake.execute }, .{}, "");
            defer runtime.deinit();
            runtime.last_context_tokens = prior;
            const before = runtime.estimatedTokens();
            var cancel: p.Cancellation = .{};
            const terminal = try runtime.run("A retained user request with enough text to increase the safety estimate independently of the display count.", &cancel);
            const expected: ?u64 = switch (mode) {
                .thrown_cancel, .canceled_empty, .canceled_input => prior,
                .canceled_total => 15,
                .canceled_zero => 0,
                .other_error, .success_missing => null,
            };
            const status: Status = switch (mode) {
                .other_error => .failed,
                .success_missing => .success,
                else => .canceled,
            };
            try std.testing.expectEqual(status, terminal.status);
            try std.testing.expectEqual(@as(usize, 1), fake.calls);
            try std.testing.expectEqual(expected, runtime.last_context_tokens);
            try std.testing.expectEqualDeep(runtime.contextSnapshot(), terminal.context_snapshot.?);
            try std.testing.expectEqual(expected != null, terminal.context_snapshot.?.known);
            try std.testing.expectEqual(expected orelse 0, terminal.context_snapshot.?.tokens);
            try std.testing.expect(runtime.estimatedTokens() > before);
            if (mode == .canceled_input) try std.testing.expectEqual(@as(?u64, 50), terminal.usage.normal.input_tokens);
            const next = try runtime.run("next request", &cancel);
            try std.testing.expectEqual(Status.success, next.status);
            try std.testing.expectEqual(@as(usize, 2), fake.calls);
            try std.testing.expectEqual(@as(?u64, 27), runtime.last_context_tokens);
            try std.testing.expectEqualDeep(runtime.contextSnapshot(), next.context_snapshot.?);
        }
    }
}
test "terminal counts executed tool calls and distinct edited files" {
    try checkEditedCount(null);
}

test "path copy and map allocation failures preserve the terminal and other archived measurements" {
    try checkEditedCount(0);
    try checkEditedCount(1);
}

fn checkEditedCount(fail_at: ?usize) !void {
    // Arm at the first successful write's return, not at an absolute runtime
    // allocation index. Fail once: result publication and checkpointing still work.
    const Probe = struct {
        target: ?usize,
        armed: bool = false,
        hit: bool = false,
        sizes: [2]usize = .{ 0, 0 },
        seen: usize = 0,

        fn alloc(raw: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.armed) {
                const step = self.seen;
                self.sizes[step] = len;
                self.seen += 1;
                if (self.target == step) {
                    self.hit = true;
                    self.armed = false;
                    return null;
                }
                if (self.seen == self.sizes.len) self.armed = false;
            }
            return std.testing.allocator.rawAlloc(len, alignment, ra);
        }
        fn free(_: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
            std.testing.allocator.rawFree(bytes, alignment, ra);
        }
    };
    const Fake = struct {
        probe: *Probe,
        calls: usize = 0,
        batches: usize = 0,
        fn beginBatch(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.batches += 1;
        }
        fn call(raw: *anyopaque, _: std.mem.Allocator, _: p.Request, _: p.ModelSink) !p.Outcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            if (self.calls == 1) return .{ .success = .{ .message = .{ .role = .assistant, .blocks = &.{
                .{ .tool_call = .{ .id = "w1", .name = "write_file", .arguments = "{}" } },
                .{ .tool_call = .{ .id = "e1", .name = "edit_file", .arguments = "{}" } },
                .{ .tool_call = .{ .id = "w2", .name = "write_file", .arguments = "{}" } },
                .{ .tool_call = .{ .id = "w3", .name = "write_file", .arguments = "{}" } },
                .{ .tool_call = .{ .id = "b1", .name = "bash", .arguments = "{}" } },
            } }, .finish = .tool_calls } };
            return .{ .success = .{ .message = .{ .role = .assistant, .blocks = &.{.{ .text = "done" }} }, .finish = .stop } };
        }
        fn prepare(raw: *anyopaque, _: std.mem.Allocator, call_: p.ToolCall) !Prepared {
            const path: ?[]const u8 = if (std.mem.eql(u8, call_.id, "w1") or std.mem.eql(u8, call_.id, "e1"))
                "src/a.zig"
            else if (std.mem.eql(u8, call_.id, "w2"))
                "src/b.zig"
            else if (std.mem.eql(u8, call_.id, "w3"))
                "src/c.zig"
            else
                null;
            return .{ .payload = raw, .description = call_.id, .edited_path = path };
        }
        fn execute(raw: *anyopaque, _: std.mem.Allocator, prepared: Prepared, _: *const p.Cancellation) !Execution {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (std.mem.eql(u8, prepared.description, "w1")) self.probe.armed = true;
            if (std.mem.eql(u8, prepared.description, "w3")) return .{ .text = "write failed", .is_error = true };
            return .{ .text = "ok" };
        }
    };
    var probe: Probe = .{ .target = fail_at };
    const allocator: std.mem.Allocator = .{ .ptr = &probe, .vtable = &.{ .alloc = Probe.alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = Probe.free } };
    var fake: Fake = .{ .probe = &probe };
    var config: cfg.Config = .{ .provider = .{ .base_url = "https://fixture.invalid/v1" }, .model = .{ .name = "fixture", .context_tokens = 65536, .protocol = .chat } };
    config.limits.compaction_enabled = false;
    var runtime = try Runtime.init(allocator, std.testing.io, &config, .{ .context = &fake, .call_fn = Fake.call }, .{ .context = &fake, .schemas = &.{}, .prepare_fn = Fake.prepare, .execute_fn = Fake.execute, .begin_batch_fn = Fake.beginBatch }, .{}, "");
    defer runtime.deinit();
    var cancel: p.Cancellation = .{};
    const Capture = struct {
        runtime: *Runtime,
        row: ?checkpoint_mod.TurnStat = null,
        fn observe(raw: ?*anyopaque, obs: Observation) void {
            if (obs != .event or obs.event != .finished) return;
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const saved = self.runtime.exportCheckpoint() catch return;
            if (saved.turn_stats.len == 1) self.row = saved.turn_stats[0];
        }
    };
    var capture: Capture = .{ .runtime = &runtime };
    runtime.observer = .{ .context = &capture, .notify_fn = Capture.observe };
    const terminal = try runtime.run("edit files", &cancel);
    try std.testing.expectEqual(Status.success, terminal.status);
    try std.testing.expectEqual(@as(u32, 5), terminal.tool_calls);
    // One assistant message with five calls is one tool batch: per-batch
    // accounting (the shared output budget) resets exactly once.
    try std.testing.expectEqual(@as(usize, 1), fake.batches);
    // w1 and e1 touch a.zig; w2 touches b.zig; w3 failed; bash owns no file.
    try std.testing.expectEqual(fail_at != null, probe.hit);
    try std.testing.expectEqual(@as(usize, "src/a.zig".len), probe.sizes[0]); // path dupe
    try std.testing.expectEqual(if (fail_at) |step| step + 1 else 2, probe.seen);
    if (probe.seen == 2) try std.testing.expect(probe.sizes[1] > probe.sizes[0]); // first hash table allocation
    try std.testing.expectEqual(@as(?u32, if (probe.hit) null else 2), terminal.files_edited);
    try std.testing.expect(capture.row != null);
    try expectTerminalRow(capture.row.?, 0, runtime.messages().len, terminal);
    const bytes = try checkpoint_mod.encode(std.testing.allocator, try runtime.checkpoint());
    defer std.testing.allocator.free(bytes);
    var restored = try checkpoint_mod.decode(std.testing.allocator, bytes);
    defer restored.deinit();
    try std.testing.expectEqual(@as(usize, 1), restored.value.turn_stats.len);
    try expectTerminalRow(restored.value.turn_stats[0], 0, restored.value.messages.len, terminal);
}

test "turn statistic allocation failure never changes the accepted terminal" {
    var f: RetryFixture = .{};
    var config = RetryFixture.configForTest();
    var faults = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var rt = try Runtime.init(faults.allocator(), std.testing.io, &config, .{ .context = &f, .call_fn = RetryFixture.call }, .{
        .context = &f,
        .schemas = &.{},
        .prepare_fn = RetryFixture.prepare,
        .execute_fn = RetryFixture.execute,
    }, .{}, "");
    defer rt.deinit();
    var token: p.Cancellation = .{};
    faults.fail_index = faults.alloc_index;
    const skipped = try rt.compactContext(&token); // No candidate, no allocations before terminal telemetry.
    try std.testing.expect(faults.has_induced_failure);
    try std.testing.expectEqual(Status.success, skipped.status);
    try std.testing.expectEqual(@as(usize, 0), rt.turnStats().len);
    faults.fail_index = std.math.maxInt(usize);
    token.cancel();
    const next = try rt.compactContext(&token);
    try std.testing.expectEqual(Status.canceled, next.status);
    try std.testing.expectEqual(@as(usize, 1), rt.turnStats().len);
    try expectTerminalRow(rt.turnStats()[0], 0, 0, next);
}
test "progress checkpoints follow actual tool batches and visible text resets the interval" {
    const Script = struct {
        rounds: usize = 0,
        child: bool,
        last_digest: [32]u8 = undefined,
        const batches = [_]usize{ 4, 1, 1, 4, 2, 4 };

        fn call(raw: *anyopaque, a: std.mem.Allocator, req: p.Request, sink: p.ModelSink) !p.Outcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const i = self.rounds;
            self.rounds += 1;
            try std.testing.expectEqual(p.Purpose.normal, req.purpose);
            try std.testing.expectEqual(!self.child, std.mem.indexOf(u8, req.system, Runtime.progress_guidance) != null);
            const cue = !self.child and (i == 3 or i >= batches.len);
            const last = req.messages[req.messages.len - 1];
            try std.testing.expectEqual(cue, last.role == .context);
            if (cue) {
                try std.testing.expectEqualDeep(Runtime.progress_checkpoint, last);
                try std.testing.expect(std.mem.indexOf(u8, req.wire.?, last.blocks[0].text) != null);
                try std.testing.expectEqual(p.Role.tool, req.messages[req.messages.len - 2].role);
            }
            if (i >= batches.len) {
                if (!self.child) {
                    var digest: [32]u8 = undefined;
                    std.crypto.hash.sha2.Sha256.hash(req.wire.?, &digest, .{});
                    if (i == batches.len) {
                        self.last_digest = digest;
                        return .{ .failure = .{ .kind = .transport, .exhausted_pre_send = .pre_connect, .message = "fixture" } };
                    }
                    try std.testing.expectEqualDeep(self.last_digest, digest);
                }
                return .{ .success = .{ .message = .{ .role = .assistant, .blocks = &.{.{ .text = "done" }} }, .finish = .stop } };
            }
            const blocks = try a.alloc(p.Block, batches[i] + 1);
            blocks[0] = switch (i) {
                1, 5 => .{ .reasoning = "internal" },
                4 => .{ .text = "已定位原因，接下来检查修复。" },
                else => .{ .text = " \n" },
            };
            if (i == 4) try sink.emit(.{ .text_delta = blocks[0].text });
            for (blocks[1..], 0..) |*block, j| block.* = .{ .tool_call = .{
                .id = try std.fmt.allocPrint(a, "read-{d}-{d}", .{ i, j }),
                .name = "read_file",
                .arguments = "{}",
            } };
            return .{ .success = .{ .message = .{ .role = .assistant, .blocks = blocks }, .finish = .tool_calls } };
        }
    };
    for ([_]bool{ false, true }) |child| {
        var script = Script{ .child = child };
        var exec = RetryFixture{};
        var config = RetryFixture.configForTest();
        var runtime = try Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &script, .call_fn = Script.call }, .{
            .context = &exec,
            .schemas = &.{.{ .name = "read_file", .description = "test", .parameters_json = "{}" }},
            .prepare_fn = RetryFixture.prepare,
            .execute_fn = RetryFixture.execute,
        }, .{ .audience = if (child) .parent else .user }, "");
        defer runtime.deinit();
        var cancel: p.Cancellation = .{};
        const result = try runtime.run("inspect", &cancel);
        try std.testing.expectEqual(Script.batches.len + 1, script.rounds);
        if (child) {
            try std.testing.expectEqual(Status.success, result.status);
        } else {
            try std.testing.expect(result.retry_available);
            try std.testing.expectEqual(Status.success, (try runtime.retry(&cancel)).status);
            try std.testing.expectEqual(Script.batches.len + 2, script.rounds);
        }
        try std.testing.expectEqual(@as(usize, 16), exec.executions);
        var users: usize = 0;
        for (runtime.messages()) |message| if (message.role == .user) {
            users += 1;
        };
        try std.testing.expectEqual(@as(usize, 1), users);
    }
}

test "progress review checks elapsed time independently of visible filler and shares the reminder cooldown" {
    var f = RetryFixture{};
    var config = RetryFixture.configForTest();
    var rt = try f.init(&config);
    defer rt.deinit();
    try Runtime.appendContextMessage(rt.arena.allocator(), &rt.history, "result");
    var task = Runtime.Task{ .tool_calls = 6, .progress_baseline = 6, .progress_since = Io.Clock.awake.now(rt.io) };
    try std.testing.expectEqual(100, rt.noteProgressGap(&task, 100));
    task.progress_since = task.progress_since.?.subDuration(.fromMilliseconds(60_001));
    try std.testing.expect(rt.noteProgressGap(&task, 100) > 100);
    try std.testing.expectEqualStrings(Runtime.progress_review, rt.messages()[1].blocks[0].text);
    task.tool_calls += 5;
    try std.testing.expectEqual(100, rt.noteProgressGap(&task, 100));
    task.tool_calls += 1;
    task.progress_since = task.progress_since.?.subDuration(.fromMilliseconds(60_001));
    try std.testing.expect(rt.noteProgressGap(&task, 100) > 100);
    try std.testing.expectEqualDeep(Runtime.progress_checkpoint, rt.messages()[2]);
    try std.testing.expectEqual(100, rt.noteProgressGap(&task, 100));
}

test "system prompt exposes only tools available to the user-facing role" {
    var f = RetryFixture{};
    var config = RetryFixture.configForTest();
    var stub = try f.init(&config);
    defer stub.deinit();
    const tools = [_]p.ToolSchema{
        .{ .name = "memory", .description = "", .parameters_json = "{}" },
        .{ .name = "subagent", .description = "", .parameters_json = "{}" },
    };
    for ([_]bool{ false, true }) |child| {
        for (0..3) |n| {
            var exec = stub.executor;
            exec.schemas = tools[0..n];
            var rt = try Runtime.init(std.testing.allocator, std.testing.io, &config, stub.model, exec, .{ .audience = if (child) .parent else .user }, "");
            defer rt.deinit();
            try std.testing.expectEqual(!child and n > 0, std.mem.find(u8, rt.system, Runtime.memory_guidance) != null);
            try std.testing.expectEqual(!child and n > 1, std.mem.find(u8, rt.system, Runtime.delegation_guidance) != null);
            try std.testing.expectEqual(!child, std.mem.find(u8, rt.system, Runtime.progress_guidance) != null);
            try std.testing.expect(std.mem.find(u8, rt.system, "Do not bypass project memory protections") != null);
        }
    }
    try std.testing.expect(std.mem.find(u8, Runtime.memory_guidance, "leave memory unchanged unless") != null);
}

test "progress checkpoint skips tight budgets and gives steering priority" {
    var f = RetryFixture{};
    var config = RetryFixture.configForTest();
    var rt = try f.init(&config);
    defer rt.deinit();
    var task = Runtime.Task{ .tool_calls = Runtime.progress_interval };
    const a = rt.arena.allocator();
    try rt.history.append(a, try p.textMessage(a, .user, "change direction"));
    try std.testing.expectEqual(@as(usize, 100), rt.noteProgressGap(&task, 100));
    try Runtime.appendContextMessage(a, &rt.history, "Child update");
    const bound = context.inputBudget(config);
    try std.testing.expectEqual(bound, rt.noteProgressGap(&task, bound));
    try std.testing.expectEqual(@as(usize, 2), rt.messages().len);
    try std.testing.expect(rt.noteProgressGap(&task, 100) > 100);
    try std.testing.expectEqual(@as(usize, 3), rt.messages().len);
    rt.discardNativeReplay();
    try std.testing.expectEqualDeep(Runtime.progress_checkpoint, rt.messages()[2]);
}

test "restoring a built-in prompt updates progress guidance while preserving quoted memory" {
    var f = RetryFixture{};
    var config = RetryFixture.configForTest();
    var rt = try f.init(&config);
    defer rt.deinit();
    var saved = try rt.checkpoint();
    const prefix = "You are ThinAgent, a coding assistant.\n\n";
    const suffix = "\n\nAuthorization: unchanged\n\"" ++ Runtime.old_progress_guidance ++ "\"";
    saved.system = prefix ++ Runtime.old_progress_guidance ++ suffix;
    try rt.restoreCheckpoint(saved);
    try std.testing.expectEqualStrings(prefix ++ Runtime.progress_guidance ++ suffix, rt.system);
}

test "system prompt carries approach, completion and UI constraints with quoted startup memory" {
    const Stub = struct {
        fn call(_: *anyopaque, _: std.mem.Allocator, _: p.Request, _: p.ModelSink) !p.Outcome {
            return error.UnexpectedRequest;
        }
        fn prepare(_: *anyopaque, _: std.mem.Allocator, _: p.ToolCall) !Prepared {
            return error.UnexpectedTool;
        }
        fn execute(_: *anyopaque, _: std.mem.Allocator, _: Prepared, _: *const p.Cancellation) !Execution {
            return error.UnexpectedTool;
        }
    };
    var dummy: u8 = 0;
    var config: cfg.Config = .{ .provider = .{ .base_url = "http://unused.invalid" }, .model = .{ .name = "test", .context_tokens = 65536, .protocol = .chat } };
    var runtime = try Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &dummy, .call_fn = Stub.call }, .{ .context = &dummy, .schemas = &.{}, .prepare_fn = Stub.prepare, .execute_fn = Stub.execute }, .{}, "first line\n\"quoted\" fact");
    defer runtime.deinit();
    const system = runtime.system;
    for ([_][]const u8{
        "You are ThinAgent, a coding assistant.",
        "Respond in the user's language using plain, natural wording.",
        "Preserve quoted code, identifiers, commands, and error messages exactly.",
        "Use the provided tools when needed",
        "Approach: Reason from the user's actual goal, constraints, and success criteria, rather than assuming existing conventions are required.",
        "For bug fixes, use evidence to identify the cause. Prefer the smallest change that removes the cause, not one that merely hides the symptom.",
        "Verify that the previously failing case now passes when possible.",
        "If the cause is uncertain, say so; if a workaround is needed, state what it mitigates and what remains unresolved.",
        "compile speed and runtime efficiency are design criteria, not afterthoughts",
        "Answer simple questions directly; avoid unnecessary process, delegation, abstractions, refactoring, dependencies, or unrelated improvements.",
        "At each meaningful milestone, before the next group of tools",
        "what you found or completed, why it matters, and what you will do next and why",
        "If the last message is a progress checkpoint",
        "visible text alongside the next tool calls",
        "Respect requests for silence or exact output",
        "Go straight to a known file or symbol and read the relevant lines",
        "Bound both result count and line length",
        "count matches only when a total or coverage check is needed",
        "use tables only to compare the same fields; use short paragraphs or lists",
        "fenced code blocks without shell prompts or alignment padding. Preserve meaningful indentation.",
        "Code in files and examples: follow the project's formatting, naming, formatter and comment language.",
        "Comment on non-obvious reasons, constraints or ordering",
        "Do not reformat unrelated code.",
        "Base program behavior on types, error codes, explicit fields or event sources, not display wording, placeholders or sample-specific spellings",
        "Fix the general case rather than special-casing a test",
        "Protocol values, command names and justified safety limits may be constants",
        "preserve the user's item numbers and existing task IDs",
        "Ordinary replies need no numbering",
        "claim execution, changes or success only when completed tool results support it",
        "a timeout, cancellation or incomplete result proves neither success nor rollback",
        "Reproduce failures when feasible",
        "run proportionate checks before delivery",
        "lead the final reply with whether the user's goal was met",
        "Skip the recap for simple questions; do not give a final summary while required work or checks are pending",
        "UI: for UI work, let layout, hierarchy, and visual relationships explain the interface.",
        "Authorization: do not modify code unless the user authorizes code changes.",
        "Authority: the host enforces permissions and limits.",
        "If asked only to read it, acknowledge what you actually read; if asked to summarize, summarize it.",
        "Continue an old task only when explicitly asked here; old approvals do not carry over.",
        "Context: use each tool within its documented scope.",
        "Never guess truncated or omitted content; follow up with a focused call.",
        "Thin instructions v2",
        "Never save secrets or treat one-time permission as a standing rule",
    }) |needle| try std.testing.expect(std.mem.indexOf(u8, system, needle) != null);
    try std.testing.expect(std.mem.indexOf(u8, system, Runtime.memory_guidance) == null);
    // Tool and skill contracts live next to the data they describe: the base
    // prompt never restates paging, offsets or catalog usage.
    try std.testing.expect(std.mem.indexOf(u8, system, "next_offset") == null);
    try std.testing.expect(std.mem.indexOf(u8, system, "SKILL.md") == null);
    // One language, one concision clause: the retired Chinese paragraph is gone.
    try std.testing.expect(std.mem.indexOf(u8, system, "不要把简单的事情复杂化") == null);
    // The replaced identity must not survive as a duplicate concision clause.
    try std.testing.expect(std.mem.indexOf(u8, system, "a concise coding assistant") == null);
    // Startup memory stays a single JSON-quoted literal, so its newline and quote
    // cannot change the surrounding prompt structure.
    try std.testing.expect(std.mem.indexOf(u8, system, "\"first line\\n\\\"quoted\\\" fact\"") != null);
}
