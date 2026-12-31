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

test "manual retry continues an admitted request without repeating tools or prompts" {
    const failures = [_]p.Failure{
        .{ .kind = .transport, .message = "CurlTransport", .transport_diagnostic = .{ .request_admitted = true, .replay_blocked = true, .curl_code = 42 } },
        .{ .kind = .transport, .message = "lost", .transport_diagnostic = .{ .request_admitted = true, .curl_code = 56 } },
        .{ .kind = .timeout, .message = "timeout", .transport_diagnostic = .{ .request_admitted = true } },
        .{ .kind = .transport, .message = "truncated", .http_status = 200, .observed_content = true },
    };
    for (failures) |failure| for ([_]bool{ false, true }) |tool_first| {
        var f: RetryFixture = .{ .tool_first = tool_first, .failure = failure };
        var config = RetryFixture.configForTest();
        var rt = try f.init(&config);
        defer rt.deinit();
        var token: p.Cancellation = .{};
        const result = try rt.run("test", &token);
        try std.testing.expectEqual(error.ModelRequestFailed, result.detail.?);
        try std.testing.expect(result.connection_lost and result.retry_available and rt.canRetry());
        try std.testing.expectEqualStrings("Connection lost.", result.failureText());
        try std.testing.expect(rt.retry_step.?.exact == null);
        try std.testing.expectEqual(@as(usize, 1) + @intFromBool(tool_first), f.calls);
        const len = rt.messages().len;
        try std.testing.expect((try rt.retry(&token)).retry_available);
        try std.testing.expectEqual(len, rt.messages().len);
        f.fail = false;
        try std.testing.expectEqual(Status.success, (try rt.retry(&token)).status);
        try std.testing.expectEqual(len + 1, rt.messages().len);
        try std.testing.expectEqual(@as(usize, @intFromBool(tool_first)), f.executions);
        try std.testing.expect(!rt.canRetry());
    };
}

test "manual retry resumes a saved failure with or without legacy recovery information" {
    const a = std.testing.allocator;
    var config = RetryFixture.configForTest();
    var f: RetryFixture = .{ .tool_first = true, .failure = .{ .kind = .transport, .message = "lost", .transport_diagnostic = .{ .request_admitted = true } } };
    var rt = try f.init(&config);
    defer rt.deinit();
    var box = Inbox{};
    defer box.deinit();
    rt.inbox = &box;
    _ = try box.enqueue(a, .steering, "additional constraint");
    var token: p.Cancellation = .{};
    _ = try rt.run("original", &token);
    var state = try rt.checkpoint();
    try std.testing.expect(state.recovery == .connection_lost);
    try std.testing.expectEqualStrings("original", state.messages[state.recovery_goal.?].blocks[0].text);
    f.fail = false;
    for ([_]bool{ false, true }) |legacy| {
        if (legacy) {
            state.recovery = null;
            state.recovery_goal = null;
        }
        const bytes = try checkpoint_mod.encode(a, state);
        defer a.free(bytes);
        const parsed = try checkpoint_mod.decode(a, bytes);
        defer parsed.deinit();
        var restored = try f.init(&config);
        defer restored.deinit();
        const calls = f.calls;
        try restored.restoreCheckpoint(parsed.value);
        try std.testing.expect(restored.canRetry() and restored.retry_step.?.exact == null);
        try std.testing.expectEqual(rt.protected_index, restored.protected_index);
        try std.testing.expectEqual(!legacy, restored.savedRecovery() == .connection_lost);
        try std.testing.expectEqual(calls, f.calls);
        try std.testing.expectEqual(Status.success, (try restored.retry(&token)).status);
        try std.testing.expectEqual(calls + 1, f.calls);
        try std.testing.expectEqual(@as(usize, 1), f.executions);
        try std.testing.expectEqual(state.messages.len + 1, restored.messages().len);
        try std.testing.expectEqualStrings("committed result", restored.messages()[state.messages.len - 1].blocks[0].tool_result.text);
        try std.testing.expect((try restored.checkpoint()).recovery == null);
        try std.testing.expectError(error.NoRetryAvailable, restored.retry(&token));
    }
}

test "manual retry preserves the goal across repeated disconnects and final reports" {
    var config = RetryFixture.configForTest();
    var f = RetryFixture{ .failure = .{ .kind = .transport, .message = "lost", .transport_diagnostic = .{ .request_admitted = true } } };
    var rt = try f.init(&config);
    defer rt.deinit();
    var token: p.Cancellation = .{};
    _ = try rt.run("original", &token);
    var box = Inbox{};
    defer box.deinit();
    rt.inbox = &box;
    _ = try box.enqueue(std.testing.allocator, .steering, "followup");
    _ = try rt.retry(&token);
    var state = try rt.checkpoint();
    try std.testing.expectEqualStrings("followup", state.messages[state.messages.len - 1].blocks[0].text);
    try std.testing.expectEqual(rt.protected_index, Runtime.resumeGoal(state).?);
    const history = [_]p.Message{
        .{ .role = .user, .blocks = &.{.{ .text = "original" }} },
        .{ .role = .assistant, .blocks = &.{.{ .text = "reply" }} },
        .{ .role = .context, .blocks = &.{.{ .text = "Child task update" }} },
    };
    state.messages = &history;
    state.turn_stats = &.{.{ .after_messages = 3, .status = .failed, .files_edited = null, .tool_calls = 0, .duration_ms = 0 }};
    state.recovery_goal = 0;
    var restored = try f.init(&config);
    defer restored.deinit();
    try restored.restoreCheckpoint(state);
    try std.testing.expect(restored.canRetry());
    state.recovery_goal = 1;
    try std.testing.expectError(error.InvalidHistory, checkpoint_mod.validateStructure(std.testing.allocator, state));
}

test "manual retry leaves an incomplete parallel tool group readable without offering to send it" {
    const messages = [_]p.Message{
        .{ .role = .user, .blocks = &.{.{ .text = "task" }} },
        .{ .role = .assistant, .blocks = &.{
            .{ .tool_call = .{ .id = "a", .name = "read_file", .arguments = "{}" } },
            .{ .tool_call = .{ .id = "b", .name = "read_file", .arguments = "{}" } },
        } },
        .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "a", .text = "done" } }} },
    };
    var config = RetryFixture.configForTest();
    var f = RetryFixture{};
    var rt = try f.init(&config);
    defer rt.deinit();
    var state = try rt.checkpoint();
    state.messages = &messages;
    state.turn_stats = &.{.{ .after_messages = messages.len, .status = .failed, .files_edited = null, .tool_calls = 2, .duration_ms = 0 }};
    try rt.restoreCheckpoint(state);
    try std.testing.expect(!rt.canRetry() and rt.messages().len == messages.len);
    try std.testing.expect(f.calls == 0 and f.executions == 0);
}

test "manual retry excludes stale legacy boundaries completed replies and local commands" {
    const messages = [_]p.Message{
        .{ .role = .user, .blocks = &.{.{ .text = "task" }} },
        .{ .role = .assistant, .blocks = &.{.{ .text = "done" }} },
        .{ .role = .tool, .origin = .local_command, .blocks = &.{} },
    };
    var turns = [_]checkpoint_mod.TurnStat{.{ .after_messages = 1, .status = .failed, .files_edited = null, .tool_calls = 0, .duration_ms = 0 }};
    var state: checkpoint_mod.State = .{ .system = "", .messages = messages[0..1], .selector = llm.Selector.init(.chat), .estimator = .{}, .last_context_tokens = null, .permission_id = 0, .turn_stats = &turns };
    try std.testing.expectEqual(@as(?usize, 0), Runtime.resumeGoal(state));
    state.poisoned = true;
    try std.testing.expect(Runtime.resumeGoal(state) == null);
    state.poisoned = false;
    turns[0].before_messages = 1;
    try std.testing.expect(Runtime.resumeGoal(state) == null);
    turns[0].before_messages = 0;
    for ([_]Status{ .success, .paused, .canceled }) |status| {
        turns[0].status = status;
        try std.testing.expect(Runtime.resumeGoal(state) == null);
    }
    turns[0].status = .failed;
    state.messages = messages[0..2];
    try std.testing.expect(Runtime.resumeGoal(state) == null);
    turns[0].after_messages = 2;
    try std.testing.expect(Runtime.resumeGoal(state) == null);
    state.messages = &messages;
    turns[0].after_messages = 3;
    try std.testing.expect(Runtime.resumeGoal(state) == null);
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
        .metrics = terminal.metrics,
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

test "invalid chat arguments allow explicit regeneration without duplicating prompts or committed work" {
    for ([_]bool{ false, true }) |tool_first| {
        var f: RetryFixture = .{ .tool_first = tool_first, .failure = .{
            .kind = .protocol,
            .message = "InvalidToolArguments",
            .http_status = 200,
            .observed_content = true,
            .invalid_tool_arguments = true,
        } };
        var config = RetryFixture.configForTest();
        var rt = try f.init(&config);
        defer rt.deinit();
        var cancel: p.Cancellation = .{};
        const failed = try rt.run("explain", &cancel);
        try std.testing.expect(failed.retry_available and !failed.connection_lost and rt.canRetry());
        try std.testing.expect(rt.retry_step.?.exact == null);
        const executed: usize = @intFromBool(tool_first);
        try std.testing.expectEqual(executed + 1, f.calls);
        const before = rt.messages().len;
        try std.testing.expect((try rt.retry(&cancel)).retry_available);
        try std.testing.expectEqual(before + 1, rt.messages().len);
        const cue = Runtime.contextText(rt.messages()[before]).?;
        try std.testing.expect(std.mem.find(u8, cue, "invalid tool arguments") != null);
        f.fail = false;
        try std.testing.expectEqual(Status.success, (try rt.retry(&cancel)).status);
        try std.testing.expectEqual(before + 2, rt.messages().len);
        try std.testing.expectEqual(executed, f.executions);
        try std.testing.expectEqual(executed + 3, f.calls);
        try std.testing.expect(!rt.canRetry());
    }
}

test "invalid chat arguments do not push a full but valid retry over the input budget" {
    var f: RetryFixture = .{ .failure = .{
        .kind = .protocol,
        .message = "InvalidToolArguments",
        .http_status = 200,
        .observed_content = true,
        .invalid_tool_arguments = true,
    } };
    var config = RetryFixture.configForTest();
    config.limits.compaction_enabled = false;
    // The existing prompt still fits, but an optional protocol hint would not.
    f.failure.usage.input_tokens = context.inputBudget(config) - 1;
    var rt = try f.init(&config);
    defer rt.deinit();
    var cancel: p.Cancellation = .{};
    try std.testing.expect((try rt.run("explain", &cancel)).retry_available);
    try std.testing.expectEqual(f.failure.usage.input_tokens, rt.last_normal_input_tokens);
    const before = rt.messages().len;
    f.fail = false;
    const result = try rt.retry(&cancel);
    try std.testing.expectEqual(Status.success, result.status);
    try std.testing.expectEqual(2, f.calls);
    try std.testing.expectEqual(before + 1, rt.messages().len);
}

test "manual retry rejects HTTP protocol cancellation and contradictory delivery evidence" {
    const cases = [_]p.Failure{
        .{ .kind = .transport, .message = "PreSendConnect", .transport_diagnostic = .{ .attempts = 4 } },
        .{ .kind = .timeout, .message = "deadline", .transport_diagnostic = .{ .attempts = 2 } },
        .{ .kind = .transport, .exhausted_pre_send = .pre_connect, .message = "ambiguous", .transport_diagnostic = .{ .request_admitted = true } },
        .{ .kind = .transport, .exhausted_pre_send = .pre_connect, .message = "partial", .observed_content = true },
        .{ .kind = .server, .http_status = 503, .message = "HTTP failure" },
        .{ .kind = .transport, .http_status = 503, .message = "incomplete error body", .transport_diagnostic = .{ .request_admitted = true } },
        .{ .kind = .protocol, .message = "invalid event", .http_status = 200, .observed_content = true },
        .{ .kind = .protocol, .message = "InvalidToolArguments", .http_status = 200, .observed_content = true },
        .{ .kind = .protocol, .message = "bad status", .http_status = 400, .observed_content = true, .invalid_tool_arguments = true },
        .{ .kind = .protocol, .message = "no reply", .http_status = 200, .invalid_tool_arguments = true },
        .{ .kind = .authentication, .message = "Connection lost.", .transport_diagnostic = .{ .request_admitted = true } },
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
        var restored = try f.init(&config);
        defer restored.deinit();
        try restored.restoreCheckpoint(try rt.checkpoint());
        try std.testing.expect(!restored.canRetry());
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

test "manual retry keeps exact request authority live-only and revokes it on changes" {
    var config = RetryFixture.configForTest();
    var f: RetryFixture = .{};
    var rt = try f.init(&config);
    defer rt.deinit();
    var token: p.Cancellation = .{};
    try std.testing.expect((try rt.run("original", &token)).retry_available);
    var restored = try f.init(&config);
    defer restored.deinit();
    try restored.restoreCheckpoint(try rt.checkpoint());
    try std.testing.expect(restored.canRetry() and restored.retry_step.?.exact == null);
    try std.testing.expect(rt.retry_step.?.exact != null);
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
