const CommitCapture = struct {
    count: usize = 0,
    last: ?r.CompactionCommit = null,

    fn notify(raw: ?*anyopaque, observation: r.Observation) void {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        if (observation == .compaction_committed) {
            self.count += 1;
            self.last = observation.compaction_committed;
        }
    }

    fn observer(self: *@This()) r.Observer {
        return .{ .context = self, .notify_fn = notify };
    }
};

test "compaction commit diagnostics distinguish anchored automatic threshold from hard budget rescue" {
    const budget = 6000;
    const old: [3600]u8 = @splat('x');
    const goal: p.Message = .{ .role = .user, .blocks = &.{.{ .text = "current goal" }} };
    for ([_]usize{ c.threshold(budget, cfg.Policy.compaction_trigger_percent), budget, budget + 1 }) |measured| {
        var config = configuration();
        config.model.context_tokens = windowForInputBudget(budget);
        var fake: Fake = .{};
        var capture: CommitCapture = .{};
        var runtime = try r.Runtime.init(a, std.testing.io, &config, fake.model(), fake.executor(), .{}, "");
        defer runtime.deinit();
        runtime.observer = capture.observer();
        const alloc = runtime.arena.allocator();
        try runtime.history.append(alloc, try p.textMessage(alloc, .user, &old));
        try runtime.history.append(alloc, try p.textMessage(alloc, .assistant, "previous reply"));
        try runtime.turn_stats.append(a, .{ .before_messages = 0, .after_messages = 2, .status = .success, .files_edited = 0, .tool_calls = 0, .duration_ms = 17 });
        // Same cheap local estimate in all cases. Only the provider anchor
        // plus this exact staged message crosses the decision boundary.
        runtime.last_normal_estimated_tokens = runtime.estimatedTokens();
        runtime.last_normal_input_tokens = @intCast(measured - c.messageTokens(goal));
        var cancel: p.Cancellation = .{};
        const result = try runtime.run(goal.blocks[0].text, &cancel);
        try std.testing.expectEqual(r.Status.success, result.status);
        try std.testing.expectEqual(@as(usize, 1), fake.summaries);
        try std.testing.expectEqual(@as(usize, 1), fake.normal);
        try std.testing.expectEqual(@as(usize, 1), capture.count);
        const commit = capture.last.?;
        try std.testing.expectEqual(if (measured > budget) r.CompactionReason.hard_budget else .automatic_threshold, commit.reason);
        try std.testing.expect(commit.after < commit.before and commit.before < measured);
        try std.testing.expectEqual(c.Retention{ .cut_message_index = 1, .tail_messages = 2, .tail_groups = 2, .tail_tool_groups = 0, .protected_user_carried = false, .prior_reply_carried = false }, commit.retention);
        const rows = runtime.turnStats();
        try std.testing.expectEqual(@as(usize, 2), rows.len);
        try std.testing.expectEqual(@as(?usize, 1), rows[0].before_messages); // Cut through the first turn: its retained reply, not the summary.
        try std.testing.expectEqual(@as(usize, 2), rows[0].after_messages);
        try std.testing.expectEqual(@as(?usize, 2), rows[1].before_messages);
    }
}

test "compaction commit diagnostics manual carries protected user and counts parallel calls as one tool group" {
    const old: [3600]u8 = @splat('x');
    const config = configuration();
    var fake: Fake = .{};
    var capture: CommitCapture = .{};
    var runtime = try r.Runtime.init(a, std.testing.io, &config, fake.model(), fake.executor(), .{}, "");
    defer runtime.deinit();
    runtime.observer = capture.observer();
    const alloc = runtime.arena.allocator();
    try runtime.history.append(alloc, try p.textMessage(alloc, .user, &old));
    try runtime.history.append(alloc, try p.textMessage(alloc, .assistant, "previous reply"));
    try runtime.history.append(alloc, try p.textMessage(alloc, .user, "protected"));
    var cancel: p.Cancellation = .{};
    // Ends exactly at the cut; copying the protected user cannot carry this row.
    try std.testing.expectEqual(r.Status.failed, (try runtime.run(" ", &cancel)).status);
    try runtime.history.appendSlice(alloc, &.{
        .{ .role = .assistant, .blocks = &.{
            .{ .tool_call = .{ .id = "a", .name = "probe", .arguments = "{}" } },
            .{ .tool_call = .{ .id = "b", .name = "probe", .arguments = "{}" } },
        } },
        .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "a", .text = "first" } }} },
        .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "b", .text = "second" } }} },
    });
    var stopped: p.Cancellation = .{};
    stopped.cancel();
    const canceled = try runtime.compactContext(&stopped);
    try std.testing.expectEqual(r.Status.canceled, canceled.status);
    fake.exhausted = true;
    const paused = try runtime.compactContext(&cancel);
    try std.testing.expectEqual(r.Status.paused, paused.status);
    for (runtime.turnStats(), [_]usize{ 3, 6, 6 }) |row, boundary| try std.testing.expectEqual(boundary, row.after_messages);
    fake.exhausted = false;
    const before = runtime.estimatedTokens();
    const first = try runtime.compactContext(&cancel);
    try std.testing.expectEqual(r.Status.success, first.status);
    try std.testing.expectEqual(@as(usize, 2), fake.summaries);
    try std.testing.expectEqual(@as(usize, 0), fake.normal);
    try std.testing.expectEqual(@as(usize, 1), capture.count);
    const commit = capture.last.?;
    try std.testing.expectEqual(r.CompactionReason.manual, commit.reason);
    try std.testing.expectEqual(before, commit.before);
    try std.testing.expectEqual(runtime.estimatedTokens(), commit.after);
    try std.testing.expectEqual(c.Retention{ .cut_message_index = 3, .tail_messages = 3, .tail_groups = 1, .tail_tool_groups = 1, .protected_user_carried = true, .prior_reply_carried = false }, commit.retention);
    try std.testing.expectEqualStrings("protected", runtime.messages()[runtime.protected_index].blocks[0].text);
    for (runtime.turnStats(), [_]r.Terminal{ canceled, paused, first }) |row, t| {
        try std.testing.expectEqual(@as(?usize, 5), row.before_messages); // /compact owns none of the retained old tools.
        try std.testing.expectEqual(@as(usize, 5), row.after_messages);
        try std.testing.expectEqual(t.status, row.status);
        try std.testing.expectEqual(t.duration_ms.?, row.duration_ms);
    }
    // Another commit now retires that tool group, including its rebased rows.
    const owned = runtime.arena.allocator();
    try runtime.history.append(owned, try p.textMessage(owned, .user, "next goal"));
    try runtime.history.append(owned, try p.textMessage(owned, .assistant, "next reply"));
    const latest = try runtime.compactContext(&stopped);
    const second = try runtime.compactContext(&cancel);
    try std.testing.expectEqual(r.Status.success, second.status);
    try std.testing.expectEqual(@as(usize, 2), capture.count);
    try std.testing.expectEqualStrings("next reply", runtime.messages()[2].blocks[0].text);
    for (runtime.turnStats(), [_]r.Terminal{ latest, second }) |row, t| {
        try std.testing.expectEqual(@as(?usize, 3), row.before_messages);
        try std.testing.expectEqual(@as(usize, 3), row.after_messages);
        try std.testing.expectEqual(t.status, row.status);
        try std.testing.expectEqual(t.duration_ms.?, row.duration_ms);
    }
}

test "prefix rewrite automatic and manual compaction sends canonical Anthropic tail without stale thinking" {
    const old: [15000]u8 = @splat('x');
    for ([_]bool{ false, true }) |manual| {
        var config = configuration();
        config.model.protocol = .anthropic;
        config.model.reasoning.?.format = .anthropic;
        config.model.context_tokens = windowForInputBudget(6000);
        try std.testing.expectEqual(@as(usize, 6000), c.inputBudget(config));
        var fake: PrefixFake = .{};
        var unused: Fake = .{};
        var runtime = try r.Runtime.init(a, std.testing.io, &config, .{ .context = &fake, .call_fn = PrefixFake.call }, unused.executor(), .{}, "");
        defer runtime.deinit();
        const alloc = runtime.arena.allocator();
        try runtime.history.append(alloc, try p.textMessage(alloc, .user, "old goal"));
        try runtime.history.append(alloc, try p.textMessage(alloc, .assistant, &old));
        try runtime.history.append(alloc, try p.textMessage(alloc, .user, "retained goal"));
        try runtime.history.append(alloc, try p.cloneMessage(alloc, signedTail(.anthropic)));
        try runtime.history.append(alloc, try p.cloneMessage(alloc, completed_result));
        var cancel: p.Cancellation = .{};
        if (manual) {
            const summary = try runtime.compactContext(&cancel);
            try std.testing.expectEqual(r.Status.success, summary.status);
            try std.testing.expectEqual(@as(usize, 0), fake.normal);
            try std.testing.expectEqualStrings("retained goal", runtime.messages()[1].blocks[0].text);
        }
        const result = try runtime.run("new goal", &cancel);
        try std.testing.expectEqual(r.Status.success, result.status);
        try std.testing.expectEqual(@as(usize, 1), fake.summaries);
        try std.testing.expectEqual(@as(usize, 1), fake.normal);
        try std.testing.expectEqualStrings("high", config.model.reasoning_effort.?);
        try std.testing.expectEqual(@as(?u32, 65536), config.model.output_tokens);
    }
}
test "compaction policy two automatic summaries preserve the proposal and confirmation on the outgoing wire" {
    var config = configuration();
    config.model.protocol = .anthropic;
    config.model.reasoning.?.format = .anthropic;
    config.model.context_tokens = windowForInputBudget(20000);
    var fake: RollingFake = .{};
    const executor: r.Executor = .{
        .context = &fake,
        .schemas = &.{.{ .name = "probe", .description = "Local fixture", .parameters_json = "{}" }},
        .prepare_fn = RollingFake.prepare,
        .execute_fn = RollingFake.execute,
    };
    var runtime = try r.Runtime.init(a, std.testing.io, &config, .{ .context = &fake, .call_fn = RollingFake.call }, executor, .{}, "");
    defer runtime.deinit();
    const alloc = runtime.arena.allocator();
    const native = try std.json.parseFromSliceLeaky(std.json.Value, alloc, RollingFake.native, .{});
    try runtime.history.append(alloc, try p.textMessage(alloc, .user, "Suggest a plan."));
    try runtime.history.append(alloc, .{
        .role = .assistant,
        .blocks = try anthropic.nativeBlocks(alloc, native),
        .replay = .{ .scope = .{ .connection = config.provider.base_url, .model = config.model.name, .protocol = .anthropic }, .json = RollingFake.native },
    });
    try runtime.history.append(alloc, .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "prior-probe", .text = &RollingFake.prior_result } }} });

    var capture: CommitCapture = .{};
    runtime.observer = capture.observer();
    // One run: normal -> text+tool/result -> summary -> normal -> tool/result
    // -> summary -> normal. Neither post-confirmation assistant is the proposal.
    var cancel: p.Cancellation = .{};
    const result = try runtime.run(RollingFake.confirmation, &cancel);
    try std.testing.expectEqual(r.Status.success, result.status);
    try std.testing.expectEqual(@as(u32, 2), result.usage.summary_calls);
    try std.testing.expectEqual(@as(u32, 3), result.usage.normal_calls);
    try std.testing.expectEqual(@as(u32, 2), result.tool_calls);
    try std.testing.expectEqual(@as(usize, 2), capture.count);
    try std.testing.expectEqual(c.Retention{ .cut_message_index = 5, .tail_messages = 2, .tail_groups = 1, .tail_tool_groups = 1, .protected_user_carried = true, .prior_reply_carried = true }, capture.last.?.retention);
    // The original proposal mixed text and a tool call. Even after two rewrites
    // the copied prose and protected question are not original suggestion rows.
    try std.testing.expectEqual(@as(usize, 3), runtime.suggestion_history_start);
    try std.testing.expect(runtime.suggestion_history_start > runtime.protected_index);
    try std.testing.expectEqualStrings("second-probe", runtime.messages()[runtime.suggestion_history_start].blocks[0].tool_call.id);
    const protected = runtime.messages()[runtime.protected_index];
    try std.testing.expectEqual(p.Role.user, protected.role);
    try std.testing.expectEqualStrings(RollingFake.confirmation, protected.blocks[0].text);
}

test "prefix rewrite planning borrows a retained tool result larger than the entire scratch budget" {
    const payload = try a.alloc(u8, 256 * 1024);
    defer a.free(payload);
    @memset(payload, 'x');
    const result_blocks = [_]p.Block{.{ .tool_result = .{ .call_id = "completed-id", .text = payload } }};
    var storage: [32 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    var config = configuration();
    config.model.protocol = .anthropic;
    config.model.reasoning.?.format = .anthropic;
    config.model.context_tokens = 8192;
    var fake: Fake = .{};
    var runtime = try r.Runtime.init(fixed.allocator(), std.testing.io, &config, fake.model(), fake.executor(), .{}, "");
    defer runtime.deinit();
    const source = [_]p.Message{
        .{ .role = .user, .blocks = &.{.{ .text = "old goal" }} },
        .{ .role = .user, .blocks = &.{.{ .text = "active goal" }} },
        signedTail(.anthropic),
        .{ .role = .tool, .blocks = &result_blocks },
    };
    try runtime.history.appendSlice(runtime.arena.allocator(), &source);
    const original = runtime.messages().ptr;
    var cancel: p.Cancellation = .{};
    const result = try runtime.compactContext(&cancel);
    // The retained floor is impossible. Cloning the payload before proving it
    // would instead exhaust the allocator, even without sending a summary.
    try std.testing.expectEqual(error.ContextTooLarge, result.detail.?);
    try std.testing.expectEqual(@as(usize, 0), fake.summaries + fake.normal);
    try std.testing.expectEqual(original, runtime.messages().ptr);
    try std.testing.expectEqualDeep(source[2], runtime.messages()[2]);
    try std.testing.expectEqual(payload.ptr, runtime.messages()[3].blocks[0].tool_result.text.ptr);
}

test "prefix rewrite planning preserves replay-specific boundaries and costs through allocation failures" {
    const Check = struct {
        fn run(alloc: std.mem.Allocator, source: []const p.Message, cut: usize, floor: usize) !void {
            const selection = try c.planManual(alloc, configuration(), .{}, "", &.{}, source, 2);
            try std.testing.expectEqual(cut, selection.cut);
            try std.testing.expectEqual(floor, selection.minimum_tokens.?);
            // For Responses/Chat the opaque turn includes the user and tool
            // exchange, yet it has just one safe ending in the retained tail.
            const retention = selection.retention(source);
            try std.testing.expectEqual(source.len - cut, retention.tail_messages);
            try std.testing.expectEqual(@as(usize, 1), retention.tail_groups);
            try std.testing.expectEqual(@as(usize, 1), retention.tail_tool_groups);
            try std.testing.expectEqual(cut > 2, retention.protected_user_carried);
        }
    };
    for ([_]p.Protocol{ .anthropic, .responses, .chat }) |protocol| {
        const source = [_]p.Message{
            .{ .role = .user, .blocks = &.{.{ .text = "old" }} },
            .{ .role = .assistant, .blocks = &.{.{ .text = "old answer" }} },
            .{ .role = .user, .blocks = &.{.{ .text = "active" }} },
            signedTail(protocol),
            completed_result,
        };
        var retained = source[2..5].*;
        if (protocol == .anthropic) {
            retained[1].replay = null;
            retained[1].blocks = retained[1].blocks[1..]; // only the leading reasoning is dropped
        }
        const cut: usize = if (protocol == .anthropic) 3 else 2;
        try std.testing.checkAllAllocationFailures(a, Check.run, .{ &source, cut, c.rawTokens("", &.{}, &retained) });
        try std.testing.expectEqualDeep(signedTail(protocol), source[3]);
    }
}

test "prefix rewrite commit only normalizes Anthropic including protected cloned message" {
    for ([_]p.Protocol{ .anthropic, .responses, .chat }) |protocol| {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const source = [_]p.Message{
            .{ .role = .user, .blocks = &.{.{ .text = "goal" }}, .replay = signedTail(protocol).replay },
            .{ .role = .assistant, .blocks = &.{.{ .text = "old" }} },
            signedTail(protocol),
            completed_result,
        };
        const next = try c.commit(arena.allocator(), &source, .{ .cut = 2, .protected_index = 0 }, "small summary");
        try std.testing.expect(c.hasSummaryPrefix(next.items));
        try std.testing.expectEqual(protocol != .anthropic, next.items[1].replay != null);
        try std.testing.expectEqual(protocol != .anthropic, next.items[2].replay != null);
        try std.testing.expectEqualStrings("goal", next.items[1].blocks[0].text);
        try std.testing.expectEqualStrings("completed-id", next.items[3].blocks[0].tool_result.call_id);
        try std.testing.expect(next.items[3].blocks[0].tool_result.text.ptr != source[3].blocks[0].tool_result.text.ptr);
        try std.testing.expect(source[2].replay != null);
        if (protocol != .anthropic) try std.testing.expectEqualStrings(synthetic_replay, next.items[2].replay.?.json);
    }
}
test "prefix rewrite restore owns replay losslessly regardless of summary identity or lookalike title" {
    for ([_]bool{ false, true }) |summarized| for ([_]p.Protocol{ .anthropic, .responses, .chat }) |protocol| {
        var config = configuration();
        config.model.protocol = protocol;
        config.model.reasoning.?.format = if (protocol == .anthropic) .anthropic else .standard;
        var fake: Fake = .{};
        var runtime = try r.Runtime.init(a, std.testing.io, &config, fake.model(), fake.executor(), .{}, "original");
        defer runtime.deinit();
        var state = try runtime.checkpoint();
        const source = [_]p.Message{
            .{ .role = .context, .origin = if (summarized) .summary else .ordinary, .blocks = &.{.{ .text = c.summary_marker ++ "fixture summary" }} },
            signedTail(protocol),
            completed_result,
        };
        state.messages = &source;
        try runtime.restoreCheckpoint(state);
        try std.testing.expectEqual(summarized, c.hasSummaryPrefix(runtime.messages()));
        try std.testing.expectEqualDeep(source[1], runtime.messages()[1]);
        try std.testing.expect(source[1].replay.?.json.ptr != runtime.messages()[1].replay.?.json.ptr);
        try std.testing.expectEqualStrings("completed-id", runtime.messages()[2].blocks[0].tool_result.call_id);
        try std.testing.expect(runtime.messages()[2].blocks[0].tool_result.text.ptr != source[2].blocks[0].tool_result.text.ptr);
        try std.testing.expectEqual(@as(usize, 0), fake.normal + fake.summaries);
    };
}
test "prefix rewrite normalized checkpoint clone failure is transactional" {
    try std.testing.checkAllAllocationFailures(a, normalizedRestoreAllocation, .{});
}
test "prefix rewrite restored summarized Anthropic history sends later valid signed replay without another summary" {
    const cp = @import("../core/checkpoint.zig");
    var config = configuration();
    config.model.protocol = .anthropic;
    config.model.reasoning.?.format = .anthropic;
    var fake: PrefixFake = .{ .expect_saved_signature = true };
    var unused: Fake = .{};
    var runtime = try r.Runtime.init(a, std.testing.io, &config, .{ .context = &fake, .call_fn = PrefixFake.call }, unused.executor(), .{}, "");
    defer runtime.deinit();
    var state = try runtime.checkpoint();
    state.messages = &.{
        .{ .role = .context, .origin = .summary, .blocks = &.{.{ .text = "Earlier goal (custom heading)" }} },
        .{ .role = .user, .blocks = &.{.{ .text = "retained goal" }} },
        signedTail(.anthropic),
        completed_result,
    };
    {
        const bytes = try cp.encode(a, state);
        defer a.free(bytes);
        const loaded = try cp.decode(a, bytes);
        defer loaded.deinit();
        try runtime.restoreCheckpoint(loaded.value);
    }
    var cancel: p.Cancellation = .{};
    try std.testing.expectEqual(r.Status.success, (try runtime.run("new goal", &cancel)).status);
    try std.testing.expectEqual(@as(usize, 1), fake.normal);
    try std.testing.expectEqual(@as(usize, 0), fake.summaries);
    try std.testing.expectEqualStrings(synthetic_replay, state.messages[2].replay.?.json);
}
test "compaction policy registry automatic explicit and disabled survive disk roundtrip" {
    const prefixes = [_][]const u8{
        "{\"llm\":{\"default\":\"local/m\",\"providers\":{\"local\":{\"base_url\":\"https://fixture.invalid/v1\",\"models\":{\"m\":{\"protocol\":\"chat\",\"context_tokens\":1000000}}}}},\"limits\":",
    };
    for (prefixes) |prefix| for ([_][]const u8{ "{}", "{\"compaction_enabled\":true}", "{\"compaction_enabled\":false}" }) |limits| {
        const raw = try std.mem.concat(a, u8, &.{ prefix, limits, "}" });
        defer a.free(raw);
        var parsed = try cfg.parse(a, raw);
        defer cfg.release(&parsed);
        const disabled = std.mem.indexOf(u8, limits, "false") != null;
        try std.testing.expectEqual(!disabled, parsed.value.limits.compaction_enabled);
        var cloned = try cfg.clone(a, parsed.value);
        defer cfg.release(&cloned);
        var writer: std.Io.Writer.Allocating = .init(a);
        defer writer.deinit();
        try cfg.writeDisk(cloned.value, &writer.writer);
        var again = try cfg.parse(a, writer.written());
        defer cfg.release(&again);
        try std.testing.expectEqualDeep(parsed.value.limits, again.value.limits);
    };
    // Latest-only declarations reject removed fields, including former null/valid values.
    for ([_][]const u8{ "{\"summary_tokens\":null}", "{\"summary_tokens\":2048}", "{\"max_output_tokens\":16384}" }) |limits| {
        const raw = try std.mem.concat(a, u8, &.{ prefixes[0], limits, "}" });
        defer a.free(raw);
        try std.testing.expectError(error.UnknownField, cfg.parse(a, raw));
    }
    try cfg.validate(configuration());
}
test "compaction policy summary input room is independent of output capacity" {
    var config = configuration();
    for ([_]u32{ 32768, 131072, 1000000, 16777216 }) |window| {
        config.model.context_tokens = window;
        for ([_]?u32{ null, 20, 65536 }) |capacity| {
            config.model.output_tokens = capacity;
            const room = window - cfg.Policy.safety_tokens;
            try std.testing.expectEqual(@as(usize, room - 1), c.inputBudget(config));
            try c.checkInput(config, room - 1);
            try std.testing.expectError(error.ContextTooLarge, c.checkInput(config, room));
            try std.testing.expectError(error.ContextTooLarge, c.checkInput(config, std.math.maxInt(usize)));
            try std.testing.expectEqual(capacity, config.model.output_tokens);
        }
    }
}
test "compaction policy disabled skips automatic summaries but enforces hard input budget" {
    for ([_]bool{ false, true }) |too_large| {
        var config = configuration();
        config.model.context_tokens = 8192;
        config.limits.compaction_enabled = false;
        var fake: Fake = .{};
        var runtime = try r.Runtime.init(a, std.testing.io, &config, fake.model(), fake.executor(), .{}, "");
        defer runtime.deinit();
        // Size synthetic history against actual prompt overhead, not fixed bytes.
        // Keep the real budget and both the >80% and hard-stop assertions intact.
        try seed(&runtime, "");
        const budget = c.inputBudget(config);
        const target = c.threshold(budget, if (too_large) 110 else 90);
        const overhead = runtime.estimatedTokens();
        try std.testing.expect(target > overhead);
        const old = try a.alloc(u8, (target - overhead) * 3); // ASCII: three bytes per estimated token.
        defer a.free(old);
        @memset(old, 'x');
        runtime.history.items[1] = try p.textMessage(runtime.arena.allocator(), .assistant, old);
        try std.testing.expectEqual(target, runtime.estimatedTokens());
        try std.testing.expect(runtime.estimatedTokens() > c.threshold(budget, 80));
        try std.testing.expectEqual(too_large, runtime.estimatedTokens() > budget);
        var cancel: p.Cancellation = .{};
        const result = try runtime.run("new task", &cancel);
        try std.testing.expectEqual(@as(usize, 0), fake.summaries);
        try std.testing.expectEqual(@as(usize, if (too_large) 0 else 1), fake.normal);
        if (too_large) {
            try std.testing.expectEqual(error.ContextTooLarge, result.detail.?);
            try std.testing.expectEqualStrings(old, runtime.messages()[1].blocks[0].text);
        } else try std.testing.expectEqual(r.Status.success, result.status);
    }
}
test "compaction policy disabled still allows manual summary with frozen capacity without normal request" {
    const old: [10000]u8 = @splat('x');
    for ([_]p.Protocol{ .chat, .responses, .anthropic }) |protocol| {
        var config = configuration();
        config.model.protocol = protocol;
        config.model.reasoning.?.format = if (protocol == .anthropic) .anthropic else .standard;
        config.limits.compaction_enabled = false;
        var fake: Fake = .{};
        var runtime = try r.Runtime.init(a, std.testing.io, &config, fake.model(), fake.executor(), .{}, "");
        defer runtime.deinit();
        try seed(&runtime, &old);
        var cancel: p.Cancellation = .{};
        const result = try runtime.compactContext(&cancel);
        try std.testing.expectEqual(r.Status.success, result.status);
        try std.testing.expectEqual(config.model.output_tokens, fake.capacity);
        try std.testing.expectEqual(@as(usize, 1), fake.summaries);
        try std.testing.expectEqual(@as(usize, 0), fake.normal);
        try std.testing.expectEqualStrings("recent task", runtime.messages()[1].blocks[0].text);
        try std.testing.expectEqualStrings("recent answer", runtime.messages()[2].blocks[0].text);
    }
}
test "compaction policy rejected summaries preserve canonical history and never retry or report a commit" {
    const old: [10000]u8 = @splat('x');
    for ([_]bool{ false, true }) |exhausted| {
        var config = configuration();
        config.model.output_tokens = 32;
        // Returning the original text is invalid because it does not compact,
        // not because the model capability happens to be only 32 tokens.
        var fake: Fake = .{ .exhausted = exhausted, .summary_text = if (exhausted) null else &old };
        var runtime = try r.Runtime.init(a, std.testing.io, &config, fake.model(), fake.executor(), .{}, "");
        defer runtime.deinit();
        try seed(&runtime, &old);
        const before = runtime.messages().ptr;
        var capture: CommitCapture = .{};
        runtime.observer = capture.observer();
        var cancel: p.Cancellation = .{};
        const result = try runtime.compactContext(&cancel);
        try std.testing.expectEqual(if (exhausted) error.OutputLimitReached else error.InsufficientCompaction, result.detail.?);
        try std.testing.expectEqual(@as(usize, 0), capture.count);
        try std.testing.expectEqual(@as(usize, 1), fake.summaries);
        try std.testing.expectEqual(@as(usize, 0), fake.normal);
        try std.testing.expectEqual(@as(?u32, 32), fake.capacity);
        try std.testing.expectEqual(before, runtime.messages().ptr);
        try std.testing.expectEqual(@as(usize, 4), runtime.messages().len);
        try std.testing.expectEqualStrings(&old, runtime.messages()[1].blocks[0].text);
    }
}
test "compaction policy refused or unsupported stop text accounts once without replacing history" {
    const Model = struct {
        refused: bool,
        fn call(raw: *anyopaque, alloc: std.mem.Allocator, req: p.Request, _: p.ModelSink) !p.Outcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try std.testing.expectEqual(p.Purpose.summary, req.purpose);
            return .{ .success = .{
                .message = try p.textMessage(alloc, .assistant, "Short, nonempty text."),
                .finish = .stop,
                .refused = self.refused,
                .unsupported_output = !self.refused,
                .usage = .{ .input_tokens = 100, .output_tokens = 10 },
            } };
        }
    };
    const old: [10000]u8 = @splat('x');
    for ([_]bool{ false, true }) |refused| {
        const config = configuration();
        var model: Model = .{ .refused = refused };
        var tools: Fake = .{};
        var runtime = try r.Runtime.init(a, std.testing.io, &config, .{ .context = &model, .call_fn = Model.call }, tools.executor(), .{}, "");
        defer runtime.deinit();
        try seed(&runtime, &old);
        const before = runtime.messages();
        var capture: CommitCapture = .{};
        runtime.observer = capture.observer();
        var cancel: p.Cancellation = .{};
        const result = try runtime.compactContext(&cancel);
        try std.testing.expectEqual(error.InvalidSummary, result.detail.?);
        try std.testing.expectEqual(r.Status.paused, result.status);
        try std.testing.expectEqual(@as(u32, 1), result.usage.summary_calls);
        try std.testing.expectEqual(@as(u32, 0), result.usage.normal_calls);
        try std.testing.expectEqual(@import("../core/session_usage.zig").Totals{ .input = 100, .output = 10, .total = 110 }, runtime.session_usage.snapshot(std.testing.io));
        try std.testing.expectEqual(@as(usize, 0), capture.count);
        try std.testing.expectEqual(before.ptr, runtime.messages().ptr);
        try std.testing.expectEqualDeep(before, runtime.messages());
        try std.testing.expectEqual(@as(usize, 0), runtime.suggestion_history_start);
    }
}

test "compaction policy restored suffix stays excluded after commit and staged input rollback" {
    const Host = struct {
        fn emit(_: ?*anyopaque, event: r.Event, _: *const p.Cancellation) !void {
            if (event == .compacted) return error.HostDisconnected;
        }
    };
    const old: [3600]u8 = @splat('x');
    var config = configuration();
    config.model.context_tokens = windowForInputBudget(6000);
    var fake: Fake = .{};
    var runtime = try r.Runtime.init(a, std.testing.io, &config, fake.model(), fake.executor(), .{ .emit_fn = Host.emit }, "");
    defer runtime.deinit();
    var state = try runtime.checkpoint();
    state.messages = &.{ .{ .role = .user, .blocks = &.{.{ .text = &old }} }, .{ .role = .assistant, .blocks = &.{.{ .text = "restored answer" }} } };
    try runtime.restoreCheckpoint(state);
    runtime.last_normal_estimated_tokens = runtime.estimatedTokens();
    runtime.last_normal_input_tokens = 5000;
    var cancel: p.Cancellation = .{};
    const interrupted = try runtime.run("staged question", &cancel);
    try std.testing.expectEqual(error.HostDisconnected, interrupted.detail.?);
    try std.testing.expectEqual(@as(usize, 1), fake.summaries);
    try std.testing.expectEqual(@as(usize, 0), fake.normal);
    try std.testing.expectEqual(@as(usize, 2), runtime.messages().len);
    try std.testing.expect(c.hasSummaryPrefix(runtime.messages()));
    try std.testing.expectEqualStrings("restored answer", runtime.messages()[1].blocks[0].text);
    try std.testing.expectEqual(runtime.messages().len, runtime.suggestion_history_start);
    try std.testing.expectEqual(r.Status.success, (try runtime.run("fresh question", &cancel)).status);
    try std.testing.expectEqualStrings("fresh question", runtime.messages()[runtime.suggestion_history_start].blocks[0].text);
}

test "compaction policy summary must be nonempty stop text and never executes tools or retries" {
    const old: [10000]u8 = @splat('x');
    for ([_]@FieldType(Fake, "summary_fault"){ .empty, .whitespace, .non_stop, .tool }) |fault| {
        var config = configuration();
        var fake: Fake = .{ .summary_fault = fault };
        var runtime = try r.Runtime.init(a, std.testing.io, &config, fake.model(), fake.executor(), .{}, "");
        defer runtime.deinit();
        try seed(&runtime, &old);
        const before = runtime.messages();
        var cancel: p.Cancellation = .{};
        const result = try runtime.compactContext(&cancel);
        // A summary-only failure pauses the session instead of failing it.
        try std.testing.expectEqual(r.Status.paused, result.status);
        try std.testing.expectEqual(if (fault == .empty or fault == .whitespace) error.InvalidSummary else error.SummaryRequestedTool, result.detail.?);
        try std.testing.expectEqual(@as(usize, 1), fake.summaries);
        try std.testing.expectEqual(@as(usize, 0), fake.normal);
        try std.testing.expectEqual(before.ptr, runtime.messages().ptr);
        try std.testing.expectEqualDeep(before, runtime.messages());
    }
}
test "compaction policy exhausted automatic summary pauses without followup inference" {
    const old: [10000]u8 = @splat('x');
    var config = configuration();
    config.model.context_tokens = windowForInputBudget(4095);
    try std.testing.expectEqual(@as(usize, 4095), c.inputBudget(config));
    var fake: Fake = .{ .exhausted = true };
    var runtime = try r.Runtime.init(a, std.testing.io, &config, fake.model(), fake.executor(), .{}, "");
    defer runtime.deinit();
    try seed(&runtime, &old);
    var cancel: p.Cancellation = .{};
    var goal = "new task".*;
    const result = try runtime.run(&goal, &cancel);
    @memset(&goal, 'x');
    try std.testing.expectEqual(r.Status.paused, result.status);
    try std.testing.expectEqual(error.OutputLimitReached, result.detail.?);
    try std.testing.expectEqual(p.FailureKind.output_limit, result.model_failure.?);
    try std.testing.expectEqual(@as(usize, 1), fake.summaries);
    try std.testing.expectEqual(@as(usize, 0), fake.normal);
    try std.testing.expectEqualStrings(&old, runtime.messages()[1].blocks[0].text);
    try std.testing.expectEqual(@as(usize, 5), runtime.messages().len);
    try std.testing.expectEqualStrings("new task", runtime.messages()[4].blocks[0].text);
    try std.testing.expectEqual(@as(u32, 1), result.usage.summary_calls);
    try std.testing.expectEqual(@import("../core/session_usage.zig").Totals{ .input = 100, .output = 10, .total = 110 }, runtime.session_usage.snapshot(std.testing.io));
}
