test "next suggestion isolated request contains exactly the bounded UTF-8 fields on each wire" {
    const t = std.testing;
    const c: cfg.Config = .{ .model = .{ .name = "custom/raw-id", .context_tokens = 8192, .output_tokens = 2048 }, .provider = .{ .base_url = "http://unused.invalid" } };
    const question = try excerpt(t.allocator, "why?界", user_limit);
    try t.expectError(error.InvalidSuggestionInput, excerpt(t.allocator, "x\x1by", 8));
    try t.expectError(error.InvalidSuggestionInput, excerpt(t.allocator, "x\xff", 8));
    const answer = "done\n\"界\"";
    for ([_]p.WireCodec{ .chat, .responses, .codex_responses, .anthropic }) |codec| {
        const wire = try encode(t.allocator, c, codec, question, answer, &.{});
        defer t.allocator.free(wire);
        const doc = try std.json.parseFromSlice(std.json.Value, t.allocator, wire, .{});
        defer doc.deinit();
        const root = doc.value.object;
        for ([_][]const u8{ "tools", "tool_choice", "reasoning", "include", "previous_response_id" }) |key| try t.expect(!root.contains(key));
        try t.expectEqualStrings("custom/raw-id", root.get("model").?.string);
        const system, const data = switch (codec) {
            .chat => blk: {
                const m = root.get("messages").?.array.items;
                try t.expectEqual(@as(usize, 2), m.len);
                break :blk .{ m[0].object.get("content").?.string, m[1].object.get("content").?.string };
            },
            .responses, .codex_responses => blk: {
                try t.expect(!root.get("store").?.bool);
                const input = root.get("input").?.array.items;
                try t.expectEqual(@as(usize, 1), input.len);
                break :blk .{ root.get("instructions").?.string, input[0].object.get("content").?.array.items[0].object.get("text").?.string };
            },
            .anthropic => blk: {
                try t.expectEqual(@as(i64, output_limit), root.get("max_tokens").?.integer);
                const m = root.get("messages").?.array.items;
                try t.expectEqual(@as(usize, 1), m.len);
                break :blk .{ root.get("system").?.string, m[0].object.get("content").?.string };
            },
        };
        try t.expect(std.mem.startsWith(u8, system, "Suggest a next user message for Thin."));
        try t.expectEqualStrings(instruction, system);
        for ([_][]const u8{ "during_turn", "JSON object", "{\"suggestion\":null}", "string", "256 UTF-8 bytes" }) |part|
            try t.expect(std.mem.find(u8, system, part) != null);
        const fields = try std.json.parseFromSlice(std.json.Value, t.allocator, data, .{});
        defer fields.deinit();
        try t.expectEqual(@as(usize, 3), fields.value.object.count());
        try t.expectEqual(@as(usize, 0), fields.value.object.get("history").?.array.items.len);
        try t.expectEqualStrings(question, fields.value.object.get("question").?.string);
        try t.expectEqualStrings(answer, fields.value.object.get("answer").?.string);
    }
}

test "next suggestion requests non-thinking JSON only on native DeepSeek chat endpoints" {
    const t = std.testing;
    const Case = struct { url: []const u8, model: []const u8, native: bool };
    for ([_]Case{
        .{ .url = "https://api.deepseek.com", .model = "deepseek-flash", .native = true },
        .{ .url = "https://api.deepseek.com/v1/", .model = "deepseek-v4-pro", .native = true },
        .{ .url = "https://custom.invalid/v1", .model = "deepseek-flash", .native = false },
    }) |case| {
        const c: cfg.Config = .{
            .provider = .{ .base_url = case.url },
            .model = .{ .name = case.model, .context_tokens = 8192 },
        };
        const wire = try encode(t.allocator, c, .chat, "What next?", "Two options.", &.{});
        defer t.allocator.free(wire);
        const doc = try std.json.parseFromSlice(std.json.Value, t.allocator, wire, .{});
        defer doc.deinit();
        const body = doc.value.object;
        try t.expect(body.get("stream").?.bool and !body.contains("reasoning_effort"));
        if (case.native) {
            try t.expectEqual(@as(i64, output_limit), body.get("max_tokens").?.integer);
            try t.expectEqualStrings("disabled", body.get("thinking").?.object.get("type").?.string);
            try t.expectEqualStrings("json_object", body.get("response_format").?.object.get("type").?.string);
        } else {
            try t.expect(!body.contains("max_tokens") and !body.contains("thinking") and !body.contains("response_format"));
        }
    }
}

// Decode the actual serialized user record; none of these preparations sends HTTP.
const TimelineWireFixture = struct {
    const question = "What is next?";
    const answer = "The check passed.";
    const Entry = struct { role: enum { user, assistant }, text: []const u8, during_turn: bool };
    const Record = struct { question: []const u8, answer: []const u8, history: []const Entry };

    fn msg(comptime role: p.Role, comptime text: []const u8) p.Message {
        return comptime .{ .role = role, .blocks = &.{.{ .text = text }} };
    }

    fn prepare(timeline: Timeline, proto: p.Protocol, selected_window: ?u32) !*Work {
        const t = std.testing;
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var path: [4096]u8 = undefined;
        const home = path[0..try tmp.dir.realPath(t.io, &path)];
        var root = try @import("../platform/filesystem.zig").Root.open(t.allocator, t.io, home);
        defer root.deinit();
        var journal = try Journal.init(t.allocator, &root, "source-canary");
        defer journal.deinit();
        var env = std.process.Environ.Map.init(t.allocator);
        defer env.deinit();
        const source: cfg.Config = .{ .selected_provider = "source", .provider = .{ .base_url = "https://source.invalid" }, .model = .{ .name = "m", .context_tokens = 8192, .output_tokens = 2048, .protocol = proto } };
        var client = try http.Client.initWithEnv(t.allocator, t.io, &source, "source-canary", &env);
        defer client.deinit();
        if (selected_window) |window| {
            var selected = source;
            selected.selected_provider = "target";
            selected.provider = .{ .base_url = "https://target.invalid", .api_key = "target-canary" };
            selected.model.context_tokens = window;
            return Work.createSelected(t.allocator, &client, &selected, &env, &journal, question, answer, timeline);
        }
        return Work.create(t.allocator, &client, proto, &journal, .{}, question, answer, timeline);
    }

    fn record(a: std.mem.Allocator, w: *Work) !Record {
        const root = (try std.json.parseFromSliceLeaky(std.json.Value, a, w.wire, .{})).object;
        const data = switch (w.codec) {
            .chat => root.get("messages").?.array.items[1].object.get("content").?.string,
            .responses, .codex_responses => root.get("input").?.array.items[0].object.get("content").?.array.items[0].object.get("text").?.string,
            .anthropic => root.get("messages").?.array.items[0].object.get("content").?.string,
        };
        const out = try std.json.parseFromSliceLeaky(Record, a, data, .{});
        try std.testing.expectEqualStrings(question, out.question);
        try std.testing.expectEqualStrings(answer, out.answer);
        return out;
    }

    fn expectEntry(got: Entry, want: Entry) !void {
        try std.testing.expectEqual(want.role, got.role);
        try std.testing.expectEqualStrings(want.text, got.text);
        try std.testing.expectEqual(want.during_turn, got.during_turn);
    }
};

test "next suggestion distinguishes early goals with identical latest turns and keeps ordered steering" {
    const f = TimelineWireFixture;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ "Explain the failure without changing code.", "Repair the failure and run the suite." }) |goal| {
        const before = [_]p.Message{
            f.msg(.context, "private preamble"), f.msg(.user, goal),                    f.msg(.assistant, "old reply"),
            f.msg(.user, "old question"),        f.msg(.assistant, "old confirmation"), f.msg(.user, "Prior question A"),
            f.msg(.assistant, "Prior answer A"), f.msg(.user, "Prior question B"),      f.msg(.assistant, "Prior answer B"),
        };
        const messages = before ++ .{ f.msg(.user, f.question), f.msg(.user, "Keep the first constraint."), f.msg(.user, "Use the shorter report."), f.msg(.assistant, f.answer) };
        for ([_]p.Protocol{ .chat, .responses, .anthropic }) |proto| {
            const work = try f.prepare(.{ .messages = &messages, .current_index = before.len }, proto, null);
            defer work.destroy();
            const history = (try f.record(arena.allocator(), work)).history;
            const expected = [_]f.Entry{
                .{ .role = .user, .text = goal, .during_turn = false },
                .{ .role = .user, .text = "Prior question A", .during_turn = false },
                .{ .role = .assistant, .text = "Prior answer A", .during_turn = false },
                .{ .role = .user, .text = "Prior question B", .during_turn = false },
                .{ .role = .assistant, .text = "Prior answer B", .during_turn = false },
                .{ .role = .user, .text = "Keep the first constraint.", .during_turn = true },
                .{ .role = .user, .text = "Use the shorter report.", .during_turn = true },
            };
            try std.testing.expectEqual(expected.len, history.len);
            for (expected, history) |want, got| try f.expectEntry(got, want);
        }
    }
}

test "next suggestion filters whole historical rows by provenance and screens full visible data before clipping" {
    const f = TimelineWireFixture;
    const flank: [1024]u8 = @splat('x');
    const exact: [64 * 1024]u8 = @splat('z');
    const call: p.Block = .{ .tool_call = .{ .id = "c", .name = "bash", .arguments = "{\"command\":\"private-call\"}" } };
    const before = [_]p.Message{
        f.msg(.user, "source-canary"),
        // Runtime emits an ordinary user record immediately before the marked local call.
        f.msg(.user, "Local invocation"),
        .{ .role = .assistant, .origin = .local_command, .blocks = &.{ .{ .text = p.local_command_note }, call } },
        .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "c", .text = "private-result" } }} },
        .{ .role = .user, .origin = .summary, .blocks = &.{.{ .text = "private-summary" }} },
        f.msg(.context, "private-context"),
        // The leading ! is ordinary model-facing data in the absence of that host marker.
        f.msg(.user, "!literal example, not a local call"),
        .{ .role = .assistant, .blocks = &.{ .{ .text = "private-tool-preface" }, call } },
        .{ .role = .assistant, .blocks = &.{.{ .reasoning = "private-thought" }} },
        .{ .role = .assistant, .blocks = &.{ .{ .reasoning = "private-thought" }, .{ .text = "Public conclusion." } }, .replay = .{ .scope = .{ .model = "m", .connection = "source", .protocol = .chat }, .json = "{\"private-native\":true}" } },
        f.msg(.user, flank ++ "source-canary" ++ flank),
        .{ .role = .assistant, .blocks = &.{ .{ .text = flank ++ "target-" }, .{ .text = "canary" ++ flank } } },
        f.msg(.user, flank ++ " Authorization: Basic fixture"),
        f.msg(.assistant, flank ++ "\u{202e}" ++ flank),
        f.msg(.user, flank ++ "\xff"),
        f.msg(.assistant, &exact),
        .{ .role = .user, .blocks = &.{ .{ .text = &exact }, .{ .text = "y" } } },
    };
    const messages = before ++ .{ f.msg(.user, f.question), f.msg(.user, flank ++ "target-canary"), f.msg(.user, "Safe steering."), f.msg(.assistant, f.answer) };
    const work = try f.prepare(.{ .messages = &messages, .current_index = before.len }, .chat, 8192);
    defer work.destroy();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const history = (try f.record(arena.allocator(), work)).history;
    try std.testing.expectEqual(@as(usize, 4), history.len);
    try f.expectEntry(history[0], .{ .role = .user, .text = "!literal example, not a local call", .during_turn = false });
    try f.expectEntry(history[1], .{ .role = .assistant, .text = "Public conclusion.", .during_turn = false });
    try std.testing.expect(history[2].role == .assistant and !history[2].during_turn);
    try std.testing.expect(history[2].text.len > 0 and history[2].text.len <= 1024 and history[2].text[0] == 'z');
    try f.expectEntry(history[3], .{ .role = .user, .text = "Safe steering.", .during_turn = true });
    for ([_][]const u8{ "source-canary", "target-canary", "private-thought", "private-native", "private-call", "private-result" }) |hidden|
        try std.testing.expect(std.mem.find(u8, work.wire, hidden) == null);
}

test "next suggestion skips reconstructed preface and protected question but retains new steering" {
    const f = TimelineWireFixture;
    const messages = [_]p.Message{
        f.msg(.context, "summary"),    f.msg(.assistant, "text from a mixed tool call"), f.msg(.user, f.question),
        f.msg(.user, "live steering"), f.msg(.assistant, f.answer),
    };
    const work = try f.prepare(.{ .messages = &messages, .source_start = 3, .current_index = 2 }, .chat, null);
    defer work.destroy();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const record = try f.record(arena.allocator(), work); // also checks the separate question and answer
    try std.testing.expect(std.mem.find(u8, work.wire, "text from a mixed tool call") == null);
    try std.testing.expectEqual(@as(usize, 1), record.history.len);
    try f.expectEntry(record.history[0], .{ .role = .user, .text = "live steering", .during_turn = true });
}

test "next suggestion drops history at the selected helper input boundary without relaxing admission" {
    const f = TimelineWireFixture;
    const ctx = @import("../core/context.zig");
    const messages = [_]p.Message{ f.msg(.user, "Long-lived goal"), f.msg(.assistant, "Previous finding"), f.msg(.user, f.question), f.msg(.assistant, f.answer) };
    const timeline: Timeline = .{ .messages = &messages, .current_index = 2 };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const roomy = try f.prepare(timeline, .chat, 8192);
    defer roomy.destroy();
    try std.testing.expectEqual(@as(usize, 2), (try f.record(arena.allocator(), roomy)).history.len);
    const empty = try f.prepare(.{}, .chat, 8192);
    defer empty.destroy();
    const minimum_cost = ctx.textTokens(empty.wire);
    var config = empty.config;
    config.model.context_tokens = @intCast(minimum_cost);
    while (ctx.inputBudget(config) < minimum_cost) config.model.context_tokens += 1;
    const tight = try f.prepare(timeline, .chat, config.model.context_tokens);
    defer tight.destroy();
    try std.testing.expectEqual(@as(usize, 0), (try f.record(arena.allocator(), tight)).history.len);
    try ctx.checkInput(config, ctx.textTokens(tight.wire));
    try std.testing.expectError(error.ContextTooLarge, f.prepare(timeline, .chat, config.model.context_tokens - 1));
}

test "next suggestion keeps complete short answers and bounds both UTF-8 edges of long answers" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const exact: [answer_limit]u8 = @splat('a');
    try t.expectEqualStrings(&exact, try excerpt(a, &exact, answer_limit));
    const question = try excerpt(a, "目标" ++ exact ++ "不要部署", user_limit);
    try t.expect(question.len <= user_limit and std.mem.startsWith(u8, question, "目标") and std.mem.endsWith(u8, question, "不要部署"));
    const gap = "\n[…]\n";
    const half = (answer_limit - gap.len) / 2;
    const head: [half - 1]u8 = @splat('h');
    const tail: [answer_limit - gap.len - half - 1]u8 = @splat('t');
    const long = head ++ "界" ++ "omitted" ++ "🙂" ++ tail;
    try t.expectEqualStrings(head ++ gap ++ tail, try excerpt(a, long, answer_limit));
    const clipped = try excerpt(a, exact ++ "z", answer_limit);
    try t.expectEqual(answer_limit, clipped.len);
    try t.expect(std.mem.endsWith(u8, clipped, "z"));
}

fn completion(outcome: p.Outcome, keys: []const []const u8) ?Text {
    const result = outcomeResult(false, outcome, keys);
    return if (result == .ready) result.ready else null;
}

test "next suggestion consumes only final visible completion from all three protocol streams" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    inline for (.{ @import("../llm/chat.zig"), @import("../llm/responses.zig"), @import("../llm/anthropic.zig") }, .{ p.Protocol.chat, p.Protocol.responses, p.Protocol.anthropic }) |adapter, proto| {
        var parser = adapter.Stream.init(arena.allocator(), .{ .protocol = proto, .model = "m", .connection = "mock" }, .{});
        switch (proto) {
            .chat => {
                try parser.feed("", "{\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"hidden\"}}]}");
                try parser.feed("",
                    \\{"choices":[{"index":0,"delta":{"content":" {\"suggestion\":"}}]}
                );
                try parser.feed("",
                    \\{"choices":[{"index":0,"delta":{"content":"\"Next?\"}\n"},"finish_reason":"stop"}]}
                );
                try parser.feed("", "[DONE]");
            },
            .responses => try parser.feed("",
                \\{"type":"response.completed","response":{"status":"completed","output":[{"type":"message","id":"one","role":"assistant","content":[{"type":"output_text","text":"{\"suggestion\":\"Ne"},{"type":"output_text","text":"xt?\"}"}]}]}}
            ),
            .anthropic => for ([_][]const u8{
                "{\"type\":\"message_start\",\"message\":{\"role\":\"assistant\",\"content\":[]}}",
                \\{"type":"content_block_start","index":0,"content_block":{"type":"text","text":"{\"suggestion\":"}}
                ,
                "{\"type\":\"content_block_stop\",\"index\":0}",
                \\{"type":"content_block_start","index":1,"content_block":{"type":"text","text":"\"Next?\"}"}}
                ,
                "{\"type\":\"content_block_stop\",\"index\":1}",
                "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}",
                "{\"type\":\"message_stop\"}",
            }) |ev| try parser.feed("", ev),
            else => unreachable,
        }
        const out = completion(try parser.finish(), &.{"hidden"}) orelse return error.MissingSuggestion;
        try std.testing.expectEqualStrings("Next?", out.slice());
    }
}

test "next suggestion drops unsafe result instead of publishing partial text" {
    const ordinary = "Check the task-runner and disk-usage.";
    const valid = "{\"suggestion\":\"" ++ ordinary ++ "\"}";
    const response: p.Response = .{ .finish = .stop, .message = .{ .role = .assistant, .blocks = &.{.{ .text = valid }} } };
    try std.testing.expectEqualStrings(ordinary, (completion(.{ .success = response }, &.{}) orelse return error.MissingSuggestion).slice());
    try std.testing.expect(completion(.{ .failure = .{ .kind = .protocol, .message = "ResponseBodyTooLarge", .observed_content = true } }, &.{}) == null);
    var r = response;
    for ([_][]const u8{ "{\"suggestion\":\"!cmd\"}", "{\"suggestion\":\"\\u0021cmd\"}" }) |wire| {
        r.message.blocks = &.{.{ .text = wire }};
        try std.testing.expectEqualStrings("!cmd", (completion(.{ .success = r }, &.{}) orelse return error.MissingSuggestion).slice());
    }
    for ([_][]const u8{
        "one\ntwo",
        "\x1b]0;title",
        "pretend-canary",
        "Authorization: Bearer abc",
        "```code```",
        &@as([257]u8, @splat('x')),
        "Authorization: Basic fixture",
        "Proxy-Authorization\t: Digest fixture",
        "\"authorization\":\"Token fixture\"",
        "X-Api-Key: fixture",
        "task-runner uses sk-example",
    }) |bad| {
        const wire = try std.json.Stringify.valueAlloc(std.testing.allocator, .{ .suggestion = bad }, .{});
        defer std.testing.allocator.free(wire);
        r.message.blocks = &.{.{ .text = wire }};
        try std.testing.expect(completion(.{ .success = r }, &.{"canary"}) == null);
    }
    // The sensitive token / unsafe prefix is absent from the JSON source bytes.
    for ([_][]const u8{
        "{\"suggestion\":\"pretend-c\\u0061nary\"}",
        "{\"suggestion\":\"Authoriz\\u0061tion: Basic abc\"}",
        "{\"suggestion\":\"uses s\\u006b-example\"}",
        "{\"suggestion\":\"\\u0060``code```\"}",
        "{\"suggestion\":\"first\\u202esecond\"}",
    }) |wire| {
        r.message.blocks = &.{.{ .text = wire }};
        try std.testing.expect(completion(.{ .success = r }, &.{"canary"}) == null);
    }
    r.message.blocks = &.{ .{ .text = valid }, .{ .tool_call = .{ .id = "a", .name = "bash", .arguments = "{}" } } };
    try std.testing.expect(completion(.{ .success = r }, &.{}) == null);
    r.message.blocks = &.{ .{ .text = valid }, .{ .text = valid } };
    try std.testing.expect(completion(.{ .success = r }, &.{}) == null);
    r.message.blocks = &.{ .{ .text = "{\"suggestion\":\"not a " }, .{ .text = "can" }, .{ .text = "ary\"}" } };
    try std.testing.expect(completion(.{ .success = r }, &.{"canary"}) == null);
    try std.testing.expectEqualStrings("not a canary", (completion(.{ .success = r }, &.{}) orelse return error.MissingSuggestion).slice());
    r = response;
    r.refused = true;
    try std.testing.expect(completion(.{ .success = r }, &.{}) == null);
}

test "next suggestion requires one JSON object with a nonempty string field" {
    var r: p.Response = .{ .finish = .stop, .message = .{ .role = .assistant, .blocks = &.{} } };
    for ([_][]const u8{
        "",
        " \n",
        "[no reponses]",
        " [No Response]\n",
        "[no responses]",
        "nothing forthcoming",
        "Next?",
        "null",
        "\"Next?\"",
        "[{\"suggestion\":\"Next?\"}]",
        "{}",
        "{\"text\":\"Next?\"}",
        "{\"suggestion\":null}",
        "{\"suggestion\":\"\"}",
        "{\"suggestion\":\"   \"}",
        "{\"suggestion\":7}",
        "{\"suggestion\":true}",
        "{\"suggestion\":[78,101,120,116,63]}",
        "{\"suggestion\":{\"text\":\"Next?\"}}",
        "{\"suggestion\":\"Next?\"",
        "{\"suggestion\":\"Next?\"} extra",
        "{\"suggestion\":\"Next?\"} {}",
        "{\"suggestion\":\"Next?\",\"extra\":1}",
        "{\"suggestion\":\"First?\",\"suggestion\":\"Next?\"}",
        "```json\n{\"suggestion\":\"Next?\"}\n```",
    }) |raw| {
        r.message.blocks = &.{.{ .text = raw }};
        try std.testing.expect(completion(.{ .success = r }, &.{}) == null);
    }
}

test "next suggestion explicit failures use HTTP status and typed evidence, never error prose" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const Case = struct { status: u16, body: []const u8, expected: suggestion.Status };
    for ([_]Case{
        .{ .status = 401, .body = "", .expected = .channel_unavailable },
        .{ .status = 403, .body = "no details", .expected = .channel_unavailable },
        .{ .status = 404, .body = "", .expected = .model_unavailable },
        .{ .status = 404, .body = "{\"error\":{\"code\":\"unsupported_endpoint\"}}", .expected = .idle },
        .{ .status = 404, .body = "{\"error\":{\"code\":\"file_not_found\",\"message\":\"model_not_found\"}}", .expected = .idle },
        .{ .status = 403, .body = "{\"error\":{\"code\":\"model_not_found\"}}", .expected = .channel_unavailable },
        .{ .status = 503, .body = "{\"error\":{\"code\":\"model_not_found\"}}", .expected = .idle },
        .{ .status = 400, .body = "{\"error\":{\"code\":\"model_not_found\"}}", .expected = .model_unavailable },
        .{ .status = 400, .body = "model_not_found: unauthorized", .expected = .idle },
        .{ .status = 503, .body = "model_not_found: unauthorized", .expected = .idle },
        .{ .status = 429, .body = "unauthorized", .expected = .idle },
    }) |case| {
        const failure = http.classifyHttpError(arena.allocator(), case.status, case.body).failure;
        const view = failureResult(true, failure).view(41);
        try t.expectEqual(case.expected, view.status);
        try t.expectEqual(@as(usize, 0), view.text.len);
        try t.expectEqual(@as(u64, 41), view.generation);
        try t.expect(failureResult(false, failure).view(1).status == .idle);
    }
    try t.expect(failureResult(true, .{ .kind = .authentication, .message = "" }) == .channel_unavailable);
    for ([_]p.FailureKind{ .transport, .model, .canceled, .timeout, .protocol, .output_limit }) |kind|
        try t.expect(failureResult(true, .{ .kind = kind, .message = "401: model_not_found" }).view(1).status == .idle);
}

test "next suggestion explicit failures map parsed stream error codes without promoting retry kinds" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const Case = struct { proto: p.Protocol, event: []const u8 = "", data: []const u8, expected: suggestion.Status = .idle };
    for ([_]Case{
        .{ .proto = .chat, .data = "{\"error\":{\"code\":\"model_not_found\",\"message\":\"private detail\"}}", .expected = .model_unavailable },
        .{ .proto = .chat, .event = "error", .data = "{\"code\":\"model_not_found\"}", .expected = .model_unavailable },
        .{ .proto = .chat, .data = "{\"error\":{\"message\":\"model_not_found\"}}" },
        .{ .proto = .chat, .data = "{\"error\":{\"code\":\"unsupported_endpoint\"}}" },
        .{ .proto = .responses, .data = "{\"type\":\"error\",\"code\":\"model_not_found\"}", .expected = .model_unavailable },
        .{ .proto = .responses, .data = "{\"type\":\"error\",\"error\":{\"code\":\"model_not_found\"}}", .expected = .model_unavailable },
        .{ .proto = .responses, .data = "{\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"model_not_found\"}}}", .expected = .model_unavailable },
        .{ .proto = .responses, .data = "{\"type\":\"response.done\",\"response\":{\"status\":\"failed\",\"error\":{\"code\":\"model_not_found\"}}}", .expected = .model_unavailable },
        .{ .proto = .responses, .data = "{\"type\":\"response.failed\",\"response\":{\"error\":{\"message\":\"model_not_found\"}}}" },
        .{ .proto = .responses, .data = "{\"type\":\"error\",\"code\":\"unsupported_protocol\",\"message\":\"model_not_found\"}" },
        .{ .proto = .responses, .data = "{\"type\":\"response.done\",\"response\":{\"status\":\"cancelled\",\"error\":{\"code\":\"model_not_found\"}}}" },
    }) |case| {
        const f = switch (case.proto) {
            inline .chat, .responses => |proto| blk: {
                const adapter = if (proto == .chat) @import("../llm/chat.zig") else @import("../llm/responses.zig");
                var parser = adapter.Stream.init(arena.allocator(), .{ .protocol = proto, .model = "m", .connection = "mock" }, .{});
                try parser.feed(case.event, case.data);
                break :blk (try parser.finish()).failure;
            },
            else => unreachable,
        };
        try t.expectEqual(p.FailureKind.model, f.kind); // Even endpoint-code stream events cannot authorize fallback.
        try t.expect(!f.observed_content);
        const view = failureResult(true, f).view(41);
        try t.expectEqual(case.expected, view.status);
        try t.expectEqual(@as(usize, 0), view.text.len);
        try t.expect(failureResult(false, f).view(1).status == .idle);
    }
}

test "next suggestion accepts literal words and punctuation without a placeholder blacklist" {
    var r: p.Response = .{ .finish = .stop, .message = .{ .role = .assistant, .blocks = &.{} } };
    const max: [Text.max_bytes]u8 = @splat('x');
    for ([_][]const u8{ "[no reponses]", "[No Response]", "[no responses]", "nothing forthcoming", "null", "[...]", "Investigate the [no response] error", &max }) |candidate| {
        const wire = try std.json.Stringify.valueAlloc(std.testing.allocator, .{ .suggestion = candidate }, .{});
        defer std.testing.allocator.free(wire);
        r.message.blocks = &.{.{ .text = wire }};
        const offer = completion(.{ .success = r }, &.{}) orelse return error.MissingSuggestion;
        try std.testing.expectEqualStrings(candidate, offer.slice());
    }
    r.message.blocks = &.{.{ .text = "{\"suggestion\":\"\\u005b\\u754c] Next?\"}" }};
    const decoded = completion(.{ .success = r }, &.{}) orelse return error.MissingSuggestion;
    try std.testing.expectEqualStrings("[界] Next?", decoded.slice());
}

test "next suggestion survives parent destruction with own custom route proxy and auth" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(t.io, &path)];
    const w = blk: {
        const fixture = "{\"llm\":{\"default\":\"mock/custom/raw\",\"providers\":{\"mock\":{\"base_url\":\"https://custom.invalid/v1\",\"api_key\":\"fixture-key\",\"models\":{\"custom/raw\":{\"protocol\":\"chat\",\"context_tokens\":8192}}}}}}";
        var c = try cfg.parse(t.allocator, fixture);
        defer cfg.release(&c);
        c.value.proxy = .{ .address = "proxy.invalid", .port = 2345, .models = &.{"mock/custom/raw"} };
        var root = try @import("../platform/filesystem.zig").Root.open(t.allocator, t.io, home);
        defer root.deinit();
        var journal = try Journal.init(t.allocator, &root, "fixture-key");
        defer journal.deinit();
        try journal.rememberKey("old-credential");
        var client = try http.Client.init(t.allocator, t.io, &c.value, "fixture-key");
        defer client.deinit();
        try t.expectError(error.SensitiveSuggestionInput, Work.create(t.allocator, &client, .chat, &journal, .{}, "old-credential", "answer", .{}));
        try t.expectError(error.SensitiveSuggestionInput, Work.create(t.allocator, &client, .chat, &journal, .{}, @as([user_limit - 3]u8, @splat('u')) ++ "fixture-key", "answer", .{}));
        try t.expectError(error.SensitiveSuggestionInput, Work.create(t.allocator, &client, .chat, &journal, .{}, "user", "old-credential" ++ @as([answer_limit - 3]u8, @splat('a')), .{}));
        try t.expectError(error.InvalidSuggestionInput, Work.create(t.allocator, &client, .chat, &journal, .{}, "user", "\u{202e}" ++ @as([answer_limit - 2]u8, @splat('a')), .{}));
        try t.expectError(error.InvalidSuggestionInput, Work.create(t.allocator, &client, .chat, &journal, .{}, "user", "\xff" ++ @as([answer_limit]u8, @splat('a')), .{}));
        // The omitted middle is still subject to full-input screening.
        const flank: [answer_limit / 2]u8 = @splat('x');
        try t.expectError(error.SensitiveSuggestionInput, Work.create(t.allocator, &client, .chat, &journal, .{}, "user", flank ++ "old-credential" ++ flank, .{}));
        try t.expectError(error.InvalidSuggestionInput, Work.create(t.allocator, &client, .chat, &journal, .{}, "user", flank ++ "\u{202e}" ++ flank, .{}));
        try t.expectError(error.SensitiveSuggestionInput, Work.create(t.allocator, &client, .chat, &journal, .{}, @as([user_limit - 5]u8, @splat(' ')) ++ "Authorization: Basic private", "answer", .{}));
        break :blk try Work.create(t.allocator, &client, .chat, &journal, .{}, "check task-runner disk-usage", "RESULT界" ++ @as([answer_limit / 2]u8, @splat('a')) ++ "OMIT-MIDDLE" ++ @as([answer_limit / 2]u8, @splat('b')) ++ " TODO!", .{});
    };
    defer w.destroy();
    try t.expectEqualStrings("custom/raw", w.client.config.model.name);
    try t.expectEqualStrings("https://custom.invalid/v1", w.client.config.provider.base_url);
    try t.expectEqualStrings("Bearer fixture-key", w.client.authorization);
    try t.expectEqualStrings("http://proxy.invalid:2345", w.client.route.proxy_url.?);
    try t.expect(w.client.retry_delays_ms.len == 1);
    try t.expectEqual(@as(u32, 8_000), w.config.limits.request_timeout_ms);
    try t.expectEqual(@as(?u32, 64 * 1024), w.client.response_body_limit);
    try t.expect(std.mem.find(u8, w.wire, "RESULT界") != null);
    try t.expect(std.mem.find(u8, w.wire, "OMIT-MIDDLE") == null);
    try t.expect(std.mem.find(u8, w.wire, " TODO!") != null);
    var cancel: p.Cancellation = .{};
    cancel.cancel();
    try t.expect(w.run(&cancel) == .idle);
    try t.expect(w.run(&.{}) == .idle); // Already used, no HTTP.
    // Cancellation before admission never initializes the in-process pool;
    // destroy above must still release the privately owned route and auth.
    // Unreaped-child retention remains tested on actual auxiliary process transports.
    try t.expect(w.client.transport.pool == null);
}

test "next suggestion snapshots usable Codex credentials without OAuth refresh" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(t.io, &path)];
    const token = "fixture.eyJodHRwczovL2FwaS5vcGVuYWkuY29tL2F1dGgiOnsiY2hhdGdwdF9hY2NvdW50X2lkIjoiZml4dHVyZS1hY2NvdW50In19.sig";
    const token_b = "fixture.eyJodHRwczovL2FwaS5vcGVuYWkuY29tL2F1dGgiOnsiY2hhdGdwdF9hY2NvdW50X2lkIjoiZml4dHVyZS1hY2NvdW50LWIifX0.sig";
    const fixture = struct {
        fn config(comptime access: []const u8) []const u8 {
            return "{\"llm\":{\"default\":\"cx/m\",\"providers\":{\"cx\":{\"base_url\":\"https://chatgpt.com/backend-api/codex\",\"kind\":\"openai_codex\",\"codex_oauth\":{\"access_token\":\"" ++ access ++ "\",\"refresh_token\":\"refresh-canary\",\"expires_at_ms\":4102444800000},\"models\":{\"m\":{\"protocol\":\"responses\",\"context_tokens\":8192}}}}}}";
        }
    };
    const w = blk: {
        var env = std.process.Environ.Map.init(t.allocator);
        defer env.deinit();
        const manager = try @import("codex_oauth.zig").Manager.init(t.allocator, t.io, home, &env);
        defer manager.deinit();
        try manager.store.root.writeMode(cfg.file_name, fixture.config(token), false, 0o600);
        var c = try manager.store.loadExisting();
        defer cfg.release(&c);
        var client = try http.Client.initCodexWithEnv(t.allocator, t.io, &c.value, manager.source(), &env);
        defer client.deinit();
        var journal = try Journal.init(t.allocator, &manager.store.root, "");
        defer journal.deinit();
        try t.expectError(error.SuggestionUnavailable, Work.create(t.allocator, &client, .responses, &journal, .{ .provider = c.value.provider }, "question", "answer", .{}));
        // The App was initialized on A; the primary source actually acquires B.
        try manager.store.root.writeMode(cfg.file_name, fixture.config(token_b), true, 0o600);
        var used = try client.codex_source.?.acquire(t.allocator, "cx", null, 1000);
        defer used.deinit(t.allocator);
        const b = http.accountDigest(used.account_id);
        client.codex_turn = .{};
        client.codex_turn.?.record(b, .tool_calls);
        var latest_b = try manager.store.loadExisting();
        defer cfg.release(&latest_b);
        try t.expectError(error.SuggestionUnavailable, Work.create(t.allocator, &client, .responses, &journal, .{ .provider = latest_b.value.provider }, "question", "answer", .{}));
        client.codex_turn.?.record(b, .stop);
        try manager.store.root.writeMode(cfg.file_name, fixture.config(token), true, 0o600);
        var latest_a = try manager.store.loadExisting();
        defer cfg.release(&latest_a);
        try t.expectError(error.SuggestionUnavailable, Work.create(t.allocator, &client, .responses, &journal, .{ .provider = latest_a.value.provider }, "question", "answer", .{}));
        try t.expectError(error.SuggestionChannelUnavailable, Work.createSelected(t.allocator, &client, &latest_a.value, &env, &journal, "question", "answer", .{}));
        const same_account = try Work.createSelected(t.allocator, &client, &latest_b.value, &env, &journal, "question", "answer", .{});
        same_account.destroy();
        try manager.store.root.writeMode(cfg.file_name, fixture.config(token_b), true, 0o600);
        // Switching away and back inside a single successful primary turn is ambiguous.
        client.codex_turn.?.record(http.accountDigest("fixture-account"), .tool_calls);
        client.codex_turn.?.record(b, .stop);
        try t.expectError(error.SuggestionUnavailable, Work.create(t.allocator, &client, .responses, &journal, .{ .provider = latest_b.value.provider }, "question", "answer", .{}));
        try t.expectError(error.SuggestionChannelUnavailable, Work.createSelected(t.allocator, &client, &latest_b.value, &env, &journal, "question", "answer", .{}));
        client.codex_turn = .{}; // New prompt, same App initialized on A.
        client.codex_turn.?.record(b, .stop);
        try t.expectError(error.SensitiveSuggestionInput, Work.create(t.allocator, &client, .responses, &journal, .{ .provider = latest_b.value.provider }, "refresh-canary", "answer", .{}));
        // Explicit Codex target from a plain-key primary: authorize only that
        // target's existing token. No primary Codex manager/proof or OAuth refresh.
        const plain: cfg.Config = .{ .provider = .{ .base_url = "https://primary.invalid" }, .selected_provider = "primary", .model = .{ .name = "root", .protocol = .chat, .context_tokens = 8192 } };
        var primary = try http.Client.initWithEnv(t.allocator, t.io, &plain, "other-fixture-key", &env);
        defer primary.deinit();
        var target = try manager.store.loadExisting();
        defer cfg.release(&target);
        const selected = try Work.createSelected(t.allocator, &primary, &target.value, &env, &journal, "question", "answer", .{});
        defer selected.destroy();
        try t.expect(selected.explicit and selected.client.retry_delays_ms.len == 1);
        try t.expectEqual(p.WireCodec.codex_responses, selected.codec);
        var used_target = try selected.client.codex_source.?.acquire(t.allocator, "cx", null, 1000);
        defer used_target.deinit(t.allocator);
        try t.expectEqualStrings(token_b, used_target.access_token);
        try t.expectEqualStrings("fixture-account-b", used_target.account_id);
        try t.expectError(error.SuggestionUnavailable, selected.client.codex_source.?.acquire(t.allocator, "other", null, 1000));
        try t.expectError(error.SensitiveSuggestionInput, Work.createSelected(t.allocator, &primary, &target.value, &env, &journal, "question", "refresh-canary", .{}));
        target.value.provider.codex_oauth.?.expires_at_ms = 1;
        try t.expectError(error.SuggestionChannelUnavailable, Work.createSelected(t.allocator, &primary, &target.value, &env, &journal, "question", "answer", .{}));
        break :blk try Work.create(t.allocator, &client, .responses, &journal, .{ .provider = latest_b.value.provider }, "question", "answer", .{});
    };
    defer w.destroy();
    try t.expectEqual(p.WireCodec.codex_responses, w.codec);
    var auth_value = try w.client.codex_source.?.acquire(t.allocator, "cx", null, 1000);
    defer auth_value.deinit(t.allocator);
    try t.expect(w.client.codex_turn == null);
    try t.expectEqualStrings(token_b, auth_value.access_token);
    try t.expectEqualStrings("fixture-account-b", auth_value.account_id);
    try t.expect(auth_value.redaction_refresh_token == null);
    w.codex.?.expires = 1;
    try t.expectError(error.SuggestionUnavailable, w.client.codex_source.?.acquire(t.allocator, "cx", null, 1000));
}

test "next suggestion explains only final typed outcomes without exposing content" {
    const t = std.testing;
    for ([_]struct { raw: []const u8, reason: suggestion.Diagnostic }{
        .{ .raw = "  {\"suggestion\": null} ", .reason = .no_follow_up },
        .{ .raw = " \n", .reason = .empty_response },
        .{ .raw = "{\"suggestion\":null,\"extra\":1}", .reason = .invalid_format },
        .{ .raw = "{\"suggestion\":\"private canary\"}", .reason = .filtered },
    }) |case| {
        const result = outcomeResult(false, .{ .success = .{ .finish = .stop, .message = .{ .role = .assistant, .blocks = &.{.{ .text = case.raw }} } } }, &.{"canary"});
        const view = result.view(9);
        try t.expectEqual(case.reason, view.diagnostic.?);
        try t.expect(view.present() and view.status == .idle and view.text.len == 0);
    }
    try t.expectEqual(suggestion.Diagnostic.timeout, failureResult(true, .{ .kind = .timeout, .message = "private" }).skipped);
    try t.expectEqual(suggestion.Diagnostic.request_failed, failureResult(false, .{ .kind = .transport, .message = "timeout" }).skipped);
    try t.expect(!failureResult(true, .{ .kind = .canceled, .message = "private" }).view(9).present());
}
