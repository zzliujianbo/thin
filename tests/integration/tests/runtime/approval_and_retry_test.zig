test "cancellation closes all committed tool calls without replaying side effects" {
    var cancel = p.Cancellation{};
    var fake = Fake{ .calls_per_response = 2, .cancel_after_execution = &cancel };
    const config = configuration();
    var runtime = try r.Runtime.init(std.testing.allocator, std.testing.io, &config, fake.model(), fake.executor(), fake.host(), "");
    defer runtime.deinit();
    fake.current_runtime = &runtime;
    const previous = try @import("../core/todo.zig").List.from(&.{.{ .content = "Unfinished step", .status = .in_progress }});
    runtime.todos.replace(runtime.io, previous);
    const terminal = try runtime.run("Do the task", &cancel);
    try std.testing.expect(previous.eql(&runtime.todos.list));
    try std.testing.expectEqual(r.Status.canceled, terminal.status);
    try std.testing.expectEqual(@as(u32, 1), fake.executions);
    try std.testing.expectEqual(@as(u32, 1), fake.normal_calls);
    try std.testing.expectEqual(@as(u32, 1), fake.terminals);

    const messages = runtime.messages();
    try std.testing.expectEqual(@as(usize, 4), messages.len);
    // 第 4 条消息是被取消的工具调用的结果。
    try std.testing.expect(messages[3].blocks[0].tool_result.canceled);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // 检查消息历史结构是否合法（边界校验）。
    _ = try context.boundaries(arena.allocator(), messages);
}
test "model proxy cleanup failure poisons Runtime before any further model call" {
    const Broken = struct {
        calls: usize = 0,
        fn call(raw: *anyopaque, _: std.mem.Allocator, _: p.Request, _: p.ModelSink) !p.Outcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            return error.CleanupFailed;
        }
    };
    var broken: Broken = .{};
    var fake: Fake = .{};
    const config = configuration();
    var runtime = try r.Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &broken, .call_fn = Broken.call }, fake.executor(), fake.host(), "");
    defer runtime.deinit();
    var cancel: p.Cancellation = .{};
    const first = try runtime.run("owned proxy request", &cancel);
    try std.testing.expectEqual(r.Status.failed, first.status);
    try std.testing.expectEqual(error.CleanupFailed, first.detail.?);
    try std.testing.expect(runtime.poisoned);
    _ = try runtime.run("must not send again", &cancel);
    try std.testing.expectEqual(@as(usize, 1), broken.calls);
    try std.testing.expectEqual(@as(u32, 0), fake.executions);
}
test "cleanup failure poisons the Runtime rather than reporting cancellation success" {
    var fake = Fake{ .cleanup_failure = true };
    const config = configuration();
    var runtime = try r.Runtime.init(std.testing.allocator, std.testing.io, &config, fake.model(), fake.executor(), fake.host(), "");
    defer runtime.deinit();
    fake.current_runtime = &runtime;
    var cancel = p.Cancellation{};
    const terminal = try runtime.run("Do the task", &cancel);
    try std.testing.expectEqual(r.Status.failed, terminal.status);
    try std.testing.expectEqual(error.CleanupFailed, terminal.detail.?);

    const later = try runtime.run("again", &cancel);
    try std.testing.expectEqual(r.Status.failed, later.status);
    // 第二次运行不应再执行工具。
    try std.testing.expectEqual(@as(u32, 1), fake.executions);
}
test "throwing cleanup failure during preparation blocks remaining calls and future tasks" {
    try throwingCleanupFailure(true);
}
test "throwing cleanup failure during execution blocks remaining calls and future tasks" {
    try throwingCleanupFailure(false);
}
test "Runtime rolls a single summary within a long plain tool task and continues" {
    var fake = Fake{ .stop_after = 8, .output = &long_output };
    const config = smallConfiguration();
    var runtime = try r.Runtime.init(std.testing.allocator, std.testing.io, &config, fake.model(), fake.executor(), fake.host(), "");
    defer runtime.deinit();
    fake.current_runtime = &runtime;
    var cancel = p.Cancellation{};
    const terminal = try runtime.run("Do the task", &cancel);
    try std.testing.expectEqual(r.Status.success, terminal.status);
    try std.testing.expect(fake.summary_calls > 0);
    try std.testing.expectEqual(fake.summary_calls, fake.compactions);
    try std.testing.expectEqual(@as(u32, 8), fake.executions);

    var summaries: usize = 0;
    // 历史中应恰好只有一条 context（摘要）消息。
    for (runtime.messages()) |message| if (message.role == .context) {
        summaries += 1;
    };
    try std.testing.expectEqual(@as(usize, 1), summaries);

    // 受保护的原始任务消息应仍然指向 "Do the task"。
    try std.testing.expectEqualStrings("Do the task", runtime.messages()[runtime.protected_index].blocks[0].text);
    try std.testing.expectEqual(fake.summary_calls, terminal.usage.summary_calls);
}
test "summary tool calls are never executed and failure preserves history" {
    var fake = Fake{ .stop_after = 20, .output = &long_output, .bad_summary = true };
    const config = smallConfiguration();
    var runtime = try r.Runtime.init(std.testing.allocator, std.testing.io, &config, fake.model(), fake.executor(), fake.host(), "");
    defer runtime.deinit();
    fake.current_runtime = &runtime;
    var cancel = p.Cancellation{};
    const terminal = try runtime.run("Do the task", &cancel);
    try std.testing.expectEqual(r.Status.paused, terminal.status);
    try std.testing.expectEqual(error.SummaryRequestedTool, terminal.detail.?);
    try std.testing.expectEqual(@as(u32, 1), fake.summary_calls);
    try std.testing.expect(fake.failed_summary_preserved);
    try std.testing.expectEqual(@as(u32, 0), fake.compactions);

    // 每次普通调用的工具都应执行，摘要里的工具调用不计入。
    try std.testing.expectEqual(fake.normal_calls, fake.executions);
}
test "cancel during summary preserves old history and does not resume model calls" {
    var cancel = p.Cancellation{};
    var fake = Fake{ .stop_after = 20, .output = &long_output, .cancel_summary = &cancel };
    const config = smallConfiguration();
    var runtime = try r.Runtime.init(std.testing.allocator, std.testing.io, &config, fake.model(), fake.executor(), fake.host(), "");
    defer runtime.deinit();
    fake.current_runtime = &runtime;
    const terminal = try runtime.run("Do the task", &cancel);
    try std.testing.expectEqual(r.Status.canceled, terminal.status);
    try std.testing.expectEqual(@as(u32, 1), fake.summary_calls);
    try std.testing.expectEqual(@as(u32, 0), fake.compactions);
    try std.testing.expectEqual(fake.before_summary_tokens, runtime.estimatedTokens());
    try std.testing.expectEqual(@as(u32, 1), fake.terminals);
}
test "actual summary context distinguishes thrown request from rejected atomic commit" {
    for ([_]bool{ true, false }) |throws| {
        var cancel: p.Cancellation = .{};
        var fake: Fake = .{
            .stop_after = 20,
            .output = &long_output,
            .nonzero_usage = true,
            .throw_summary = throws,
            .bad_summary = !throws,
            .summary_usage = .{ .input_tokens = 12, .output_tokens = 34, .total_tokens = 46 },
            .cancel_compaction_failure = &cancel,
        };
        const config = smallConfiguration();
        var runtime = try r.Runtime.init(std.testing.allocator, std.testing.io, &config, fake.model(), fake.executor(), fake.host(), "");
        defer runtime.deinit();
        fake.current_runtime = &runtime;
        // Leave space for a second tool round before the trigger: the most
        // recent call/result pair cannot itself be the summary candidate.
        const trigger = context.threshold(context.inputBudget(config), cfg.Policy.compaction_trigger_percent);
        const spare = trigger -| runtime.estimatedTokens();
        try std.testing.expect(spare > 0);
        fake.output = long_output[0..@min(spare, long_output.len)];
        const terminal = try runtime.run("Do the task", &cancel);
        try std.testing.expectEqual(r.Status.canceled, terminal.status);
        if (fake.summary_calls == 0) std.debug.print("Summary fixture pre-call failure: {s}\n", .{@errorName(fake.compaction_error.?)});
        try std.testing.expectEqual(@as(u32, 1), fake.summary_calls);
        try std.testing.expect(fake.before_summary_context.?.known and fake.before_summary_context.?.tokens > 0);
        try std.testing.expect(fake.failed_summary_preserved);
        try std.testing.expectEqual(fake.before_summary_tokens, runtime.estimatedTokens());
        try std.testing.expectEqual(@as(u32, 0), fake.compactions);
        try std.testing.expectEqual(fake.normal_calls, fake.executions);
        const snapshot = terminal.context_snapshot.?;
        try std.testing.expectEqualDeep(fake.before_summary_context.?, snapshot);
        try std.testing.expectEqualDeep(runtime.contextSnapshot(), snapshot);
        try std.testing.expectEqual(@as(u32, if (throws) 0 else 1), terminal.usage.summary_calls);
        for (runtime.messages()) |message| try std.testing.expect(message.role != .context);
    }
}
test "explicit cancellation reaches a blocked individual model request" {
    const Job = struct {
        runtime: *r.Runtime,
        cancel: *p.Cancellation,
        fn run(self: *@This()) !r.Terminal {
            return self.runtime.run("Do the task", self.cancel);
        }
    };
    var fake = Fake{ .block_model = true };
    const config = configuration();
    var runtime = try r.Runtime.init(std.testing.allocator, std.testing.io, &config, fake.model(), fake.executor(), fake.host(), "");
    defer runtime.deinit();
    fake.current_runtime = &runtime;
    var cancel = p.Cancellation{};
    var job = Job{ .runtime = &runtime, .cancel = &cancel };
    var future = try std.Io.concurrent(std.testing.io, Job.run, .{&job});
    defer {
        cancel.cancel();
        _ = future.cancel(std.testing.io) catch {};
    }
    var attempts: usize = 0;
    while (!fake.entered_model.load(.acquire) and attempts < 500) : (attempts += 1)
        try std.Io.sleep(std.testing.io, .fromMilliseconds(2), .awake);
    try std.testing.expect(fake.entered_model.load(.acquire));
    cancel.cancel();
    const terminal = try future.await(std.testing.io);
    try std.testing.expectEqual(r.Status.canceled, terminal.status);
    try std.testing.expectEqual(error.Canceled, terminal.detail.?);
    try std.testing.expectEqual(@as(u32, 1), fake.terminals);
}
test "standalone runtime pairs observer spans for commit and finish without delta spans" {
    const Capture = struct {
        records: [32]diagnostics.Record = undefined,
        count: usize = 0,
        next_id: u64 = 0,
        overflow: bool = false,
        text_index: ?usize = null,
        reasoning_index: ?usize = null,
        committed_index: ?usize = null,
        finished_index: ?usize = null,

        fn next(ctx: ?*anyopaque) u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.next_id += 1;
            return self.next_id;
        }
        fn emit(ctx: ?*anyopaque, record: diagnostics.Record) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.count == self.records.len) {
                self.overflow = true;
                return;
            }
            self.records[self.count] = record;
            self.count += 1;
        }
        fn observe(ctx: ?*anyopaque, observation: r.Observation) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (observation != .event) return;
            switch (observation.event) {
                .text => self.text_index = self.count,
                .reasoning => self.reasoning_index = self.count,
                .assistant_committed => self.committed_index = self.count,
                .finished => self.finished_index = self.count,
                else => {},
            }
        }
        fn expectPair(self: *const @This(), start: usize, stage: diagnostics.Stage, result: diagnostics.Result) !u64 {
            try std.testing.expect(start + 1 < self.count);
            const begin = self.records[start];
            const end = self.records[start + 1];
            try std.testing.expectEqual(stage, begin.stage);
            try std.testing.expectEqual(stage, end.stage);
            try std.testing.expectEqual(diagnostics.Phase.begin, begin.phase);
            try std.testing.expectEqual(diagnostics.Phase.end, end.phase);
            try std.testing.expect(begin.span_id != 0);
            try std.testing.expectEqual(begin.span_id, end.span_id);
            try std.testing.expect(begin.result == null);
            try std.testing.expectEqual(result, end.result.?);
            if (result == .ok) try std.testing.expect(end.error_name == null);
            return begin.span_id;
        }
    };

    for ([_]bool{ false, true }) |disconnect| {
        var fake: Fake = .{ .stop_after = 0, .emit_reasoning = true, .disconnect_committed = disconnect };
        const config = configuration();
        var runtime = try r.Runtime.init(std.testing.allocator, std.testing.io, &config, fake.model(), fake.executor(), fake.host(), "");
        defer runtime.deinit();
        var capture: Capture = .{};
        runtime.diagnostics = .{ .context = &capture, .emit_fn = Capture.emit, .next_fn = Capture.next };
        runtime.observer = .{ .context = &capture, .notify_fn = Capture.observe };
        var cancel: p.Cancellation = .{};
        const terminal = try runtime.run("short turn", &cancel);
        try std.testing.expectEqual(if (disconnect) r.Status.failed else r.Status.success, terminal.status);
        if (disconnect) try std.testing.expectEqual(error.HostDisconnected, terminal.detail.?);
        try std.testing.expectEqual(@as(u32, 1), fake.normal_calls);
        try std.testing.expectEqual(@as(u32, 0), fake.executions);
        try std.testing.expectEqual(@as(u32, 1), fake.terminals);
        try std.testing.expect(!capture.overflow);
        try std.testing.expect(capture.text_index != null and capture.reasoning_index != null);
        try std.testing.expect(capture.committed_index != null and capture.finished_index != null);
        const committed = capture.committed_index.?;
        const finished = capture.finished_index.?;
        try std.testing.expect(committed >= 2 and finished > committed);
        try std.testing.expect(capture.text_index.? < committed and capture.reasoning_index.? < committed);
        try std.testing.expectEqual(diagnostics.Stage.assistant_commit, capture.records[committed - 2].stage);
        try std.testing.expectEqual(diagnostics.Phase.point, capture.records[committed - 2].phase);
        const commit_id = try capture.expectPair(committed - 1, .observer, .ok);
        const finished_id = try capture.expectPair(finished - 1, .observer, .ok);
        try std.testing.expect(commit_id != finished_id);
        _ = try capture.expectPair(committed + 1, .host_emit, if (disconnect) .failed else .ok);
        _ = try capture.expectPair(finished + 1, .host_emit, .ok);
        if (disconnect) try std.testing.expectEqualStrings("HostDisconnected", capture.records[committed + 2].error_name.?.name());
        var observer_records: usize = 0;
        var commit_points: usize = 0;
        for (capture.records[0..capture.count]) |record| {
            if (record.stage == .observer) observer_records += 1;
            if (record.stage == .assistant_commit and record.phase == .point) commit_points += 1;
        }
        try std.testing.expectEqual(@as(usize, 4), observer_records);
        try std.testing.expectEqual(@as(usize, 1), commit_points);
    }
}
test "canonical final-only output reaches the host without native replay" {
    var fake = Fake{ .stop_after = 0, .omit_deltas = true };
    const config = configuration();
    var runtime = try r.Runtime.init(std.testing.allocator, std.testing.io, &config, fake.model(), fake.executor(), fake.host(), "");
    defer runtime.deinit();
    fake.current_runtime = &runtime;
    var cancel = p.Cancellation{};
    const terminal = try runtime.run("Do the task", &cancel);
    try std.testing.expectEqual(r.Status.success, terminal.status);
    try std.testing.expectEqualStrings("done", fake.committed_text);
}
test "disconnect publishing a committed tool batch still closes every call" {
    var fake = Fake{ .disconnect_committed = true };
    const config = configuration();
    var runtime = try r.Runtime.init(std.testing.allocator, std.testing.io, &config, fake.model(), fake.executor(), fake.host(), "");
    defer runtime.deinit();
    fake.current_runtime = &runtime;
    var cancel = p.Cancellation{};
    const terminal = try runtime.run("Do the task", &cancel);
    try std.testing.expectEqual(r.Status.failed, terminal.status);
    try std.testing.expectEqual(@as(u32, 0), fake.executions);
    try std.testing.expectEqual(@as(usize, 3), runtime.messages().len);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // 检查消息历史结构是否合法（边界校验）。
    _ = try context.boundaries(arena.allocator(), runtime.messages());
}
test "output limit pauses reasoning-only run without replay budget mutation or tool execution" {
    var fixture: OutputLimitFixture = .{};
    var config = OutputLimitFixture.config();
    var runtime = try r.Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &fixture, .call_fn = OutputLimitFixture.call }, .{ .context = &fixture, .schemas = &.{}, .prepare_fn = OutputLimitFixture.prepare, .execute_fn = OutputLimitFixture.execute }, .{ .context = &fixture, .emit_fn = OutputLimitFixture.event }, "");
    defer runtime.deinit();
    var cancel: p.Cancellation = .{};
    const terminal = try runtime.run("original goal", &cancel);
    try std.testing.expectEqual(r.Status.paused, terminal.status);
    try std.testing.expectEqual(error.OutputLimitReached, terminal.detail.?);
    try std.testing.expectEqual(p.FailureKind.output_limit, terminal.model_failure.?);
    try std.testing.expectEqual(@as(usize, 1), fixture.normal);
    try std.testing.expectEqual(@as(usize, 0), fixture.summaries);
    try std.testing.expectEqual(@as(usize, 0), fixture.executions);
    try std.testing.expectEqual(@as(usize, 1), fixture.finished);
    try std.testing.expectEqual(@as(u32, 1), terminal.usage.normal_calls);
    try std.testing.expectEqual(@as(?u64, 4096), terminal.usage.normal.output_tokens);
    try std.testing.expectEqual(@as(?u64, 4096), terminal.usage.normal.reasoning_tokens);
    try std.testing.expectEqual(@as(usize, 1), runtime.messages().len);
    try std.testing.expectEqualStrings("original goal", runtime.messages()[0].blocks[0].text);
    try std.testing.expectEqualDeep(config, runtime.config.*);
    fixture.limited = false;
    try std.testing.expectEqual(r.Status.success, (try runtime.run("continue explicitly", &cancel)).status);
    try std.testing.expectEqual(@as(usize, 2), fixture.normal);
    try std.testing.expectEqual(@as(usize, 0), fixture.executions);
}
