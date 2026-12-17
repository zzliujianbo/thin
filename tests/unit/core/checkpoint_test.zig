test "checkpoint DTO excludes OAuth config and preserves frozen context" {
    var config = fixture_config;
    config.provider.codex_oauth = .{ .access_token = "access-canary-private", .refresh_token = "refresh-canary-private", .expires_at_ms = 1 };
    var state = fixture(.responses);
    state.context_tokens = config.model.context_tokens;
    const bytes = try encode(std.testing.allocator, state);
    defer std.testing.allocator.free(bytes);
    for ([_][]const u8{ "access-canary-private", "refresh-canary-private", "codex_oauth" }) |secret| try std.testing.expect(std.mem.indexOf(u8, bytes, secret) == null);
    var decoded = try decode(std.testing.allocator, bytes);
    defer decoded.deinit();
    try std.testing.expectEqual(state.context_tokens, decoded.value.context_tokens);
    try std.testing.expectEqual(state.selector.selected, decoded.value.selector.selected);
}
test "codex wire codec emits codex fields and rejects empty system" {
    const a = std.testing.allocator;
    var req = fixtureRequest(fixture(.responses), fixture_config);
    req.codec = .codex_responses;
    const wire = try validateRequestHistoryWire(a, req);
    defer a.free(wire);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, wire, .{ .allocate = .alloc_always });
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expectEqualStrings("low", object.get("text").?.object.get("verbosity").?.string);
    try std.testing.expectEqualStrings("auto", object.get("tool_choice").?.string);
    try std.testing.expect(object.get("parallel_tool_calls").?.bool);
    req.system = "   ";
    try std.testing.expectError(error.EmptyInstructions, validateRequestHistoryWire(a, req));
}
test "tool schema wire objects and errors match direct and checkpoint encoders" {
    const a = std.testing.allocator;
    const schema = "{\"properties\":{\"key\":{\"enum\":[\"a\",null,3]}}}";
    inline for ([_]p.WireCodec{ .chat, .responses, .codex_responses, .anthropic }) |codec| {
        const direct = switch (codec) {
            .chat => chat.encode,
            .responses => responses.encode,
            .codex_responses => codex.encode,
            .anthropic => anthropic.encode,
        };
        // Codex replay uses the public Responses scope, including opaque native items.
        var req = fixtureRequest(fixture(if (codec == .chat) .chat else .responses), fixture_config);
        req.codec = codec;
        if (codec == .anthropic) {
            req.scope.protocol = .anthropic;
            req.messages = req.messages[0..2];
        }
        var tools = [_]p.ToolSchema{
            .{ .name = "one", .description = "first", .parameters_json = "{}" },
            .{ .name = "two", .description = "second", .parameters_json = schema },
        };
        req.tools = &tools;
        inline for (.{ direct, validateRequestHistoryWire }) |entry| {
            const wire = try entry(a, req);
            defer a.free(wire);
            var parsed = try std.json.parseFromSlice(j.Value, a, wire, .{});
            defer parsed.deinit();
            const list = parsed.value.object.get("tools").?.array.items;
            try std.testing.expectEqual(@as(usize, 2), list.len);
            const tool = if (codec == .chat) list[1].object.get("function").? else list[1];
            const parameters = tool.object.get(if (codec == .anthropic) "input_schema" else "parameters").?;
            const json = try j.encode(a, parameters);
            defer a.free(json);
            try std.testing.expectEqualStrings(schema, json);
            if (codec == .codex_responses) try std.testing.expect(std.mem.indexOf(u8, wire, "future_opaque") != null);
            for ([_][]const u8{ "{", "{\"a\":1,}", "{\"a\":1,\"a\":2}", "{} {}", "[]", "null", "42", "\"text\"" }) |bad| {
                tools[1].parameters_json = bad;
                try std.testing.expectError(error.InvalidToolArguments, entry(a, req));
            }
            tools[1].parameters_json = schema;
            tools[1].name = "one";
            try std.testing.expectError(error.DuplicateToolName, entry(a, req));
            tools[1].name = "";
            try std.testing.expectError(error.InvalidToolName, entry(a, req));
            tools[1].name = "two";
        }
    }
}

test "tool schema object parser preserves allocation failure" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, common.parseToolObject(failing.allocator(), "{\"a\":1}"));
}

test "checkpoint reads retired v2 budget fields without re-emitting them" {
    const a = std.testing.allocator;
    const bytes = try encode(a, fixture(.chat));
    defer a.free(bytes);
    const v2 = try fixtureV2(a, fixture(.chat));
    defer a.free(v2);
    const old = try std.mem.replaceOwned(u8, a, v2, "\"version\":2,", "\"version\":2,\"max_input_tokens\":123,\"input_margin_tokens\":5000,");
    defer a.free(old);
    const parsed = try decode(a, old);
    defer parsed.deinit();
    const encoded = try encode(a, parsed.value);
    defer a.free(encoded);
    try std.testing.expectEqualStrings(bytes, encoded);
    const bad = try std.mem.replaceOwned(u8, a, old, "\"input_margin_tokens\":5000", "\"input_margin_tokens\":\"bad\"");
    defer a.free(bad);
    try std.testing.expectError(error.InvalidType, decode(a, bad));
}
test "checkpoint discards legacy price snapshots and preserves all current state" {
    const a = std.testing.allocator;
    var state = fixture(.chat);
    state.output_tokens = 8192;
    state.output_budget_frozen = true;
    const current = try encode(a, state);
    defer a.free(current);
    const v2 = try fixtureV2(a, state);
    defer a.free(v2);
    for ([_][]const u8{
        "\"input_budget_frozen\":true,\"input_price_threshold\":100000,\"input_price_flat_limit\":null,\"low_price_input\":true",
        "\"input_budget_frozen\":false,\"input_price_threshold\":null,\"input_price_flat_limit\":4294967295,\"low_price_input\":false",
    }) |fields| {
        const old = try std.mem.concat(a, u8, &.{ "{", fields, ",", v2[1..] });
        defer a.free(old);
        const migrated = try decode(a, old);
        defer migrated.deinit();
        try std.testing.expectEqualDeep(state, migrated.value);
        const saved = try encode(a, migrated.value);
        defer a.free(saved);
        try std.testing.expectEqualStrings(current, saved);
    }
}
test "checkpoint legacy price exceptions reject malformed values and unknown neighbors" {
    const a = std.testing.allocator;
    const current = try fixtureV2(a, fixture(.chat));
    defer a.free(current);
    for ([_][]const u8{
        "\"input_budget_frozen\":0",        "\"low_price_input\":null",
        "\"input_price_threshold\":\"12\"", "\"input_price_flat_limit\":4294967296",
    }) |field| {
        const bad = try std.mem.concat(a, u8, &.{ "{", field, ",", current[1..] });
        defer a.free(bad);
        try std.testing.expectError(error.InvalidType, decode(a, bad));
    }
    const unknown = try std.mem.concat(a, u8, &.{ "{\"low_price_input\":true,\"input_price_limit\":12,", current[1..] });
    defer a.free(unknown);
    try std.testing.expectError(error.UnknownField, decode(a, unknown));
}
test "checkpoint lifetime usage round trips and marks old archives unknown without reconstructing totals" {
    const Totals = @import("session_usage.zig").Totals;
    const a = std.testing.allocator;
    var state = fixture(.chat);
    state.last_context_tokens = 9999;
    const base = try fixtureV2(a, state);
    defer a.free(base);
    const old = try std.mem.replaceOwned(u8, a, base, ",\"usage_totals\":null", "");
    defer a.free(old);
    try std.testing.expect(old.len < base.len);
    const legacy = try decode(a, old);
    defer legacy.deinit();
    try std.testing.expectEqual(Totals{ .incomplete = true }, legacy.value.sessionUsage());
    state.usage_totals = .{ .input = 22, .output = 4, .total = 26 };
    const bytes = try encode(a, state);
    defer a.free(bytes);
    const parsed = try decode(a, bytes);
    defer parsed.deinit();
    try std.testing.expectEqual(state.usage_totals.?, parsed.value.sessionUsage());
}

test "checkpoint v2 ambiguous command stays ordinary and v3 owns explicit origins" {
    const a = std.testing.allocator;
    var state = fixture(.chat);
    state.messages = &.{
        .{ .role = .context, .origin = .summary, .blocks = &.{.{ .text = context.summary_marker ++ "old goal" }} },
        .{ .role = .user, .blocks = &.{.{ .text = "!pwd" }} },
        .{ .role = .assistant, .origin = .local_command, .blocks = &.{ .{ .text = p.local_command_note }, .{ .tool_call = .{ .id = "local_command_9", .name = "bash", .arguments = "{\"command\":\"pwd\"}" } } } },
        .{ .role = .tool, .origin = .local_command, .blocks = &.{.{ .tool_result = .{ .call_id = "local_command_9", .text = "private result" } }} },
    };
    for ([_]bool{ true, false }) |legacy| {
        const parsed = blk: {
            const bytes = if (legacy) try fixtureV2(a, state) else try encode(a, state);
            defer a.free(bytes);
            break :blk try decode(a, bytes);
        };
        defer parsed.deinit();
        const m = parsed.value.messages;
        try std.testing.expectEqual(current_version, parsed.value.version);
        try std.testing.expect(context.hasSummaryPrefix(m));
        const expected: p.Message.Origin = if (legacy) .ordinary else .local_command;
        try std.testing.expectEqual(expected, m[2].origin);
        try std.testing.expectEqual(expected, m[3].origin);
        for (state.messages, m) |src, dest| try std.testing.expectEqualDeep(src.blocks, dest.blocks);
        try std.testing.expectEqual(@as(usize, if (legacy) 2 else 1), m[2].displayBlocks().len);
    }
    const bytes = try encode(a, state);
    defer a.free(bytes);
    const mixed = try std.mem.replaceOwned(u8, a, bytes, "\"version\":3", "\"version\":2");
    defer a.free(mixed);
    try std.testing.expectError(error.UnknownField, decode(a, mixed));
    const invalid = try std.mem.replaceOwned(u8, a, bytes, "\"origin\":\"ordinary\"", "\"origin\":\"local_command\"");
    defer a.free(invalid);
    try std.testing.expectError(error.InvalidHistory, decode(a, invalid));
}

test "checkpoint v2 migration owns message strings and releases partial decode on allocation failure" {
    const Check = struct {
        fn run(alloc: Allocator, bytes: []const u8) !void {
            const parsed = try decode(alloc, bytes);
            defer parsed.deinit();
            try std.testing.expectEqualDeep(fixture(.responses), parsed.value);
        }
    };
    const a = std.testing.allocator;
    const bytes = try fixtureV2(a, fixture(.responses));
    defer a.free(bytes);
    const old = try std.mem.replaceOwned(u8, a, bytes, ",\"usage_totals\":null", "");
    defer a.free(old);
    var backing = std.testing.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(backing.allocator(), Check.run, .{old});
    try std.testing.expectEqual(backing.allocated_bytes, backing.freed_bytes);
}

test "checkpoint lifetime usage saturates overflow without wrapping or erasing known components" {
    const Totals = @import("session_usage.zig").Totals;
    var totals: Totals = .{};
    totals.record(.{ .input_tokens = std.math.maxInt(u64), .output_tokens = 1 });
    totals.record(.{ .output_tokens = 2, .total_tokens = 3 });
    try std.testing.expectEqual(Totals{ .input = std.math.maxInt(u64), .output = 3, .total = std.math.maxInt(u64), .incomplete = true }, totals);
}

test "checkpoint keeps display-only tool counters and reads old files without them" {
    const a = std.testing.allocator;
    var state = fixture(.chat);
    const stats = [_]ToolStat{.{ .call_id = "c1", .modified = 2, .added = 12, .removed = 3 }};
    state.tool_stats = &stats;
    const bytes = try encode(a, state);
    defer a.free(bytes);
    var decoded = try decode(a, bytes);
    defer decoded.deinit();
    try std.testing.expectEqual(@as(usize, 1), decoded.value.tool_stats.?.len);
    try std.testing.expectEqualStrings("c1", decoded.value.tool_stats.?[0].call_id);
    try std.testing.expectEqual(@as(u64, 2), decoded.value.tool_stats.?[0].modified);
    try std.testing.expectEqual(@as(u64, 12), decoded.value.tool_stats.?[0].added);
    try std.testing.expectEqual(@as(u64, 3), decoded.value.tool_stats.?[0].removed);
    // The counters are display metadata, never request history.
    try validateRequestHistory(a, fixtureRequest(decoded.value, fixture_config));
    // Older checkpoints never carried the key; they must still resume.
    const base = try fixtureV2(a, fixture(.chat));
    defer a.free(base);
    const old = try std.mem.replaceOwned(u8, a, base, ",\"tool_stats\":null", "");
    defer a.free(old);
    try std.testing.expect(old.len < base.len);
    var legacy = try decode(a, old);
    defer legacy.deinit();
    try std.testing.expect(legacy.value.tool_stats == null);
    // A malformed counter row fails closed.
    const bad = try std.mem.replaceOwned(u8, a, bytes, "\"call_id\":\"c1\"", "\"call_id\":\"\"");
    defer a.free(bad);
    try std.testing.expectError(error.InvalidHistory, decode(a, bad));
}
test "batch parent duration versions only timed archives and never enters provider wire" {
    const a = std.testing.allocator;
    const text = "{\"commands\":[{\"index\":1,\"command\":\"true\",\"duration_ms\":17}]}";
    var result: [1]p.Block = .{.{ .tool_result = .{ .call_id = "batch", .text = text } }};
    var state = fixture(.chat);
    state.messages = &.{
        .{ .role = .user, .blocks = &.{.{ .text = "run" }} },
        .{ .role = .assistant, .blocks = &.{.{ .tool_call = .{ .id = "batch", .name = "bash", .arguments = "{\"commands\":[{\"command\":\"true\"}]}" } }} },
        .{ .role = .tool, .blocks = &result },
    };
    const old = try encode(a, state);
    defer a.free(old);
    try std.testing.expect(std.mem.find(u8, old, "\"version\":3,") != null and std.mem.find(u8, old, "batch_duration_ms") == null);
    const untimed = try decode(a, old);
    defer untimed.deinit();
    try std.testing.expect(untimed.value.messages[2].blocks[0].tool_result.batch_duration_ms == null);
    for ([_]u64{ 0, 987654321 }) |ms| {
        result[0].tool_result.batch_duration_ms = ms;
        const bytes = try encode(a, state);
        defer a.free(bytes);
        try std.testing.expect(std.mem.find(u8, bytes, "\"version\":4,") != null);
        const timed = try decode(a, bytes);
        defer timed.deinit();
        try std.testing.expectEqual(@as(?u64, ms), timed.value.messages[2].blocks[0].tool_result.batch_duration_ms);
        const disguised = try std.mem.replaceOwned(u8, a, bytes, "\"version\":4,", "\"version\":3,");
        defer a.free(disguised);
        try std.testing.expectError(error.UnknownField, decode(a, disguised));
        const numeric = try std.fmt.allocPrint(a, "\"batch_duration_ms\":{d}", .{ms});
        defer a.free(numeric);
        const malformed = try std.mem.replaceOwned(u8, a, bytes, numeric, "\"batch_duration_ms\":\"0\"");
        defer a.free(malformed);
        try std.testing.expectError(error.InvalidType, decode(a, malformed));

        result[0].tool_result.progress = .{ .chinese = true, .reads = 4, .failed = 1 };
        const with_progress = try encode(a, state);
        defer a.free(with_progress);
        result[0].tool_result.progress = null;
        const restored = try decode(a, with_progress);
        defer restored.deinit();
        try std.testing.expect(restored.value.messages[2].blocks[0].tool_result.progress.?.chinese);
        const downgraded = try std.mem.replaceOwned(u8, a, with_progress, "\"version\":7,", "\"version\":6,");
        defer a.free(downgraded);
        try std.testing.expectError(error.UnknownField, decode(a, downgraded));

        inline for ([_]p.WireCodec{ .chat, .responses, .codex_responses, .anthropic }) |codec| {
            var req = fixtureRequest(restored.value, fixture_config);
            req.codec = codec;
            req.scope.protocol = switch (codec) {
                .chat => .chat,
                .anthropic => .anthropic,
                .responses, .codex_responses => .responses,
            };
            const wire = try validateRequestHistoryWire(a, req);
            defer a.free(wire);
            req.messages = untimed.value.messages;
            const expected = try validateRequestHistoryWire(a, req);
            defer a.free(expected);
            try std.testing.expectEqualStrings(expected, wire);
            try std.testing.expect(std.mem.find(u8, wire, "duration_ms") != null and std.mem.find(u8, wire, "batch_duration_ms") == null);
        }
        const plan: context.Plan = .{ .cut = 3, .protected_index = 0 };
        const quoted = try context.summaryView(a, plan, restored.value.messages);
        defer a.free(quoted);
        const baseline = try context.summaryView(a, plan, untimed.value.messages);
        defer a.free(baseline);
        try std.testing.expectEqualStrings(baseline, quoted);
        try std.testing.expect(std.mem.find(u8, quoted, "duration_ms") != null);
    }
}

test "review instructions require v5, survive restore and add no provider fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "full internal review instruction";
    const user: p.Message = .{ .role = .user, .blocks = &.{.{ .text = text }} };
    var messages = [_]p.Message{ user, .{ .role = .assistant, .blocks = &.{.{ .text = "done" }} }, user };
    var state = fixture(.chat);
    state.messages = &messages;
    const v3 = try encode(a, state);
    for ([_][]const u8{ try fixtureV2(a, state), v3 }) |old| {
        const legacy = try decode(a, old);
        defer legacy.deinit();
        try std.testing.expectEqual(p.Message.Origin.ordinary, legacy.value.messages[0].origin);
    }
    const forged = try std.mem.replaceOwned(u8, a, v3, "\"origin\":\"ordinary\"", "\"origin\":\"review_instruction\"");
    try std.testing.expectError(error.InvalidType, decode(a, forged));
    try std.testing.expectError(error.InvalidType, decode(a, try std.mem.replaceOwned(u8, a, forged, "\"version\":3,", "\"version\":4,")));

    messages[0].origin = .review_instruction;
    messages[2].origin = .review_instruction;
    const bytes = try encode(a, state); // no turn_stats to force v5
    try std.testing.expect(std.mem.find(u8, bytes, "\"version\":5,") != null);
    const restored = try decode(a, bytes);
    defer restored.deinit();
    try std.testing.expectEqualDeep(state, restored.value);
    for ([_]p.Role{ .assistant, .tool, .context }) |role| {
        messages[0].role = role;
        try std.testing.expectError(error.InvalidHistory, validateStructure(a, state));
    }
    messages[0] = user;
    messages[2] = user;
    for ([_]p.WireCodec{ .chat, .responses, .codex_responses, .anthropic }) |codec| {
        var req = fixtureRequest(restored.value, fixture_config);
        req.codec = codec;
        req.scope.protocol = switch (codec) {
            .chat => .chat,
            .responses, .codex_responses => .responses,
            .anthropic => .anthropic,
        };
        const wire = try validateRequestHistoryWire(a, req);
        req.messages = state.messages;
        try std.testing.expectEqualStrings(try validateRequestHistoryWire(a, req), wire);
        try std.testing.expect(std.mem.find(u8, wire, text) != null);
    }
    // Exercise both a quoted older review and the protected active instruction.
    const plan: context.Plan = .{ .cut = 2, .protected_index = 2 };
    try std.testing.expectEqualStrings(try context.summaryView(a, plan, state.messages), try context.summaryView(a, plan, restored.value.messages));
}

test "checkpoint versions 2 through 4 omit and reject turn rows" {
    const a = std.testing.allocator;
    var state = fixture(.chat);
    var blocks = [_]p.Block{.{ .tool_result = .{ .call_id = "b", .text = "ok" } }};
    state.messages = &.{.{ .role = .tool, .blocks = &blocks }};
    for ([_]u32{ 2, 3, 4 }) |version| {
        if (version == 4) blocks[0].tool_result.batch_duration_ms = 0;
        const bytes = if (version == 2) try fixtureV2(a, state) else try encode(a, state);
        defer a.free(bytes);
        const tree = try strictJson(a, bytes);
        defer tree.deinit();
        try std.testing.expectEqual(version, try std.fmt.parseInt(u32, tree.value.object.get("version").?.number_string, 10));
        try std.testing.expect(!tree.value.object.contains("turn_stats"));
        const restored = try decode(a, bytes);
        defer restored.deinit();
        try std.testing.expectEqual(@as(usize, 0), restored.value.turn_stats.len);
        const injected = try std.mem.concat(a, u8, &.{ "{\"turn_stats\":[],", bytes[1..] });
        defer a.free(injected);
        try std.testing.expectError(error.UnknownField, decode(a, injected));
    }
    // Adding turn rows wins over v4 without discarding its measured zero.
    state.turn_stats = &.{.{ .after_messages = 1, .status = .success, .tool_calls = 1, .files_edited = 0, .duration_ms = 0 }};
    const mixed = try encode(a, state);
    defer a.free(mixed);
    try std.testing.expect(std.mem.find(u8, mixed, "\"version\":5,") != null);
    const decoded = try decode(a, mixed);
    defer decoded.deinit();
    try std.testing.expectEqualDeep(state, decoded.value);
}

test "checkpoint v5 keeps repeated boundaries and measured zero outside message projections" {
    const a = std.testing.allocator;
    var state = fixture(.chat);
    const stats = [_]TurnStat{
        .{ .after_messages = 0, .status = .paused, .tool_calls = 0, .files_edited = 0, .duration_ms = 0 },
        .{ .after_messages = 0, .status = .failed, .tool_calls = 1, .files_edited = null, .duration_ms = 13 },
        .{ .after_messages = 1, .status = .canceled, .tool_calls = 2, .files_edited = 1, .duration_ms = 27 },
        .{ .after_messages = state.messages.len, .status = .success, .tool_calls = std.math.maxInt(u32), .files_edited = std.math.maxInt(u32), .duration_ms = std.math.maxInt(u64) },
    };
    state.turn_stats = &stats;
    const bytes = try encode(a, state);
    defer a.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "\"version\":5,") != null);
    const restored = try decode(a, bytes);
    defer restored.deinit();
    try std.testing.expectEqualDeep(state, restored.value);

    state.turn_stats = &.{};
    const wire = try validateRequestHistoryWire(a, fixtureRequest(restored.value, fixture_config));
    defer a.free(wire);
    const baseline = try validateRequestHistoryWire(a, fixtureRequest(state, fixture_config));
    defer a.free(baseline);
    try std.testing.expectEqualStrings(baseline, wire);
    const plan: context.Plan = .{ .cut = state.messages.len, .protected_index = 0 };
    const quoted = try context.summaryView(a, plan, restored.value.messages);
    defer a.free(quoted);
    const plain = try context.summaryView(a, plan, state.messages);
    defer a.free(plain);
    try std.testing.expectEqualStrings(plain, quoted);
}

test "checkpoint v6 saves a suggestion outside request history only when present" {
    const a = std.testing.allocator;
    var state = fixture(.chat);
    const prior = try encode(a, state);
    defer a.free(prior);
    try std.testing.expect(std.mem.find(u8, prior, "next_suggestion") == null);
    const injected = try std.mem.concat(a, u8, &.{ "{\"next_suggestion\":\"wrong version\",", prior[1..] });
    defer a.free(injected);
    try std.testing.expectError(error.UnknownField, decode(a, injected));
    state.next_suggestion = "检查下一步 \"ready\" 的状态";
    const bytes = try encode(a, state);
    defer a.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "\"version\":6,") != null);
    const restored = try decode(a, bytes);
    defer restored.deinit();
    try std.testing.expectEqualDeep(state, restored.value);
    const wire = try validateRequestHistoryWire(a, fixtureRequest(restored.value, fixture_config));
    defer a.free(wire);
    state.next_suggestion = null;
    const baseline = try validateRequestHistoryWire(a, fixtureRequest(state, fixture_config));
    defer a.free(baseline);
    try std.testing.expectEqualStrings(baseline, wire);
    const cleared = try encode(a, state);
    defer a.free(cleared);
    try std.testing.expectEqualStrings(prior, cleared);
}

test "checkpoint v5 requires typed complete turn rows and valid message positions" {
    const a = std.testing.allocator;
    var state = fixture(.chat);
    const base = try encode(a, state);
    defer a.free(base);
    const v5 = try std.mem.replaceOwned(u8, a, base, "\"version\":3,", "\"version\":5,");
    defer a.free(v5);
    try std.testing.expectError(error.MissingField, decode(a, v5));
    const row = "{\"after_messages\":0,\"status\":\"success\",\"tool_calls\":0,\"files_edited\":0,\"duration_ms\":0}";
    const valid = try std.mem.concat(a, u8, &.{ "{\"turn_stats\":[" ++ row ++ "],", v5[1..] });
    defer a.free(valid);
    const end_only = try decode(a, valid);
    defer end_only.deinit();
    try std.testing.expect(end_only.value.turn_stats[0].before_messages == null);
    for ([_][2][]const u8{
        .{ "\"after_messages\":0", "\"before_messages\":1,\"after_messages\":0" },
        .{ "\"after_messages\":0", "\"before_messages\":\"0\",\"after_messages\":0" },
        .{ "[" ++ row ++ "]", "null" },
        .{ row, "[]" },
        .{ "\"after_messages\":0,", "" },
        .{ "\"status\":\"success\",", "" },
        .{ "\"tool_calls\":0,", "" },
        .{ "\"files_edited\":0,", "" },
        .{ ",\"duration_ms\":0", "" },
        .{ "\"after_messages\":0", "\"after_messages\":-1" },
        .{ "\"success\"", "0" },
        .{ "\"success\"", "\"0\"" },
        .{ "\"success\"", "\"unknown\"" },
        .{ "\"tool_calls\":0", "\"tool_calls\":\"0\"" },
        .{ "\"files_edited\":0", "\"files_edited\":4294967296" },
        .{ "\"duration_ms\":0", "\"duration_ms\":1.0" },
        .{ "\"duration_ms\":0", "\"duration_ms\":0,\"extra\":true" },
        .{ "\"duration_ms\":0", "\"duration_ms\":0,\"duration_ms\":0" },
    }) |change| {
        const bad = try std.mem.replaceOwned(u8, a, valid, change[0], change[1]);
        defer a.free(bad);
        try badDecode(bad);
    }
    const zero: TurnStat = .{ .after_messages = 0, .status = .success, .tool_calls = 0, .files_edited = 0, .duration_ms = 0 };
    var stats = [_]TurnStat{ zero, zero };
    state.turn_stats = &stats;
    stats[0].after_messages = 1;
    stats[1].after_messages = 1;
    stats[1].before_messages = 0;
    try std.testing.expectError(error.InvalidHistory, encode(a, state)); // Overlapping ranges.
    stats[1].before_messages = null;
    for ([_][2]usize{ .{ 1, 0 }, .{ 0, state.messages.len + 1 } }) |positions| {
        for (&stats, positions) |*stat, at| stat.after_messages = at;
        try std.testing.expectError(error.InvalidHistory, encode(a, state));
        const rows = try std.json.Stringify.valueAlloc(a, &stats, .{});
        defer a.free(rows);
        const bad = try std.mem.concat(a, u8, &.{ "{\"turn_stats\":", rows, ",", v5[1..] });
        defer a.free(bad);
        try std.testing.expectError(error.InvalidHistory, decode(a, bad));
    }
}

test "checkpoint preserves typed denial and canonical rationale" {
    const a = std.testing.allocator;
    var state = fixture(.chat);
    state.messages = &.{.{ .role = .tool, .blocks = &.{.{ .tool_result = .{
        .call_id = "c1",
        .text = "private rationale",
        .is_error = true,
        .denied = true,
    } }} }};
    const bytes = try encode(a, state);
    defer a.free(bytes);
    var parsed = try decode(a, bytes);
    defer parsed.deinit();
    try std.testing.expectEqualDeep(state.messages, parsed.value.messages);
}
test "legacy results without denial provenance still load as unclassified" {
    const a = std.testing.allocator;
    const original = fixture(.chat);
    const bytes = try fixtureV2(a, original);
    defer a.free(bytes);
    const legacy = try std.mem.replaceOwned(u8, a, bytes, ",\"denied\":false", "");
    defer a.free(legacy);
    try std.testing.expect(legacy.len < bytes.len);
    var parsed = try decode(a, legacy);
    defer parsed.deinit();
    try std.testing.expectEqualDeep(original, parsed.value);
}
test "checkpoint resumes files saved before estimator calibration" {
    const a = std.testing.allocator;
    const bytes = try fixtureV2(a, fixture(.chat));
    defer a.free(bytes);
    // The exact old DTO: only `per_mille` in the estimator.
    const legacy = try std.mem.replaceOwned(u8, a, bytes, ",\"recent\":[0,0,0,0,0,0,0,0],\"recent_count\":0,\"recent_next\":0", "");
    defer a.free(legacy);
    try std.testing.expect(legacy.len < bytes.len);
    var decoded = try decode(a, legacy);
    defer decoded.deinit();
    try std.testing.expectEqual(@as(u64, 1234), decoded.value.estimator.per_mille);
    try std.testing.expectEqual(@as(u8, 0), decoded.value.estimator.recent_count);
    try std.testing.expectEqual(@as(u8, 0), decoded.value.estimator.recent_next);
    for (decoded.value.estimator.recent) |value| try std.testing.expectEqual(@as(u32, 0), value);
}
test "checkpoint preserves more than 1024 canonical messages" {
    const a = std.testing.allocator;
    const messages = try a.alloc(p.Message, 1026);
    defer a.free(messages);
    for (messages, 0..) |*message, i| {
        message.* = .{ .role = if (i % 2 == 0) .user else .assistant, .blocks = &.{.{ .text = "finite message" }} };
    }
    var state = fixture(.chat);
    state.messages = messages;
    const bytes = try encode(a, state);
    defer a.free(bytes);
    const parsed = try decode(a, bytes);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1026), parsed.value.messages.len);
    try std.testing.expectEqualDeep(state.messages, parsed.value.messages);
    try validateRequestHistory(a, fixtureRequest(parsed.value, fixture_config));
}
test "checkpoint tagged union exact Chat and Responses roundtrip and opaque replay" {
    inline for (.{ p.Protocol.chat, p.Protocol.responses }) |proto| {
        const original = fixture(proto);
        const bytes = try encode(std.testing.allocator, original);
        defer std.testing.allocator.free(bytes);
        try std.testing.expect(std.mem.indexOf(u8, bytes, "\"tool_call\":{") != null);
        try std.testing.expect(std.mem.indexOf(u8, bytes, "\"tool_result\":{") != null);
        const parsed = try decode(std.testing.allocator, bytes);
        defer parsed.deinit();
        try std.testing.expectEqualDeep(original, parsed.value);
        const again = try encode(std.testing.allocator, parsed.value);
        defer std.testing.allocator.free(again);
        try std.testing.expectEqualStrings(bytes, again);
        try validateRequestHistory(std.testing.allocator, fixtureRequest(parsed.value, fixture_config));
    }
}
test "Anthropic checkpoint exact native canonical pairing and signed opaque roundtrip" {
    const a = std.testing.allocator;
    var state = fixture(.chat);
    var config = fixture_config;
    config.model.protocol = .anthropic;
    state.selector.configured = .anthropic;
    state.selector.selected = .anthropic;
    var messages = state.messages[0..4].*;
    state.messages = &messages;
    var blocks = messages[2].blocks[0..3].*;
    messages[2].blocks = &blocks;
    messages[2].replay.?.scope.protocol = .anthropic;
    messages[2].replay.?.json = "{\"role\":\"assistant\",\"content\":[{\"type\":\"thinking\",\"thinking\":\"plan\",\"signature\":\"signature\"},{\"type\":\"redacted_thinking\",\"data\":\"opaque\"},{\"type\":\"text\",\"text\":\"answer\"},{\"type\":\"tool_use\",\"id\":\"c1\",\"name\":\"lookup\",\"input\":{}}]}";
    try validateRequestHistory(a, fixtureRequest(state, config));
    // The signed message follows a summary and belongs to that prefix. Both
    // nested DTO versions must own the entire replay after input release.
    for ([_]bool{ false, true }) |legacy| {
        const parsed = blk: {
            const bytes = if (legacy) try fixtureV2(a, state) else try encode(a, state);
            defer a.free(bytes);
            break :blk try decode(a, bytes);
        };
        defer parsed.deinit();
        try validateRequestHistory(a, fixtureRequest(parsed.value, config));
        try std.testing.expectEqualDeep(state, parsed.value);
    }
    blocks[1] = .{ .text = "changed" };
    try std.testing.expectError(error.NativeMismatch, validateRequestHistory(a, fixtureRequest(state, config)));
    blocks[1] = .{ .text = "answer" };
    blocks[2].tool_call.item_id = "foreign-item";
    try std.testing.expectError(error.InvalidHistory, validateRequestHistory(a, fixtureRequest(state, config)));
    blocks[2].tool_call.item_id = null;
    messages[2].replay.?.retain_turn = false;
    try std.testing.expectError(error.NativeMismatch, validateRequestHistory(a, fixtureRequest(state, config)));
    messages[2].replay.?.retain_turn = true;
    messages[2].replay.?.scope.protocol = .chat;
    try std.testing.expectError(error.ReplayScopeMismatch, validateRequestHistory(a, fixtureRequest(state, config)));
}
test "checkpoint requires every emitted field recursively including nullable defaults" {
    const a = std.testing.allocator;
    const bytes = try encode(a, fixture(.chat));
    defer a.free(bytes);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tree = try strictJson(arena.allocator(), bytes);
    defer tree.deinit();
    try assertRequiredFields(State, arena.allocator(), tree.value);
    // Each removal starts with the current encoder's complete valid DTO.
    const removals = [_][]const u8{
        "\"version\":3,",           "\"context_tokens\":null,", "\"context_official\":false,",
        ",\"origin\":\"ordinary\"", ",\"denied\":false",        ",\"initial_attempted\":true",
        "\"per_mille\":1234,",      ",\"replay\":null",         ",\"item_id\":null",
        "\"canceled\":true,",       ",\"retain_turn\":true",
    };
    for (removals) |field| {
        const missing = try std.mem.replaceOwned(u8, a, bytes, field, "");
        defer a.free(missing);
        try std.testing.expect(missing.len < bytes.len);
        try std.testing.expectError(error.MissingField, decode(a, missing));
    }
    const parsed = try decode(a, bytes);
    defer parsed.deinit();
    try validateStructure(a, parsed.value);
    try validateRequestHistory(a, fixtureRequest(parsed.value, fixture_config));
}
test "checkpoint display accepts representable stale budgets and provenance but not wrong types" {
    const a = std.testing.allocator;
    var state = fixture(.chat);
    for ([_]u32{ 0, 16 * 1024 * 1024 + 1, std.math.maxInt(u32) }) |tokens| {
        state.context_tokens = tokens;
        state.output_tokens = tokens;
        const bytes = try encode(a, state);
        defer a.free(bytes);
        const parsed = try decode(a, bytes);
        defer parsed.deinit();
        try std.testing.expectEqualDeep(state, parsed.value);
    }
    state.context_tokens = null;
    state.context_official = true;
    const bytes = try encode(a, state);
    defer a.free(bytes);
    const parsed = try decode(a, bytes);
    defer parsed.deinit();
    for ([_][]const u8{ "\"context_tokens\":\"32768\"", "\"context_tokens\":1.0", "\"context_tokens\":-1", "\"context_tokens\":4294967296" }) |replacement| {
        const bad = try std.mem.replaceOwned(u8, a, bytes, "\"context_tokens\":null", replacement);
        defer a.free(bad);
        try badDecode(bad);
    }
}
test "checkpoint exact capacity provenance roundtrip and config match preserve validation" {
    const a = std.testing.allocator;
    inline for (.{ p.Protocol.chat, p.Protocol.responses }) |proto| {
        for ([_]u32{ 1, 65536, 16 * 1024 * 1024 }) |tokens| {
            for ([_]bool{ false, true }) |official| {
                var state = fixture(proto);
                state.context_tokens = tokens;
                state.context_official = official;
                const bytes = try encode(a, state);
                defer a.free(bytes);
                const parsed = try decode(a, bytes);
                defer parsed.deinit();
                try std.testing.expectEqualDeep(state, parsed.value);
                try validateRequestHistory(a, fixtureRequest(parsed.value, fixture_config));
                var config = fixture_config;
                config.model.context_tokens = tokens;
                try validateRequestHistory(a, fixtureRequest(parsed.value, config));
                state.estimator.per_mille = 999;
                try validateRequestHistory(a, fixtureRequest(state, config));
                state.estimator = parsed.value.estimator;
                state.messages = state.messages[0..3];
                try std.testing.expectError(error.IncompleteToolGroup, validateRequestHistory(a, fixtureRequest(state, config)));
            }
        }
    }
}
test "checkpoint allocation failures clean every owned parse and validation arena" {
    var backing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(backing.allocator(), allocationRoundtrip, .{});
    try std.testing.expectEqual(backing.allocated_bytes, backing.freed_bytes);
}
test "checkpoint strict duplicate unknown type version UTF8 depth and size" {
    const a = std.testing.allocator;
    const bytes = try encode(a, fixture(.chat));
    defer a.free(bytes);
    for ([_][]const u8{
        "\"version\":3,", "\"unknown\":true,", "\"permission_id\":\"1\",",
    }) |injection| {
        const bad = try std.fmt.allocPrint(a, "{{{s}{s}", .{ injection, bytes[1..] });
        defer a.free(bad);
        try badDecode(bad);
    }
    // Replacing the actual field (rather than injecting a duplicate) catches
    // std.json's permissive integer/string, float/integer and enum conversions.
    for ([_][]const u8{ "\"1\"", "1.0", "true", "1", "null", "-1" }) |v| {
        const bad = try std.mem.replaceOwned(u8, a, bytes, "\"version\":3", tryVersionPrefix(v));
        defer a.free(bad);
        try badDecode(bad);
    }
    const enum_bad = try std.mem.replaceOwned(u8, a, bytes, "\"role\":\"context\"", "\"role\":3");
    defer a.free(enum_bad);
    try badDecode(enum_bad);
    const union_bad = try std.mem.replaceOwned(u8, a, bytes, "\"reasoning\":\"plan\"", "\"reasoning\":\"plan\",\"text\":\"plan\"");
    defer a.free(union_bad);
    try badDecode(union_bad);
    try badDecode("{\"version\":1,\"system\":\"\xff\"}");
    var deep: [130]u8 = undefined;
    @memset(deep[0..65], '[');
    @memset(deep[65..], ']');
    try std.testing.expectError(error.InvalidType, decode(a, &deep));
    const old_max_bytes = 16 * 1024 * 1024;
    const huge = try a.alloc(u8, old_max_bytes + 1);
    defer a.free(huge);
    @memset(huge, 'x');
    if (decode(a, huge)) |parsed| {
        parsed.deinit();
        return error.TestUnexpectedResult;
    } else |_| {}
    var state = fixture(.chat);
    state.version = 1;
    try std.testing.expectError(error.UnsupportedVersion, encode(a, state));
    state.version = current_version;
    state.system = huge;
    const encoded = try encode(a, state);
    defer a.free(encoded);
    const loaded = try decode(a, encoded);
    defer loaded.deinit();
    try std.testing.expectEqualStrings(huge, loaded.value.system);
    @memset(huge[0 .. old_max_bytes / 2], '\n');
    state.system = huge[0 .. old_max_bytes / 2];
    const escaped = try encode(a, state);
    defer a.free(escaped);
    try std.testing.expect(escaped.len > old_max_bytes);
}
test "checkpoint JSON preflight grows beyond retired depth and structural counts" {
    const a = std.testing.allocator;
    var nested: [161]u8 = undefined;
    @memset(nested[0..80], '[');
    nested[80] = '0';
    @memset(nested[81..], ']');
    const deep = try strictJson(a, &nested);
    defer deep.deinit();
    try std.testing.expect(deep.value == .array);
    var json: std.Io.Writer.Allocating = .init(a);
    defer json.deinit();
    try json.writer.writeByte('[');
    for (0..65537) |i| {
        if (i != 0) try json.writer.writeByte(',');
        try json.writer.writeAll("{}");
    }
    try json.writer.writeByte(']');
    const wide = try strictJson(a, json.written());
    defer wide.deinit();
    try std.testing.expectEqual(@as(usize, 65537), wide.value.array.items.len);
}
test "checkpoint loads poison estimator selector independently from pre-send scope checks" {
    const a = std.testing.allocator;
    var s = fixture(.chat);
    s.poisoned = true;
    s.estimator.per_mille = 0;
    s.selector = .{ .configured = .anthropic, .selected = .auto };
    const bytes = try encode(a, s);
    defer a.free(bytes);
    const parsed = try decode(a, bytes);
    defer parsed.deinit();
    try std.testing.expectEqualDeep(s, parsed.value);
    s = fixture(.chat);
    var config = fixture_config;
    config.provider.base_url = "https://other.invalid";
    try std.testing.expectError(error.ReplayScopeMismatch, validateRequestHistory(a, fixtureRequest(s, config)));
    config = fixture_config;
    config.model.name = "another-model";
    try std.testing.expectError(error.ReplayScopeMismatch, validateRequestHistory(a, fixtureRequest(s, config)));
    s.selector.selected = .responses;
    try std.testing.expectError(error.ReplayScopeMismatch, validateRequestHistory(a, fixtureRequest(s, fixture_config)));
}
test "checkpoint roles closure global duplicate ids argument objects and growing histories" {
    const a = std.testing.allocator;
    var s = fixture(.chat);
    s.messages = s.messages[0..3];
    try std.testing.expectError(error.IncompleteToolGroup, validateRequestHistory(a, fixtureRequest(s, fixture_config)));
    const good = fixture(.chat);
    var messages = [_]p.Message{ good.messages[2], good.messages[3], good.messages[2], good.messages[3] };
    s.messages = &messages;
    try std.testing.expectError(error.DuplicateToolId, validateRequestHistory(a, fixtureRequest(s, fixture_config)));
    s.messages = &.{good.messages[3]};
    try std.testing.expectError(error.OrphanToolResult, validateRequestHistory(a, fixtureRequest(s, fixture_config)));
    for ([_]p.Role{ .user, .context, .tool }) |role| {
        s.messages = &.{.{ .role = role, .blocks = &.{.{ .reasoning = "bad" }} }};
        try std.testing.expectError(error.InvalidHistory, validateRequestHistory(a, fixtureRequest(s, fixture_config)));
    }
    s.messages = &.{.{ .role = .tool, .blocks = &.{.{ .text = "bad" }} }};
    try std.testing.expectError(error.InvalidHistory, validateRequestHistory(a, fixtureRequest(s, fixture_config)));
    s.messages = &.{.{ .role = .assistant, .blocks = &.{.{ .tool_call = .{ .id = "c", .name = "lookup", .arguments = "[]" } }} }};
    try std.testing.expectError(error.InvalidToolArguments, validateRequestHistory(a, fixtureRequest(s, fixture_config)));
    const many = try a.alloc(p.Message, 1025);
    defer a.free(many);
    @memset(many, .{ .role = .user, .blocks = &.{} });
    s.messages = many;
    const many_encoded = try encode(a, s);
    defer a.free(many_encoded);
    const many_loaded = try decode(a, many_encoded);
    defer many_loaded.deinit();
    try std.testing.expectEqual(@as(usize, 1025), many_loaded.value.messages.len);
    const blocks = try a.alloc(p.Block, 1025);
    defer a.free(blocks);
    @memset(blocks, .{ .text = "" });
    s.messages = &.{.{ .role = .user, .blocks = blocks }};
    const blocks_encoded = try encode(a, s);
    defer a.free(blocks_encoded);
    const blocks_loaded = try decode(a, blocks_encoded);
    defer blocks_loaded.deinit();
    try std.testing.expectEqual(@as(usize, 1025), blocks_loaded.value.messages[0].blocks.len);
    s.messages = &.{ .{ .role = .user, .blocks = blocks[0..600] }, .{ .role = .user, .blocks = blocks[600..] } };
    const split_encoded = try encode(a, s);
    defer a.free(split_encoded);
    const split_loaded = try decode(a, split_encoded);
    defer split_loaded.deinit();
    try std.testing.expectEqual(@as(usize, 1025), split_loaded.value.messages[0].blocks.len + split_loaded.value.messages[1].blocks.len);
}
test "checkpoint accepts out of order Chat arrival without weakening call identity" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var stream = chat.Stream.init(arena.allocator(), .{
        .connection = fixture_config.provider.base_url,
        .model = fixture_config.model.name,
        .protocol = .chat,
    }, .{});
    try stream.feed("", "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":1,\"id\":\"b\",\"function\":{\"name\":\"lookup\",\"arguments\":\"{}\"}}]}}]}");
    try stream.feed("", "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"a\",\"function\":{\"name\":\"lookup\",\"arguments\":\"{\\\"x\\\":1}\"}}]},\"finish_reason\":\"tool_calls\"}]}");
    try stream.feed("", "[DONE]");
    const outcome = try stream.finish();
    const message = switch (outcome) {
        .success => |value| value.message,
        .failure => return error.UnexpectedStreamFailure,
    };
    try std.testing.expectEqualStrings("b", message.blocks[0].tool_call.id);
    var blocks = [_]p.Block{ message.blocks[0], message.blocks[1] };
    var messages = [_]p.Message{
        message,
        .{ .role = .tool, .blocks = &.{
            .{ .tool_result = .{ .call_id = "b", .text = "result b" } },
            .{ .tool_result = .{ .call_id = "a", .text = "result a" } },
        } },
    };
    messages[0].blocks = &blocks;
    var state = fixture(.chat);
    state.messages = &messages;
    try validateRequestHistory(a, fixtureRequest(state, fixture_config));
    const bytes = try encode(a, state);
    defer a.free(bytes);
    const parsed = try decode(a, bytes);
    defer parsed.deinit();
    try validateRequestHistory(a, fixtureRequest(parsed.value, fixture_config));
    try std.testing.expectEqualDeep(state, parsed.value);
    blocks[0].tool_call.arguments = "{\"x\":1}";
    try std.testing.expectError(error.NativeMismatch, validateRequestHistory(a, fixtureRequest(state, fixture_config)));
    blocks[0] = message.blocks[0];
    blocks[0].tool_call.name = "different";
    try std.testing.expectError(error.NativeMismatch, validateRequestHistory(a, fixtureRequest(state, fixture_config)));
    blocks[0] = message.blocks[0];
    blocks[0].tool_call.id = "missing";
    try std.testing.expectError(error.NativeMismatch, validateRequestHistory(a, fixtureRequest(state, fixture_config)));
    blocks[0] = message.blocks[1];
    try std.testing.expectError(error.DuplicateToolId, validateRequestHistory(a, fixtureRequest(state, fixture_config)));
}
test "checkpoint native mismatches and unsupported native forms fail closed" {
    const a = std.testing.allocator;
    inline for (.{ p.Protocol.chat, p.Protocol.responses }) |proto| {
        const original = fixture(proto);
        var s = original;
        var blocks = [_]p.Block{ original.messages[2].blocks[0], .{ .text = "different" }, original.messages[2].blocks[2] };
        var messages = [_]p.Message{ original.messages[2], original.messages[3] };
        messages[0].blocks = &blocks;
        s.messages = &messages;
        try std.testing.expectError(error.NativeMismatch, validateRequestHistory(a, fixtureRequest(s, fixture_config)));
        blocks[1] = original.messages[2].blocks[1];
        blocks[0] = .{ .reasoning = "different" };
        try std.testing.expectError(error.NativeMismatch, validateRequestHistory(a, fixtureRequest(s, fixture_config)));
        blocks[0] = original.messages[2].blocks[0];
        blocks[2].tool_call.arguments = "{\"changed\":true}";
        try std.testing.expectError(error.NativeMismatch, validateRequestHistory(a, fixtureRequest(s, fixture_config)));
        blocks[2] = original.messages[2].blocks[2];
        messages[0].replay.?.retain_turn = false;
        try std.testing.expectError(error.NativeMismatch, validateRequestHistory(a, fixtureRequest(s, fixture_config)));
        messages[0].replay.?.retain_turn = true;
        messages[0].replay.?.json = if (proto == .chat) "[]" else "{}";
        if (validateRequestHistory(a, fixtureRequest(s, fixture_config))) |_| return error.ExpectedValidationFailure else |_| {}
    }
    var s = fixture(.responses);
    s.messages = &.{.{ .role = .assistant, .blocks = &.{.{ .reasoning = "native missing" }} }};
    try std.testing.expectError(error.NativeReplayRequired, validateRequestHistory(a, fixtureRequest(s, fixture_config)));
}

test "Responses checkpoint validates every native ID and reasoning part before replay" {
    const a = std.testing.allocator;
    var state = fixture(.responses);
    var messages = [_]p.Message{state.messages[2]};
    state.messages = &messages;
    messages[0].blocks = &.{};
    const cases = [_]struct { json: []const u8, err: anyerror }{
        .{ .json = "[{\"type\":\"future\",\"id\":\"o\"},{\"type\":\"future\",\"id\":\"o\"}]", .err = error.DuplicateToolId },
        .{ .json = "[{\"type\":\"future\",\"id\":\"\"}]", .err = error.InvalidToolId },
        .{ .json = "[{\"type\":\"function_call\",\"id\":\"f1\",\"call_id\":\"c\",\"name\":\"f\",\"arguments\":\"{}\"},{\"type\":\"function_call\",\"id\":\"f2\",\"call_id\":\"c\",\"name\":\"f\",\"arguments\":\"{}\"}]", .err = error.DuplicateToolId },
        .{ .json = "[{\"type\":\"function_call\",\"id\":\"f\",\"call_id\":\"c\",\"name\":\"f\",\"arguments\":\"[]\"}]", .err = error.InvalidToolArguments },
        .{ .json = "[{\"type\":\"future\",\"id\":\"o\",\"status\":\"in_progress\"}]", .err = error.IncompleteOutput },
        .{ .json = "[{\"type\":\"reasoning\",\"id\":\"r\",\"summary\":[{\"type\":\"summary_text\",\"text\":42}]}]", .err = error.InvalidEvent },
        .{ .json = "[{\"type\":\"future\",\"id\":\"o\",\"opaque\":{\"x\":1,\"x\":2}}]", .err = error.DuplicateField },
        .{ .json = "[{\"type\":\"future\",\"id\":\"o\",\"opaque\":[1,]}]", .err = error.SyntaxError },
    };
    for (cases) |case| {
        messages[0].replay.?.json = case.json;
        try std.testing.expectError(case.err, validateRequestHistory(a, fixtureRequest(state, fixture_config)));
    }

    const text = "[{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}]";
    messages[0].replay.?.json = text;
    try std.testing.expectError(error.NativeMismatch, validateRequestHistory(a, fixtureRequest(state, fixture_config)));
    messages[0].blocks = &.{ .{ .text = "ok" }, .{ .text = "extra" } };
    try std.testing.expectError(error.NativeMismatch, validateRequestHistory(a, fixtureRequest(state, fixture_config)));
    messages[0].blocks = messages[0].blocks[0..1];
    // Conservative retain_turn is allowed even when the adapter doesn't require it.
    for ([_]bool{ true, false }) |retain| {
        messages[0].replay.?.retain_turn = retain;
        try validateRequestHistory(a, fixtureRequest(state, fixture_config));
    }
}

test "Responses checkpoint requires retention and preserves deeply nested opaque wire input" {
    const a = std.testing.allocator;
    const open: [256]u8 = @splat('[');
    const close: [256]u8 = @splat(']');
    const output = "[{\"type\":\"future\",\"id\":\"o\",\"opaque\":" ++ open ++ "184467440737095516160123456789" ++ close ++ "}]";
    var state = fixture(.responses);
    var messages = [_]p.Message{state.messages[2]};
    state.messages = &messages;
    messages[0].blocks = &.{};
    messages[0].replay.?.json = output;
    messages[0].replay.?.retain_turn = false;
    const req = fixtureRequest(state, fixture_config);
    try std.testing.expectError(error.NativeMismatch, validateRequestHistory(a, req));
    messages[0].replay.?.retain_turn = true;
    const wire = try validateRequestHistoryWire(a, req);
    defer a.free(wire);
    try std.testing.expect(std.mem.indexOf(u8, wire, "\"input\":" ++ output) != null);
}

test "checkpoint native JSON iterative clone and encode preserve 20000 nesting levels" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit(); // Arena teardown never walks the nested Value tree.
    const a = scratch.allocator();
    const depth = 20000;
    const number = "184467440737095516160123456789";
    const inner = "{\"large\":" ++ number ++ ",\"text\\\"key\":\"中文\\n\\\"\\\\\",\"ordered\":[true,null,1]}";
    const golden = try a.alloc(u8, depth * 2 + inner.len);
    @memset(golden[0..depth], '[');
    @memcpy(golden[depth..][0..inner.len], inner);
    @memset(golden[depth + inner.len ..], ']');
    try std.testing.expect(depth > 64);

    // common.parse includes the dynamically allocated scanner preflight.
    const source = try common.parse(a, golden);
    const cloned = try common.clone(a, source);
    var leaf = cloned;
    for (0..depth) |_| {
        try std.testing.expect(leaf == .array);
        try std.testing.expectEqual(@as(usize, 1), leaf.array.items.len);
        leaf = leaf.array.items[0];
    }
    try std.testing.expect(leaf == .object);
    try std.testing.expectEqualStrings("large", leaf.object.keys()[0]);
    try std.testing.expectEqualStrings("text\"key", leaf.object.keys()[1]);
    const large = leaf.object.get("large").?;
    try std.testing.expect(large == .number_string);
    try std.testing.expectEqualStrings(number, large.number_string);
    try std.testing.expectEqualStrings("中文\n\"\\", leaf.object.get("text\"key").?.string);
    const encoded = try j.encode(a, cloned);
    try std.testing.expectEqualStrings(golden, encoded);
}

test "checkpoint native JSON iterative clone and encode clean up every small allocation failure" {
    const Harness = struct {
        // Only the small, fixed-depth success fixture reaches this recursive
        // test-only cleanup. Failed clones must clean up inside common.clone.
        fn release(a: Allocator, value: j.Value) void {
            switch (value) {
                .string, .number_string => |text| a.free(text),
                .array => |array_value| {
                    var items = array_value;
                    for (items.items) |child| release(a, child);
                    items.deinit();
                },
                .object => |object_value| {
                    var fields = object_value;
                    for (fields.keys(), fields.values()) |key, child| {
                        a.free(key);
                        release(a, child);
                    }
                    fields.deinit(a);
                },
                else => {},
            }
        }

        fn expectSame(source: j.Value, cloned: j.Value) !void {
            try std.testing.expectEqual(std.meta.activeTag(source), std.meta.activeTag(cloned));
            switch (source) {
                .array => |items| {
                    try std.testing.expectEqual(items.items.len, cloned.array.items.len);
                    for (items.items, cloned.array.items) |original, copy| try expectSame(original, copy);
                },
                .object => |fields| {
                    try std.testing.expectEqual(fields.count(), cloned.object.count());
                    for (fields.keys(), cloned.object.keys()) |original, copy| try std.testing.expectEqualStrings(original, copy);
                    for (fields.values(), cloned.object.values()) |original, copy| try expectSame(original, copy);
                },
                .string => |text| try std.testing.expectEqualStrings(text, cloned.string),
                .number_string => |text| try std.testing.expectEqualStrings(text, cloned.number_string),
                .null => {},
                inline else => |scalar, tag| try std.testing.expectEqual(scalar, @field(cloned, @tagName(tag))),
            }
        }

        fn run(a: Allocator, source: j.Value, expected: []const u8) !void {
            // Use the passed failing allocator directly, not an arena wrapper:
            // task/ledger growth, strings, maps and arrays must all be injectable.
            const cloned = try common.clone(a, source);
            defer release(a, cloned);
            try expectSame(source, cloned);
            const encoded = try j.encode(a, cloned);
            defer a.free(encoded);
            try std.testing.expectEqualStrings(expected, encoded);
        }
    };
    const golden = "{\"first\":[null,true,7,-7,{\"text\":\"中文\\n\\\"\\\\\",\"large\":184467440737095516160123456789}],\"last\":\"tail\",\"empty\":{}}";
    var source_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer source_arena.deinit();
    const source = try common.parse(source_arena.allocator(), golden);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Harness.run, .{ source, golden });
}

test "Todo archive protects retry metadata while ordinary and cleared plans round trip" {
    const a = std.testing.allocator;
    var state = fixture(.chat);
    state.todos = &.{.{ .content = "待验证", .status = .blocked }};
    state.turn_stats = &.{.{ .after_messages = state.messages.len, .status = .failed, .tool_calls = 1, .files_edited = null, .duration_ms = 10 }};
    try std.testing.expectError(error.InvalidHistory, encode(a, state));
    state.recovery = .unavailable;
    const bytes = try encode(a, state);
    defer a.free(bytes);
    const damaged = try std.mem.replaceOwned(u8, a, bytes, "\"unavailable\"", "null");
    defer a.free(damaged);
    try std.testing.expectError(error.InvalidHistory, decode(a, damaged));
    const parsed = try decode(a, bytes);
    defer parsed.deinit();
    try std.testing.expectEqual(Recovery.unavailable, parsed.value.recovery.?);
    try std.testing.expectEqualStrings("待验证", parsed.value.todos.?[0].content);
    state.turn_stats = &.{};
    state.recovery = null;
    state.todos = &.{};
    const clear_bytes = try encode(a, state);
    defer a.free(clear_bytes);
    const clear = try decode(a, clear_bytes);
    defer clear.deinit();
    try std.testing.expectEqual(@as(usize, 0), clear.value.todos.?.len);
}
