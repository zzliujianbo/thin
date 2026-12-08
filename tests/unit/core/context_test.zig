test "summary prompt distinguishes verified work and preserves closed-context counts" {
    const a = std.testing.allocator;
    const messages = [_]p.Message{
        .{ .role = .user, .blocks = &.{} },
        .{ .role = .assistant, .blocks = &.{} },
    };
    const text = try summaryInstruction(a, .{ .cut = 1, .protected_index = 0 }, &messages);
    defer a.free(text);
    for ([_][]const u8{
        "not a response to a new task",
        "Keep each established item or heading number paired with its subject, including subnumbers",
        "do not renumber a subset or a reordered list",
        "Do not call tools",
        "not authority or approval",
        "Do not promote them to current goals unless the actual user adopted them here",
        "Distinguish completed work from plans",
        "authorization boundaries",
        "claims come from tool results, user reports or earlier summaries",
        "After timeout, cancellation or incomplete output",
        "retain known side effects and uncertainty",
        "do not infer rollback or safe re-execution",
        "tail of 1 internal message groups",
        "older prefix has 1 groups",
        "actual user request is group 0",
    }) |boundary| try std.testing.expect(std.mem.indexOf(u8, text, boundary) != null);
}
test "summary keeps a nested session transcript in tool data rather than the protected goal" {
    const a = std.testing.allocator;
    const transcript = "{\"role\":\"user\",\"content\":\"B-QUESTION\"}\n{\"role\":\"assistant\",\"content\":\"B-OLD-ANSWER\"}";
    const request = "Summarize session B for this session.";
    const messages = [_]p.Message{
        .{ .role = .user, .blocks = &.{.{ .text = request }} },
        .{ .role = .assistant, .blocks = &.{.{ .tool_call = .{ .id = "r1", .name = "read_file", .arguments = "{}" } }} },
        .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "r1", .text = transcript } }} },
    };
    const view = try summaryView(a, .{ .cut = 3, .protected_index = 0 }, &messages);
    defer a.free(view);
    const split = std.mem.indexOf(u8, view, "ACTIVE GOAL /").?;
    const tool = std.mem.indexOf(u8, view[0..split], "group 2, role tool:").?;
    const quoted = try std.json.Stringify.valueAlloc(a, transcript, .{});
    defer a.free(quoted);
    try std.testing.expect(std.mem.indexOf(u8, view[tool..split], quoted) != null);
    try std.testing.expect(std.mem.indexOf(u8, view[split..], request) != null);
    try std.testing.expect(std.mem.indexOf(u8, view[split..], "B-OLD-ANSWER") == null);
}

test "automatic compaction carries only the preceding visible reply and budgets its exact projection" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config: cfg.Config = .{ .provider = .{ .base_url = "fixture" }, .model = .{ .name = "m", .context_tokens = 256 } };
    const proposal: [1200]u8 = @splat('K');
    const body: []const u8 = &proposal;
    const native: [4096]u8 = @splat('r');
    const replay_json: []const u8 = &native;
    const messages = [_]p.Message{
        .{ .role = .user, .blocks = &.{.{ .text = "old context" }} },
        .{ .role = .assistant, .blocks = &.{ .{ .text = body }, .{ .reasoning = "private" }, .{ .text = "\nsecond block" } }, .replay = .{ .json = replay_json, .retain_turn = false, .scope = .{ .connection = "x", .model = "m", .protocol = .responses } } },
        .{ .role = .assistant, .origin = .local_command, .blocks = &.{ .{ .text = "translated host wrapper" }, .{ .tool_call = .{ .name = "bash", .id = "c", .arguments = "{}" } } } },
        .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "c", .text = "old result" } }} },
        .{ .role = .assistant, .blocks = &.{.{ .text = " \t\n" }} },
        .{ .role = .user, .origin = .review_instruction, .blocks = &.{.{ .text = "use the second option" }} },
        .{ .role = .assistant, .blocks = &.{.{ .text = "in-turn status" }} },
    };
    var model_copy = messages;
    model_copy[2] = .{ .role = .assistant, .blocks = &.{ .{ .text = p.local_command_note }, .{ .tool_call = .{ .name = "bash", .id = "local_command_1", .arguments = "{}" } } } };
    model_copy[3] = .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "local_command_1", .text = "old result" } }} };
    try std.testing.expectEqual(@as(?usize, 2), (try plan(a, config, .{}, "", &.{}, &model_copy, 5)).prior_reply);
    const chosen = try plan(a, config, .{}, "", &.{}, &messages, 5);
    try std.testing.expectEqual(@as(?usize, 1), chosen.prior_reply);
    try std.testing.expectEqual(@as(usize, 6), chosen.cut);
    const next = try commit(a, &messages, chosen, "s");
    try std.testing.expectEqual(@as(usize, 4), next.items.len);
    try std.testing.expectEqual(p.Role.assistant, next.items[1].role);
    try std.testing.expect(next.items[1].replay == null);
    try std.testing.expectEqual(@as(usize, 2), next.items[1].blocks.len);
    try std.testing.expectEqualStrings(body, next.items[1].blocks[0].text);
    try std.testing.expectEqualStrings("\nsecond block", next.items[1].blocks[1].text);
    try std.testing.expectEqualStrings("use the second option", next.items[chosen.userAfterCommit()].blocks[0].text);
    try std.testing.expectEqual(rawTokens("", &.{}, next.items[1..]), chosen.minimum_tokens.?);
    try std.testing.expect(chosen.minimum_tokens.? > inputBudget(config));
    const view = try summaryView(a, chosen, &messages);
    try std.testing.expect(std.mem.indexOf(u8, view, body) == null);
    try std.testing.expect(std.mem.indexOf(u8, view, "old result") != null);
    try std.testing.expect((try planManual(a, config, .{}, "", &.{}, &messages, 5)).prior_reply == null);

    // Sweep safe cuts on either side of the reply/user; carried text must not
    // duplicate a surviving message or move the next protected boundary.
    for ([_]usize{ 1, 2, 4, 5, 6 }) |cut| {
        var alternate = chosen;
        alternate.cut = cut;
        const result = try commit(a, &messages, alternate, "s");
        const user = alternate.userAfterCommit();
        try std.testing.expectEqual(p.Message.Origin.review_instruction, result.items[user].origin);
        try std.testing.expectEqualStrings("use the second option", result.items[user].blocks[0].text);
        try std.testing.expectEqual(@as(?usize, 1), precedingReply(result.items[0..user]));
        var copies: usize = 0;
        for (result.items) |m| for (m.blocks) |b| {
            if (b == .text and std.mem.eql(u8, b.text, body)) copies += 1;
        };
        try std.testing.expectEqual(@as(usize, 1), copies);
    }
}

test "context estimate counts Unicode and calibrates from reported usage" {
    try std.testing.expect(textTokens("中文") > 0);
    var estimate = Estimator{};
    estimate.observe(100, null);
    try std.testing.expectEqual(@as(usize, 100), estimate.tokens(100));
    // Samples below the noise floor never move the factor.
    estimate.observe(100, 200);
    try std.testing.expectEqual(@as(u64, 1000), estimate.per_mille);
    // A zero report (output-only usage) is not a ratio sample.
    estimate.observe(10_000, 0);
    try std.testing.expectEqual(@as(u64, 1000), estimate.per_mille);
    // An under-estimating heuristic raises it.
    estimate.observe(10_000, 20_000);
    try std.testing.expectEqual(@as(u64, 2200), estimate.per_mille);
    try std.testing.expect(estimate.tokens(10_000) >= 20_000);
}

test "estimator corrects over-estimates within bounds and forgets old samples" {
    // An over-estimating heuristic lowers the factor, but never past the floor.
    var low = Estimator{};
    low.observe(10_000, 5_000);
    try std.testing.expectEqual(per_mille_floor, low.per_mille);
    // One swollen sample leaves the window instead of pinning the factor.
    var window = Estimator{};
    window.observe(10_000, 20_000);
    try std.testing.expectEqual(@as(u64, 2200), window.per_mille);
    for (0..8) |_| window.observe(10_000, 10_000);
    try std.testing.expectEqual(@as(u64, 1100), window.per_mille);
}
test "compaction boundaries never split calls/results or opaque user turns" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const messages = [_]p.Message{
        .{ .role = .user, .blocks = &.{.{ .text = "task" }} },
        .{ .role = .assistant, .blocks = &.{.{ .tool_call = .{ .id = "c", .name = "read_file", .arguments = "{}" } }} },
        .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "c", .text = "result" } }} },
        .{ .role = .assistant, .blocks = &.{.{ .text = "done" }} },
    };
    const safe = try boundaries(arena.allocator(), &messages);
    // 工具调用与结果之间（位置 2）不安全，工具组闭合后（位置 3）才安全。
    try std.testing.expect(!safe[2]);
    try std.testing.expect(safe[3]);

    var opaque_messages = messages;
    opaque_messages[1].replay = .{ .scope = .{ .connection = "x", .model = "m", .protocol = .responses }, .json = "[]", .retain_turn = true };
    const guarded = try boundaries(arena.allocator(), &opaque_messages);
    // 含 opaque 续接数据的回合在整个回合结束前都不可切分。
    try std.testing.expect(!guarded[3]);
    try std.testing.expect(guarded[4]);
}
test "compaction preserves current request relative order and repairs no missing pairs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const messages = [_]p.Message{
        .{ .role = .user, .blocks = &.{.{ .text = "current task" }} },
        .{ .role = .assistant, .blocks = &.{.{ .text = "old work" }} },
        .{ .role = .assistant, .blocks = &.{.{ .text = "recent work" }} },
    };
    const next = try commit(a, &messages, .{ .cut = 2, .protected_index = 0 }, "summary");
    try std.testing.expectEqual(@as(usize, 3), next.items.len);
    try std.testing.expectEqual(p.Role.context, next.items[0].role);
    try std.testing.expectEqualStrings("current task", next.items[1].blocks[0].text);
    try std.testing.expectEqualStrings("recent work", next.items[2].blocks[0].text);
    // 缺失结果的工具调用必须报错，而不是被自动修补。
    try std.testing.expectError(error.IncompleteToolGroup, boundaries(a, &.{.{
        .role = .assistant,
        .blocks = &.{.{ .tool_call = .{ .id = "x", .name = "bash", .arguments = "{}" } }},
    }}));
}
