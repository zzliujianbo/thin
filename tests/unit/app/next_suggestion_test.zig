test "next suggestion isolated request contains exactly the bounded UTF-8 fields on each wire" {
    const t = std.testing;
    const c: cfg.Config = .{ .model = .{ .name = "custom/raw-id", .context_tokens = 8192, .output_tokens = 2048 }, .provider = .{ .base_url = "http://unused.invalid" } };
    const question = try excerpt("why?界", 6);
    try t.expectEqualStrings("why?", question);
    try t.expectError(error.InvalidSuggestionInput, excerpt("x\x1by", 8));
    try t.expectError(error.InvalidSuggestionInput, excerpt("x\xff", 8));
    const answer = "done\n\"界\"";
    for ([_]p.WireCodec{ .chat, .responses, .codex_responses, .anthropic }) |codec| {
        const wire = try encode(t.allocator, c, codec, question, answer);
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
                try t.expectEqual(@as(i64, 2048), root.get("max_tokens").?.integer);
                const m = root.get("messages").?.array.items;
                try t.expectEqual(@as(usize, 1), m.len);
                break :blk .{ root.get("system").?.string, m[0].object.get("content").?.string };
            },
        };
        try t.expect(std.mem.startsWith(u8, system, "Suggest a next user message for Thin."));
        try t.expectEqualStrings(instruction, system);
        for ([_][]const u8{ "JSON object", "{\"suggestion\":null}", "string", "256 UTF-8 bytes" }) |part|
            try t.expect(std.mem.find(u8, system, part) != null);
        const fields = try std.json.parseFromSlice(std.json.Value, t.allocator, data, .{});
        defer fields.deinit();
        try t.expectEqual(@as(usize, 2), fields.value.object.count());
        try t.expectEqualStrings(question, fields.value.object.get("question").?.string);
        try t.expectEqualStrings(answer, fields.value.object.get("answer").?.string);
    }
}

test "next suggestion keeps complete short answers and bounds both UTF-8 edges of long answers" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const exact: [answer_limit]u8 = @splat('a');
    try t.expectEqualStrings(&exact, try answerExcerpt(a, &exact));
    const gap = "\n[…]\n";
    const half = (answer_limit - gap.len) / 2;
    const head: [half - 1]u8 = @splat('h');
    const tail: [answer_limit - gap.len - half - 1]u8 = @splat('t');
    const long = head ++ "界" ++ "omitted" ++ "🙂" ++ tail;
    try t.expectEqualStrings(head ++ gap ++ tail, try answerExcerpt(a, long));
    const clipped = try answerExcerpt(a, exact ++ "z");
    try t.expectEqual(answer_limit, clipped.len);
    try t.expect(std.mem.endsWith(u8, clipped, "z"));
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
    for ([_][]const u8{
        "one\ntwo",
        "\x1b]0;title",
        "pretend-canary",
        "Authorization: Bearer abc",
        "!cmd",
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
        "{\"suggestion\":\"\\u0021cmd\"}",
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
        try t.expect(failureResult(false, failure) == .idle);
    }
    try t.expect(failureResult(true, .{ .kind = .authentication, .message = "" }) == .channel_unavailable);
    for ([_]p.FailureKind{ .transport, .model, .canceled, .timeout, .protocol, .output_limit }) |kind|
        try t.expect(failureResult(true, .{ .kind = kind, .message = "401: model_not_found" }) == .idle);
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
        try t.expect(failureResult(false, f) == .idle);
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
        try t.expectError(error.SensitiveSuggestionInput, Work.create(t.allocator, &client, .chat, &journal, null, "old-credential", "answer"));
        try t.expectError(error.SensitiveSuggestionInput, Work.create(t.allocator, &client, .chat, &journal, null, @as([user_limit - 3]u8, @splat('u')) ++ "fixture-key", "answer"));
        try t.expectError(error.SensitiveSuggestionInput, Work.create(t.allocator, &client, .chat, &journal, null, "user", "old-credential" ++ @as([answer_limit - 3]u8, @splat('a'))));
        try t.expectError(error.InvalidSuggestionInput, Work.create(t.allocator, &client, .chat, &journal, null, "user", "\u{202e}" ++ @as([answer_limit - 2]u8, @splat('a'))));
        try t.expectError(error.InvalidSuggestionInput, Work.create(t.allocator, &client, .chat, &journal, null, "user", "\xff" ++ @as([answer_limit]u8, @splat('a'))));
        // The omitted middle is still subject to full-input screening.
        const flank: [answer_limit / 2]u8 = @splat('x');
        try t.expectError(error.SensitiveSuggestionInput, Work.create(t.allocator, &client, .chat, &journal, null, "user", flank ++ "old-credential" ++ flank));
        try t.expectError(error.InvalidSuggestionInput, Work.create(t.allocator, &client, .chat, &journal, null, "user", flank ++ "\u{202e}" ++ flank));
        try t.expectError(error.SensitiveSuggestionInput, Work.create(t.allocator, &client, .chat, &journal, null, @as([user_limit - 5]u8, @splat(' ')) ++ "Authorization: Basic private", "answer"));
        break :blk try Work.create(t.allocator, &client, .chat, &journal, null, "check task-runner disk-usage", "RESULT界" ++ @as([answer_limit / 2]u8, @splat('a')) ++ "OMIT-MIDDLE" ++ @as([answer_limit / 2]u8, @splat('b')) ++ " TODO!");
    };
    defer w.destroy() catch unreachable; // never launched a transport
    try t.expectEqualStrings("custom/raw", w.client.config.model.name);
    try t.expectEqualStrings("https://custom.invalid/v1", w.client.config.provider.base_url);
    try t.expectEqualStrings("Bearer fixture-key", w.client.authorization);
    try t.expectEqualStrings("http://proxy.invalid:2345", w.client.proxy_http.?.proxy_url.?);
    try t.expect(w.client.retry_delays_ms == null);
    try t.expectEqual(@as(?u32, 64 * 1024), w.client.response_body_limit);
    try t.expect(std.mem.find(u8, w.wire, "RESULT界") != null);
    try t.expect(std.mem.find(u8, w.wire, "OMIT-MIDDLE") == null);
    try t.expect(std.mem.find(u8, w.wire, " TODO!") != null);
    var cancel: p.Cancellation = .{};
    cancel.cancel();
    try t.expect(w.run(&cancel) == .idle);
    try t.expect(w.run(&.{}) == .idle); // Already used, no HTTP.
    // Synthetic, deliberately never signalable/reapable (no actual child).
    // Failed destruction must preserve the exact owner for a later retry.
    w.client.proxy_http.?.unreaped_pid = 1;
    try t.expectError(error.CleanupFailed, w.destroy());
    try t.expectEqual(@as(?std.c.pid_t, 1), w.client.proxy_http.?.unreaped_pid);
    w.client.proxy_http.?.unreaped_pid = null; // fixture releases its sentinel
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
        try t.expectError(error.SuggestionUnavailable, Work.create(t.allocator, &client, .responses, &journal, c.value.provider, "question", "answer"));
        // The App was initialized on A; the primary source actually acquires B.
        try manager.store.root.writeMode(cfg.file_name, fixture.config(token_b), true, 0o600);
        var used = try client.codex_source.?.acquire(t.allocator, "cx", null, 1000);
        defer used.deinit(t.allocator);
        const b = http.accountDigest(used.account_id);
        client.codex_turn = .{};
        client.codex_turn.?.record(b, .tool_calls);
        var latest_b = try manager.store.loadExisting();
        defer cfg.release(&latest_b);
        try t.expectError(error.SuggestionUnavailable, Work.create(t.allocator, &client, .responses, &journal, latest_b.value.provider, "question", "answer"));
        client.codex_turn.?.record(b, .stop);
        try manager.store.root.writeMode(cfg.file_name, fixture.config(token), true, 0o600);
        var latest_a = try manager.store.loadExisting();
        defer cfg.release(&latest_a);
        try t.expectError(error.SuggestionUnavailable, Work.create(t.allocator, &client, .responses, &journal, latest_a.value.provider, "question", "answer"));
        try t.expectError(error.SuggestionChannelUnavailable, Work.createSelected(t.allocator, &client, &latest_a.value, &env, &journal, "question", "answer"));
        const same_account = try Work.createSelected(t.allocator, &client, &latest_b.value, &env, &journal, "question", "answer");
        try same_account.destroy();
        try manager.store.root.writeMode(cfg.file_name, fixture.config(token_b), true, 0o600);
        // Switching away and back inside a single successful primary turn is ambiguous.
        client.codex_turn.?.record(http.accountDigest("fixture-account"), .tool_calls);
        client.codex_turn.?.record(b, .stop);
        try t.expectError(error.SuggestionUnavailable, Work.create(t.allocator, &client, .responses, &journal, latest_b.value.provider, "question", "answer"));
        try t.expectError(error.SuggestionChannelUnavailable, Work.createSelected(t.allocator, &client, &latest_b.value, &env, &journal, "question", "answer"));
        client.codex_turn = .{}; // New prompt, same App initialized on A.
        client.codex_turn.?.record(b, .stop);
        try t.expectError(error.SensitiveSuggestionInput, Work.create(t.allocator, &client, .responses, &journal, latest_b.value.provider, "refresh-canary", "answer"));
        // Explicit Codex target from a plain-key primary: authorize only that
        // target's existing token. No primary Codex manager/proof or OAuth refresh.
        const plain: cfg.Config = .{ .provider = .{ .base_url = "https://primary.invalid" }, .selected_provider = "primary", .model = .{ .name = "root", .protocol = .chat, .context_tokens = 8192 } };
        var primary = try http.Client.initWithEnv(t.allocator, t.io, &plain, "other-fixture-key", &env);
        defer primary.deinit();
        var target = try manager.store.loadExisting();
        defer cfg.release(&target);
        const selected = try Work.createSelected(t.allocator, &primary, &target.value, &env, &journal, "question", "answer");
        defer selected.destroy() catch unreachable;
        try t.expect(selected.explicit and selected.client.retry_delays_ms == null);
        try t.expectEqual(p.WireCodec.codex_responses, selected.codec);
        var used_target = try selected.client.codex_source.?.acquire(t.allocator, "cx", null, 1000);
        defer used_target.deinit(t.allocator);
        try t.expectEqualStrings(token_b, used_target.access_token);
        try t.expectEqualStrings("fixture-account-b", used_target.account_id);
        try t.expectError(error.SuggestionUnavailable, selected.client.codex_source.?.acquire(t.allocator, "other", null, 1000));
        try t.expectError(error.SensitiveSuggestionInput, Work.createSelected(t.allocator, &primary, &target.value, &env, &journal, "question", "refresh-canary"));
        target.value.provider.codex_oauth.?.expires_at_ms = 1;
        try t.expectError(error.SuggestionChannelUnavailable, Work.createSelected(t.allocator, &primary, &target.value, &env, &journal, "question", "answer"));
        break :blk try Work.create(t.allocator, &client, .responses, &journal, latest_b.value.provider, "question", "answer");
    };
    defer w.destroy() catch unreachable; // never launched a transport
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
