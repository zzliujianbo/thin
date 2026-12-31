test "chat output limit explicit reasoning cap preserves usage and requires DONE" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]bool{ false, true }) |done| {
        var s = Stream.init(a, test_support.chat_scope, .{});
        try s.feed("", "{\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"plan\"},\"finish_reason\":\"length\"}],\"usage\":{\"completion_tokens\":4096,\"completion_tokens_details\":{\"reasoning_tokens\":4096}}}");
        if (!done) {
            try std.testing.expectError(error.TruncatedStream, s.finish());
            continue;
        }
        try s.feed("", "[DONE]");
        const f = (try s.finish()).failure;
        try std.testing.expectEqual(p.FailureKind.output_limit, f.kind);
        try std.testing.expect(f.observed_content);
        try std.testing.expectEqual(@as(?u64, 4096), f.usage.output_tokens);
        try std.testing.expectEqual(@as(?u64, 4096), f.usage.reasoning_tokens);
        try std.testing.expect(f.raw_usage_json != null);
        try std.testing.expectError(error.InvalidStreamState, s.finish());
    }
}
test "chat output limit partial tools never commit and counters do not imply cap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = Stream.init(a, test_support.chat_scope, .{});
    try s.feed("", "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"x\",\"function\":{\"name\":\"f\",\"arguments\":\"{\"}}]},\"finish_reason\":\"length\"}]}");
    try s.feed("", "[DONE]");
    try std.testing.expectEqual(p.FailureKind.output_limit, (try s.finish()).failure.kind);
    for ([_][]const u8{ "stop", "content_filter" }) |reason| {
        s = Stream.init(a, test_support.chat_scope, .{});
        try s.feed("", try std.fmt.allocPrint(a, "{{\"choices\":[{{\"index\":0,\"delta\":{{\"content\":\"text\"}},\"finish_reason\":\"{s}\"}}],\"usage\":{{\"completion_tokens\":4096,\"completion_tokens_details\":{{\"reasoning_tokens\":4096}}}}}}", .{reason}));
        try s.feed("", "[DONE]");
        const out = try s.finish();
        if (c.eq(reason, "stop")) try std.testing.expect(out == .success) else try std.testing.expectEqual(p.FailureKind.model, out.failure.kind);
    }
    s = Stream.init(a, test_support.chat_scope, .{});
    try s.feed("", "{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"length\"}]}");
    try std.testing.expectError(error.InvalidStreamState, s.feed("", "{\"choices\":[{\"index\":0,\"delta\":{}}]}"));
    try std.testing.expectError(error.InvalidStreamState, s.finish());
}
test "chat delivers phase text before tool previews within the same delta in either field order" {
    const Capture = struct {
        text: bool = false,
        tool: bool = false,
        fn emit(ctx: ?*anyopaque, event: p.ModelEvent) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            switch (event) {
                .text_delta => |text| {
                    try std.testing.expectEqualStrings("Next phase", text);
                    self.text = true;
                },
                .tool_delta => {
                    try std.testing.expect(self.text);
                    self.tool = true;
                },
                else => {},
            }
        }
    };
    const text = "\"content\":\"Next phase\"";
    const calls = "\"tool_calls\":[{\"index\":0,\"id\":\"x\",\"function\":{\"name\":\"bash\",\"arguments\":\"{}\"}}]";
    for ([_][]const u8{ calls ++ "," ++ text, text ++ "," ++ calls }) |fields| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var capture: Capture = .{};
        var stream = Stream.init(arena.allocator(), test_support.chat_scope, .{ .context = &capture, .emit_fn = Capture.emit });
        const frame = try std.mem.concat(arena.allocator(), u8, &.{ "{\"choices\":[{\"index\":0,\"delta\":{", fields, "},\"finish_reason\":\"tool_calls\"}]}" });
        try stream.feed("", frame);
        try stream.feed("", "[DONE]");
        const blocks = (try stream.finish()).success.message.blocks;
        try std.testing.expect(capture.tool and blocks.len == 2 and blocks[0] == .text and blocks[1] == .tool_call);
    }
}

test "chat write preview recognizes split names before arguments and revokes changed names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var recorder = test_support.Recorder{};
    var stream = Stream.init(arena.allocator(), test_support.chat_scope, recorder.sink());
    try stream.feed("", "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"write-0\",\"function\":{\"name\":\"write_\"}}]}}]}");
    try std.testing.expect(!recorder.preview_write);
    try stream.feed("", "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"file\"}}]}}]}");
    try std.testing.expect(recorder.preview_write);
    try std.testing.expectEqual(@as(usize, 0), recorder.preview_bytes);
    try stream.feed("", "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"{}\"}}]}}]}");
    try std.testing.expect(recorder.preview_write);
    try std.testing.expectEqual(@as(usize, 2), recorder.preview_bytes);
    try stream.feed("", "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"_other\"}}]}}]}");
    try std.testing.expect(!recorder.preview_write);
    try std.testing.expectEqual(@as(usize, 2), recorder.preview_bytes);
}
test "chat refusal chunks are visible text and retain native replay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const Capture = struct {
        text: std.ArrayList(u8) = .empty,
        a: std.mem.Allocator,
        fn emit(ctx: ?*anyopaque, event: p.ModelEvent) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            switch (event) {
                .text_delta => |text| try self.text.appendSlice(self.a, text),
                else => return error.UnexpectedEvent,
            }
        }
    };
    var capture = Capture{ .a = arena.allocator() };
    var stream = Stream.init(arena.allocator(), test_support.chat_scope, .{ .context = &capture, .emit_fn = Capture.emit });
    try stream.feed("", "{\"choices\":[{\"index\":0,\"delta\":{\"refusal\":\"Cannot \"}}]}");
    try std.testing.expect(stream.observedContent());
    try stream.feed("", "{\"choices\":[{\"index\":0,\"delta\":{\"refusal\":\"help.\"}}]}");
    try std.testing.expectEqualStrings("Cannot help.", capture.text.items);
    try stream.feed("", "{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}");
    try stream.feed("", "[DONE]");
    const response = (try stream.finish()).success;
    try std.testing.expect(response.finish == .stop);
    try std.testing.expect(response.refused);
    try std.testing.expect(!response.unsupported_output);
    try std.testing.expectEqual(@as(usize, 1), response.message.blocks.len);
    try std.testing.expectEqualStrings("Cannot help.", response.message.blocks[0].text);
    try std.testing.expect(response.message.replay.?.retain_turn);
    const native = try j.parse(arena.allocator(), response.message.replay.?.json);
    try std.testing.expectEqualStrings("Cannot help.", j.get(native, "refusal").?.string);
    try std.testing.expect(j.get(native, "content").? == .null);
    var req = test_support.request(.chat);
    req.messages = &.{response.message};
    try test_support.contains(try encode(arena.allocator(), req), "\"refusal\":\"Cannot help.\"");
}
test "chat nullable refusal does not reject an ordinary answer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var stream = Stream.init(arena.allocator(), test_support.chat_scope, .{});
    try stream.feed("", "{\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"hello\",\"refusal\":null},\"finish_reason\":\"stop\"}]}");
    try stream.feed("", "[DONE]");
    const response = (try stream.finish()).success;
    try std.testing.expectEqualStrings("hello", response.message.blocks[0].text);
}
test "chat normalized safety flags retain legacy call and vendor metadata" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "null", "[]", "{}", "[1]", "\"legacy\"" }, 0..) |legacy, i| {
        var stream = Stream.init(a, test_support.chat_scope, .{});
        try stream.feed("", try std.fmt.allocPrint(a, "{{\"choices\":[{{\"index\":0,\"delta\":{{\"content\":\"ok\",\"function_call\":{s},\"vendor\":{{\"x\":1}}}},\"finish_reason\":\"stop\"}}]}}", .{legacy}));
        try stream.feed("", "[DONE]");
        const response = (try stream.finish()).success;
        try std.testing.expectEqual(i >= 2, response.unsupported_output);
        try std.testing.expect(!response.refused);
        try std.testing.expectEqualStrings("ok", response.message.blocks[0].text);
        const native = try j.parse(a, response.message.replay.?.json);
        try std.testing.expect(j.get(native, "vendor") != null);
        if (i != 0) try std.testing.expect(j.get(native, "function_call") != null);
        try std.testing.expect(response.message.replay.?.retain_turn);
    }
    var empty = Stream.init(a, test_support.chat_scope, .{});
    try empty.feed("", "{\"choices\":[{\"index\":0,\"delta\":{\"refusal\":\"\"},\"finish_reason\":\"stop\"}]}");
    try empty.feed("", "[DONE]");
    try std.testing.expect((try empty.finish()).success.refused);
}
test "chat non-string refusal fails closed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "{}", "[]", "true", "42" }) |value| {
        var stream = Stream.init(arena.allocator(), test_support.chat_scope, .{});
        const data = try std.fmt.allocPrint(arena.allocator(), "{{\"choices\":[{{\"index\":0,\"delta\":{{\"refusal\":{s}}}}}]}}", .{value});
        try std.testing.expectError(error.InvalidEvent, stream.feed("", data));
        try std.testing.expectError(error.InvalidStreamState, stream.finish());
    }
}
test "chat usage snapshots do not lock content and survive model failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var recorder: test_support.Recorder = .{};
    var s = Stream.init(arena.allocator(), test_support.chat_scope, recorder.sink());
    try s.feed("", "{\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":2}}");
    try s.feed("", "{\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":4}}");
    try std.testing.expect(!s.observedContent());
    try std.testing.expectEqual(@as(usize, 2), recorder.snapshots);
    try std.testing.expectEqual(@as(?u64, 14), recorder.usage.total());
    try s.feed("", "{\"error\":{\"message\":\"do not echo\"},\"usage\":{\"completion_tokens\":5}}");
    const failure = (try s.finish()).failure;
    try std.testing.expectEqual(@as(?u64, 15), failure.usage.total());
    try std.testing.expect(failure.raw_usage_json != null);
    try std.testing.expectEqual(@as(usize, 0), recorder.drafts);
}
test "chat finish sentinel bounds replay and history association guards" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var no_reason = Stream.init(a, test_support.chat_scope, .{});
    try no_reason.feed("", "[DONE]");
    try std.testing.expectError(error.TruncatedStream, no_reason.finish());
    var wrong_id = Stream.init(a, test_support.chat_scope, .{});
    try wrong_id.feed("", "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"a\"}]}}]}");
    try std.testing.expectError(error.InconsistentToolId, wrong_id.feed("", "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"b\"}]}}]}"));
    var req = test_support.request(.chat);
    req.messages = &.{.{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "missing", .text = "result" } }} }};
    try std.testing.expectError(error.UnmatchedToolResult, encode(a, req));
    req.messages = &.{.{ .role = .assistant, .blocks = &.{}, .replay = .{ .scope = test_support.chat_scope, .json = "{\"role\":\"system\",\"content\":\"not an assistant\"}" } }};
    try std.testing.expectError(error.InvalidReplay, encode(a, req));
    req.messages = &.{};
    const first = try j.parse(a, try encode(a, req));
    req.messages = &.{.{ .role = .user, .blocks = &.{.{ .text = "new turn" }} }};
    const second = try j.parse(a, try encode(a, req));
    try std.testing.expectEqualStrings(try j.encode(a, j.get(first, "messages").?.array.items[0]), try j.encode(a, j.get(second, "messages").?.array.items[0]));
    try std.testing.expectEqualStrings(try j.encode(a, j.get(first, "tools").?), try j.encode(a, j.get(second, "tools").?));
}
test "thinking actual chat standard and deepseek mapping" {
    const thinking = @import("../core/thinking.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var req = test_support.request(.chat);
    const cases = [_]struct { model: []const u8, effort: ?[]const u8, expected: ?[]const u8, enabled: ?bool }{
        .{ .model = "deepseek-flash", .effort = null, .expected = null, .enabled = null },
        .{ .model = "deepseek-flash", .effort = "off", .expected = null, .enabled = false },
        .{ .model = "deepseek-flash", .effort = "medium", .expected = "high", .enabled = true },
        .{ .model = "deepseek-v4-pro", .effort = "max", .expected = "max", .enabled = true },
    };
    for (cases) |case| {
        const cap = thinking.resolve("https://api.deepseek.com", case.model, .{ .format = .deepseek, .map = .{ .off = "off", .high = "high", .max = "max" } });
        const wire = cap.wire(case.effort);
        req.reasoning_effort = wire.effort;
        req.thinking = wire.thinking;
        req.reasoning_format = cap.format;
        const v = try j.parse(a, try encode(a, req));
        if (case.expected) |expected| try std.testing.expectEqualStrings(expected, try c.text(v, "reasoning_effort")) else try std.testing.expect(j.get(v, "reasoning_effort") == null);
        if (case.enabled) |enabled| try std.testing.expectEqualStrings(if (enabled) "enabled" else "disabled", try c.text(j.get(v, "thinking").?, "type")) else try std.testing.expect(j.get(v, "thinking") == null);
    }
    const cap = thinking.resolve("https://api.openai.com/v1", "gpt-5.2", .{ .map = .{ .off = "none", .high = "high" } });
    req.reasoning_effort = cap.wire("off").effort;
    req.thinking = null;
    req.reasoning_format = cap.format;
    try std.testing.expectEqualStrings("none", try c.text(try j.parse(a, try encode(a, req)), "reasoning_effort"));
    const custom = thinking.resolve("https://proxy", "custom", .{ .map = .{ .high = "custom-wire" } });
    req.reasoning_effort = custom.wire("low").effort;
    try std.testing.expectEqualStrings("custom-wire", try c.text(try j.parse(a, try encode(a, req)), "reasoning_effort"));
}
test "OpenRouter Chat requests plain output without selecting effort for normal and summary wire" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var req = test_support.request(.chat);
    req.scope.connection = "https://openrouter.ai/api/v1/";
    req.scope.model = "deepseek/example";
    req.messages = &.{.{ .role = .user, .blocks = &.{.{ .text = "hello" }} }};
    for ([_]p.Purpose{ .normal, .summary }) |purpose| {
        req.purpose = purpose;
        const v = try j.parse(a, try encode(a, req));
        try std.testing.expectEqualStrings("deepseek/example", try c.text(v, "model"));
        const reasoning = j.get(v, "reasoning") orelse return error.MissingReasoningExclusion;
        try std.testing.expect(c.onlyKeys(reasoning, &.{"exclude"}) and j.get(reasoning, "exclude").?.bool);
        inline for (.{ "thinking", "reasoning_effort", "include_reasoning" }) |key| try std.testing.expect(j.get(v, key) == null);
        for ([_][]const u8{ "off", "high" }) |effort| {
            var selected = req;
            selected.reasoning_effort = effort;
            try std.testing.expectError(error.IncompatibleReasoningProtocol, encode(a, selected));
        }
        var toggled = req;
        toggled.thinking = false;
        try std.testing.expectError(error.IncompatibleReasoningProtocol, encode(a, toggled));
    }
    // An unrelated endpoint with the same raw model ID keeps its declared options.
    req.scope.connection = "https://router.invalid/api/v1";
    try std.testing.expect(j.get(try j.parse(a, try encode(a, req)), "reasoning") == null);
    req.thinking = true;
    req.reasoning_effort = "high";
    const control = try j.parse(a, try encode(a, req));
    try std.testing.expectEqualStrings("high", try c.text(control, "reasoning_effort"));
    try std.testing.expectEqualStrings("enabled", try c.text(j.get(control, "thinking").?, "type"));
}
test "OpenRouter plain Chat fails before tool commit or replay of unsupported reasoning" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scope: p.ReplayScope = .{ .connection = "https://openrouter.ai/api/v1", .model = "vendor/example", .protocol = .chat };
    const first =
        \\{"choices":[{"index":0,"delta":{"reasoning":null,"reasoning_details":[],"tool_calls":[{"id":"id","index":0,"function":{"name":"lookup","arguments":"{"}}]}}]}
    ;
    const final =
        \\{"choices":[{"index":0,"delta":{"reasoning":"","reasoning_details":null,"tool_calls":[{"index":0,"function":{"arguments":"}"}}]},"finish_reason":"tool_calls"}]}
    ;
    for ([_][]const u8{
        \\{"reasoning":"first part"}
        ,
        \\{"reasoning_details":[{"index":0,"type":"reasoning.text","text":"first part"}]}
        ,
        \\{"reasoning_details":[{"index":1,"type":"reasoning.encrypted","data":"opaque"}]}
        ,
    }) |delta| {
        var broken = Stream.init(a, scope, .{});
        try broken.feed("", first);
        const event = try std.fmt.allocPrint(a, "{{\"choices\":[{{\"index\":0,\"delta\":{s}}}]}}", .{delta});
        try t.expectError(error.UnsupportedOpenRouterReasoning, broken.feed("", event));
        // Neither a later signature fragment nor the rest of the tool can recover the turn.
        try t.expectError(error.InvalidStreamState, broken.feed("",
            \\{"choices":[{"index":0,"delta":{"reasoning_details":[{"index":0,"type":"reasoning.text","signature":"sig"}]}}]}
        ));
        try t.expectError(error.InvalidStreamState, broken.feed("", final));
        try t.expectError(error.InvalidStreamState, broken.finish());
    }
    var plain = Stream.init(a, scope, .{});
    try plain.feed("", first);
    try plain.feed("", final);
    try plain.feed("",
        \\{"choices":[{"index":0,"delta":{"role":"assistant","content":""},"finish_reason":"tool_calls","native_finish_reason":"tool_calls"}],"usage":{"completion_tokens":7}}
    );
    try plain.feed("", "[DONE]");
    var assistant = (try plain.finish()).success.message;
    var req = test_support.request(.chat);
    req.scope = scope;
    const user: p.Message = .{ .role = .user, .blocks = &.{.{ .text = "find" }} };
    const result: p.Message = .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "id", .text = "ok" } }} };
    req.messages = &.{ user, assistant, result };
    const validateWire = @import("../core/checkpoint.zig").validateRequestHistoryWire;
    _ = try validateWire(a, req);
    // Already-restored native messages also pass through the same outgoing check.
    assistant.replay.?.json =
        \\{"role":"assistant","content":null,"reasoning_details":[{"index":0,"type":"reasoning.text","signature":"partial"}],"tool_calls":[{"id":"id","type":"function","function":{"name":"lookup","arguments":"{}"}}]}
    ;
    assistant.replay.?.retain_turn = true;
    req.messages = &.{ user, assistant, result };
    try t.expectError(error.UnsupportedOpenRouterReasoning, validateWire(a, req));
}

test "chat real request stable system tools history and summary" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var req = test_support.request(.chat);
    const history = [_]p.Message{
        .{ .role = .context, .blocks = &.{.{ .text = "context data" }} },
        .{ .role = .user, .blocks = &.{.{ .text = "hello" }} },
        .{ .role = .assistant, .blocks = &.{.{ .tool_call = .{ .id = "call_a", .name = "lookup", .arguments = "{}" } }} },
        .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "call_a", .text = "result" } }} },
    };
    req.messages = &history;
    const ordinary = try encode(a, req);
    const v = try j.parse(a, ordinary);
    try std.testing.expect(j.get(v, "input") == null);
    const messages = (j.get(v, "messages").?).array.items;
    try std.testing.expectEqualStrings(req.system, try c.text(messages[0], "content"));
    try std.testing.expectEqualStrings("user", try c.text(messages[1], "role"));
    try std.testing.expectEqualStrings("call_a", try c.text(messages[4], "tool_call_id"));
    try std.testing.expect(j.get(v, "reasoning_effort") == null);
    req.purpose = .summary;
    const summary = try j.parse(a, try encode(a, req));
    try std.testing.expectEqualStrings(try j.encode(a, j.get(v, "messages").?), try j.encode(a, j.get(summary, "messages").?));
    try std.testing.expectEqualStrings(try j.encode(a, j.get(v, "tools").?), try j.encode(a, j.get(summary, "tools").?));
    try std.testing.expectEqualStrings("none", try c.text(summary, "tool_choice"));
    req.reasoning_effort = "low";
    const configured = try j.parse(a, try encode(a, req));
    try std.testing.expectEqualStrings("low", try c.text(configured, "reasoning_effort"));
}
test "chat interleaved tools reasoning native replay and late usage" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = Stream.init(a, test_support.chat_scope, .{});
    try s.feed("", "{\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"reasoning_content\":\"plan\",\"signature\":\"opaque\"}}]}");
    try s.feed("", "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"a\",\"type\":\"function\",\"function\":{\"name\":\"lookup\",\"arguments\":\"{\\\"q\\\":\"}},{\"index\":1,\"id\":\"b\",\"function\":{\"name\":\"lookup\",\"arguments\":\"{\"}}]}}]}");
    try s.feed("", "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":1,\"function\":{\"arguments\":\"}\"}},{\"index\":0,\"function\":{\"arguments\":\"1}\"}}]},\"finish_reason\":\"tool_calls\"}]}");
    try s.feed("", "{\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":4,\"total_tokens\":14,\"prompt_tokens_details\":{\"cached_tokens\":8},\"completion_tokens_details\":{\"reasoning_tokens\":2}}}");
    try s.feed("", "[DONE]");
    const out = (try s.finish()).success;
    try std.testing.expect(s.observedContent());
    try std.testing.expectEqual(@as(?u64, 14), out.usage.total());
    try std.testing.expectEqual(@as(?u64, 8), out.usage.cached_input_tokens);
    try std.testing.expectEqualStrings("plan", out.message.blocks[0].reasoning);
    try std.testing.expectEqualStrings("a", out.message.blocks[1].tool_call.id);
    try std.testing.expectEqualStrings("{\"q\":1}", out.message.blocks[1].tool_call.arguments);
    try std.testing.expectEqualStrings("b", out.message.blocks[2].tool_call.id);
    var req = test_support.request(.chat);
    req.messages = &.{out.message};
    const wire = try encode(a, req);
    try test_support.contains(wire, "opaque");
    try test_support.contains(wire, "reasoning_content");
    req.scope.connection = "different";
    try std.testing.expectError(error.ReplayScopeMismatch, encode(a, req));
}
test "Bailian Chat preserves tool IDs across empty continuation fields, reasoning and replay" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var req = test_support.request(.chat);
    req.scope = .{ .connection = ProviderId.bailian.baseUrl(), .model = "qwen-plus", .protocol = .chat };
    var recorder: test_support.Recorder = .{};
    var stream = Stream.init(a, req.scope, recorder.sink());
    try stream.feed("",
        \\{"choices":[{"index":0,"delta":{"role":"assistant","content":"","reasoning_content":"plan"},"finish_reason":null}]}
    );
    const start =
        \\{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"lookup","arguments":"{\"q\":"}}]}}]}
    ;
    const tail =
        \\{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"","type":"function","function":{"name":null,"arguments":"\"杭州\"}"}}]}}]}
    ;
    try stream.feed("", start);
    try stream.feed("", tail);
    try stream.feed("", "{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}]}");
    try stream.feed("", "{\"choices\":[],\"usage\":{\"prompt_tokens\":9,\"completion_tokens\":4,\"total_tokens\":13}}");
    try stream.feed("", "[DONE]");
    const result = (try stream.finish()).success;
    try t.expectEqual(@as(usize, 3), recorder.drafts);
    try t.expectEqual(@as(?u64, 13), result.usage.total());
    try t.expectEqualStrings("plan", result.message.blocks[0].reasoning);
    const call = result.message.blocks[1].tool_call;
    try t.expectEqualStrings("call_1", call.id);
    try t.expectEqualStrings("lookup", call.name);
    try t.expectEqualStrings("{\"q\":\"杭州\"}", call.arguments);
    req.messages = &.{
        .{ .role = .user, .blocks = &.{.{ .text = "lookup" }} },
        result.message,
        .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = call.id, .text = "found" } }} },
    };
    const body = try j.parse(a, try encode(a, req));
    try t.expectEqualStrings("qwen-plus", try c.text(body, "model"));
    try t.expect(j.get(j.get(body, "stream_options").?, "include_usage").?.bool);
    try t.expect(j.get(body, "reasoning") == null and j.get(body, "thinking") == null);
    const messages = try c.list(j.get(body, "messages").?);
    try t.expectEqualStrings("plan", try c.text(messages[2], "reasoning_content"));
    const replay = (try c.list(j.get(messages[2], "tool_calls").?))[0];
    try t.expectEqualStrings("call_1", try c.text(replay, "id"));
    try t.expectEqualStrings(call.arguments, try c.text(j.get(replay, "function").?, "arguments"));
    try t.expectEqualStrings("call_1", try c.text(messages[3], "tool_call_id"));

    var empty = Stream.init(a, req.scope, .{});
    try t.expectError(error.InvalidToolId, empty.feed("", tail));
    var conflict = Stream.init(a, req.scope, .{});
    try conflict.feed("", start);
    try t.expectError(error.InconsistentToolId, conflict.feed("", "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"different\"}]}}]}"));
    req.scope.connection = "https://dashscope.aliyuncs.com.example/compatible-mode/v1";
    var custom = Stream.init(a, req.scope, .{});
    try custom.feed("", start);
    try t.expectError(error.InvalidToolId, custom.feed("", tail));
}

test "Bailian regional and workspace streams accept interleaved argument placeholders without sharing Beijing credentials" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const start =
        \\{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"first","function":{"name":"lookup","arguments":"{"}},{"index":1,"id":"second","function":{"name":"lookup","arguments":"{\"q\":"}}]}}]}
    ;
    const tail =
        \\{"choices":[{"index":0,"delta":{"tool_calls":[{"index":1,"id":"","function":{"name":null,"arguments":"2}"}},{"index":0,"id":"","function":{"arguments":"}"}}]},"finish_reason":"tool_calls"}]}
    ;
    for ([_][]const u8{
        "https://ws-abc123.cn-beijing.maas.aliyuncs.com/compatible-mode/v1/",
        "https://ws-123.ap-southeast-1.maas.aliyuncs.com/compatible-mode/v1",
        "https://dashscope-intl.aliyuncs.com/compatible-mode/v1",
        "https://dashscope-us.aliyuncs.com/compatible-mode/v1",
        "https://cn-hongkong.dashscope.aliyuncs.com/compatible-mode/v1",
    }) |url| {
        try t.expect(ProviderId.fromUrl(url) == null);
        var stream = Stream.init(arena.allocator(), .{ .connection = url, .model = "qwen-plus", .protocol = .chat }, .{});
        try stream.feed("", start);
        try stream.feed("", tail);
        try stream.feed("", "[DONE]");
        const message = (try stream.finish()).success.message;
        try t.expectEqualStrings(url, message.replay.?.scope.connection);
        try t.expectEqualStrings("first", message.blocks[0].tool_call.id);
        try t.expectEqualStrings("{}", message.blocks[0].tool_call.arguments);
        try t.expectEqualStrings("second", message.blocks[1].tool_call.id);
        try t.expectEqualStrings("{\"q\":2}", message.blocks[1].tool_call.arguments);
    }
    for ([_][]const u8{
        "http://ws-123.cn-beijing.maas.aliyuncs.com/compatible-mode/v1",
        "https://ws-123.cn-beijing.maas.aliyuncs.com.example/compatible-mode/v1",
        "https://a.b.cn-beijing.maas.aliyuncs.com/compatible-mode/v1",
        "https://gateway.example/ws-123.cn-beijing.maas.aliyuncs.com/compatible-mode/v1",
        "https://ws-123.cn-beijing.maas.aliyuncs.com/other/compatible-mode/v1",
        "https://ws-123.unknown.maas.aliyuncs.com/compatible-mode/v1",
    }) |url| {
        var stream = Stream.init(arena.allocator(), .{ .connection = url, .model = "qwen-plus", .protocol = .chat }, .{});
        try stream.feed("", start);
        try t.expectError(error.InvalidToolId, stream.feed("", tail));
    }
}

test "deepseek chat validates the entire assembled batch and diagnoses only the failing index" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const start =
        \\{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"a","function":{"name":"lookup","arguments":"{}"}},{"index":1,"id":"b","function":{"name":"private_tool","arguments":""}}]}}]}
    ;
    for ([_]struct { fragment: []const u8, reason: ?[]const u8 }{
        .{ .fragment = " ", .reason = "missing or empty arguments" },
        .{ .fragment = "[\"private_value\"]", .reason = "expected a JSON object" },
        .{ .fragment = "{\"private_value\":", .reason = "invalid JSON object" },
        .{ .fragment = "{\"private_value\":1}", .reason = null },
    }) |case| {
        var s = Stream.init(a, .{ .connection = "https://api.deepseek.com", .model = "deepseek-flash", .protocol = .chat }, .{});
        try s.feed("", start);
        const tail = try std.mem.concat(a, u8, &.{
            "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":1,\"function\":{\"arguments\":",
            try j.encode(a, j.str(case.fragment)),
            "}}]},\"finish_reason\":\"tool_calls\"}]}",
        });
        try s.feed("", tail);
        try s.feed("", "[DONE]");
        if (case.reason) |reason| {
            try std.testing.expectError(error.InvalidToolArguments, s.finish());
            const message = s.argument_failure.?;
            try std.testing.expect(std.mem.find(u8, message, "tool call 2") != null);
            try std.testing.expect(std.mem.find(u8, message, reason) != null);
            try std.testing.expect(std.mem.find(u8, message, "private") == null);
        } else {
            const blocks = (try s.finish()).success.message.blocks;
            try std.testing.expectEqualStrings(case.fragment, blocks[1].tool_call.arguments);
            try std.testing.expect(s.argument_failure == null);
        }
    }
}

test "chat refuses truncation length malformed arguments duplicate IDs and unknown required fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var truncated = Stream.init(a, test_support.chat_scope, .{});
    try truncated.feed("", "{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"hello\"},\"finish_reason\":\"stop\"}]}");
    try std.testing.expectError(error.TruncatedStream, truncated.finish());
    for ([_][]const u8{ "length", "content_filter" }) |reason| {
        var s = Stream.init(a, test_support.chat_scope, .{});
        const data = try std.fmt.allocPrint(a, "{{\"choices\":[{{\"index\":0,\"delta\":{{}},\"finish_reason\":\"{s}\"}}]}}", .{reason});
        try s.feed("", data);
        try s.feed("", "[DONE]");
        try std.testing.expect((try s.finish()) == .failure);
    }
    var bad = Stream.init(a, test_support.chat_scope, .{});
    try bad.feed("", "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"a\",\"function\":{\"name\":\"lookup\",\"arguments\":\"[]\"}}]},\"finish_reason\":\"tool_calls\"}]}");
    try bad.feed("", "[DONE]");
    try std.testing.expectError(error.InvalidToolArguments, bad.finish());
    var duplicate = Stream.init(a, test_support.chat_scope, .{});
    try std.testing.expectError(error.DuplicateToolId, duplicate.feed("", "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"a\"},{\"index\":1,\"id\":\"a\"}]}}]}"));
    try std.testing.expectError(error.InvalidStreamState, duplicate.finish());
    var missing = Stream.init(a, test_support.chat_scope, .{});
    try std.testing.expectError(error.InvalidEvent, missing.feed("", "{\"extra\":1}"));
    var unknown = Stream.init(a, test_support.chat_scope, .{});
    try unknown.feed("", "{\"extra\":1,\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_cache_hit_tokens\":7}}");
    try unknown.feed("", "[DONE]");
    const result = (try unknown.finish()).success;
    try std.testing.expectEqual(@as(?u64, null), result.usage.input_tokens);
    try std.testing.expectEqual(@as(?u64, 7), result.usage.cached_input_tokens);
    var fail = Stream.init(a, test_support.chat_scope, .{});
    try fail.feed("error", "{\"error\":{\"message\":\"secret-key\"}}");
    const failure = (try fail.finish()).failure;
    // 原始错误文本按原样保留，供直接展示与排错。
    try std.testing.expectEqualStrings("secret-key", failure.message);
}
test "chat shared chunks preserve native fields and ordered blocks after event buffer reuse" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var recorder: test_support.Recorder = .{};
    var stream = Stream.init(arena.allocator(), test_support.chat_scope, recorder.sink());
    var wire: [256]u8 = undefined;
    const Fixture = struct {
        fn feed(s: *Stream, buf: []u8, delta: []const u8) !void {
            const event = try std.fmt.bufPrint(buf, "{{\"choices\":[{{\"index\":0,\"delta\":{s}}}]}}", .{delta});
            try s.feed("", event);
            @memset(buf, 0);
        }
    };
    try Fixture.feed(&stream, &wire, "{\"content\":\"\",\"reasoning_content\":\"\",\"vendor\":\"\"}");
    try std.testing.expect(!stream.observedContent());
    try Fixture.feed(&stream, &wire, "{\"reasoning_content\":\"r\\n\",\"content\":\"one\"}");
    try Fixture.feed(&stream, &wire, "{\"content\":\"!\"}");
    // A visible fragment must index the field's copy, not make a second copy.
    try std.testing.expect(stream.segments.items[0].chunks.parts.items[0].ptr == stream.fields.items[1].chunks.parts.getLast().ptr);
    {
        var other_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer other_arena.deinit();
        var other = Stream.init(other_arena.allocator(), test_support.chat_scope, .{});
        try Fixture.feed(&other, &wire, "{\"content\":\"independent\"}");
        try other.feed("", "{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}");
        try other.feed("", "[DONE]");
        try std.testing.expectEqualStrings("independent", (try other.finish()).success.message.blocks[0].text);
    }
    try Fixture.feed(&stream, &wire, "{\"tool_calls\":[{\"index\":0,\"id\":\"id\",\"function\":{\"name\":\"fn\",\"arguments\":\"{}\"}}]}");
    try Fixture.feed(&stream, &wire, "{\"content\":\"two\",\"reasoning_content\":\"z\",\"refusal\":\"\"}");
    try stream.feed("", "{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}]}");
    try stream.feed("", "[DONE]");
    const result = (try stream.finish()).success;
    try std.testing.expect(result.refused);
    try std.testing.expectEqual(@as(usize, 6), recorder.drafts);
    const blocks = result.message.blocks;
    try std.testing.expectEqual(@as(usize, 5), blocks.len);
    try std.testing.expectEqualStrings("r\n", blocks[0].reasoning);
    try std.testing.expectEqualStrings("one!", blocks[1].text);
    try std.testing.expectEqualStrings("id", blocks[2].tool_call.id);
    try std.testing.expectEqualStrings("two", blocks[3].text);
    try std.testing.expectEqualStrings("z", blocks[4].reasoning);
    try std.testing.expectEqualStrings(
        \\{"role":"assistant","content":"one!two","reasoning_content":"r\nz","vendor":"","refusal":"","tool_calls":[{"id":"id","type":"function","function":{"name":"fn","arguments":"{}"}}]}
    , result.message.replay.?.json);
    var req = test_support.request(.chat);
    req.messages = &.{ .{ .role = .user, .blocks = &.{.{ .text = "run" }} }, result.message, .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "id", .text = "ok" } }} } };
    const sent = try @import("../core/checkpoint.zig").validateRequestHistoryWire(std.testing.allocator, req);
    defer std.testing.allocator.free(sent);
    try std.testing.expectError(error.InvalidStreamState, stream.finish());
}

test "chat ambiguous refusal and content never expose a tool call as success" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var s = Stream.init(arena.allocator(), test_support.chat_scope, .{});
    try s.feed("", "{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"before\"}}]}");
    try s.feed("", "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"id\",\"function\":{\"name\":\"fn\",\"arguments\":\"{}\"}}]}}]}");
    try s.feed("", "{\"choices\":[{\"index\":0,\"delta\":{\"refusal\":\"after\"},\"finish_reason\":\"tool_calls\"}]}");
    try s.feed("", "{\"choices\":[],\"usage\":{\"total_tokens\":17}}");
    try s.feed("", "[DONE]");
    const failure = (try s.finish()).failure;
    try std.testing.expectEqual(p.FailureKind.protocol, failure.kind);
    try std.testing.expectEqualStrings("UnsupportedNativeCombination", failure.message);
    try std.testing.expect(failure.observed_content);
    try std.testing.expectEqual(@as(?u64, 17), failure.usage.total_tokens);
}

test "chat shared chunk allocation failures poison feed before emission" {
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var failing = std.testing.FailingAllocator.init(arena.allocator(), .{ .fail_index = fail_index });
        var recorder: test_support.Recorder = .{};
        var stream = Stream.init(failing.allocator(), test_support.chat_scope, recorder.sink());
        stream.feed("", "{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"x\"}}]}") catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectError(error.InvalidStreamState, stream.feed("", "[DONE]"));
            try std.testing.expectError(error.InvalidStreamState, stream.finish());
            try std.testing.expectEqual(@as(usize, 0), recorder.drafts);
            continue;
        };
        try std.testing.expect(fail_index > 0);
        try std.testing.expectEqual(@as(usize, 1), recorder.drafts);
        break;
    }
}

test "chat retains deltas across small and oversized events" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const large = try a.alloc(u8, 8192);
    @memset(large, 'x');
    var stream = Stream.init(a, test_support.chat_scope, .{});
    for ([_][]const u8{ "start", large, "end" }) |chunk| {
        const wire = try std.mem.concat(a, u8, &.{ "{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"", chunk, "\"}}]}" });
        try stream.feed("", wire);
        @memset(wire, 0);
    }
    try stream.feed("", "{\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}");
    try stream.feed("", "[DONE]");
    const blocks = (try stream.finish()).success.message.blocks;
    try std.testing.expectEqual(@as(usize, 1), blocks.len);
    try std.testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ "start", large, "end" }), blocks[0].text);
}
test "chat omits all output caps with varying model capacity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var req = test_support.request(.chat);
    for ([_]?u32{ null, 0, 123 }) |capacity| {
        req.model_output_tokens = capacity;
        for ([_]p.Purpose{ .normal, .summary }) |purpose| {
            req.purpose = purpose;
            const wire = try j.parse(a, try encode(a, req));
            inline for (.{ "max_tokens", "max_completion_tokens", "max_output_tokens" }) |key|
                try std.testing.expect(j.get(wire, key) == null);
        }
    }
}

test "OpenRouter accepts one empty terminal choice echo for usage without committing extra output" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scope: p.ReplayScope = .{ .connection = "https://openrouter.ai/api/v1", .model = "vendor/model:free", .protocol = .chat };
    const final =
        \\{"choices":[{"index":0,"delta":{"role":"assistant","content":"reply"},"finish_reason":"stop"}]}
    ;
    const trailer =
        \\{"choices":[{"index":0,"delta":{"role":"assistant","content":""},"finish_reason":"stop","native_finish_reason":"stop"}],"usage":{"prompt_tokens":12,"completion_tokens":3}}
    ;
    var stream = Stream.init(a, scope, .{});
    try stream.feed("", final);
    try stream.feed("", trailer);
    try stream.feed("", "[DONE]");
    const result = (try stream.finish()).success;
    try t.expectEqual(@as(usize, 1), result.message.blocks.len);
    try t.expectEqualStrings("reply", result.message.blocks[0].text);
    try t.expectEqual(@as(?u64, 15), result.usage.total());

    var truncated = Stream.init(a, scope, .{});
    try truncated.feed("", final);
    try truncated.feed("", trailer);
    try t.expectError(error.TruncatedStream, truncated.finish());

    var duplicate = Stream.init(a, scope, .{});
    try duplicate.feed("", final);
    try duplicate.feed("", trailer);
    try t.expectError(error.InvalidStreamState, duplicate.feed("", trailer));

    var other = Stream.init(a, test_support.request(.chat).scope, .{});
    try other.feed("", final);
    try t.expectError(error.InvalidStreamState, other.feed("", trailer));

    for ([_][]const u8{
        \\{"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}
        ,
        \\{"choices":[{"index":0,"delta":{"content":"late"},"finish_reason":"stop"}],"usage":{"completion_tokens":3}}
        ,
        \\{"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}],"usage":{"completion_tokens":3}}
        ,
        \\{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0}]},"finish_reason":"stop"}],"usage":{"completion_tokens":3}}
        ,
        \\{"choices":[{"index":0,"delta":{"reasoning_details":[{}]},"finish_reason":"stop"}],"usage":{"completion_tokens":3}}
        ,
    }) |bad| {
        var broken = Stream.init(a, scope, .{});
        try broken.feed("", final);
        try t.expectError(error.InvalidStreamState, broken.feed("", bad));
        try t.expectError(error.InvalidStreamState, broken.finish());
    }
}

test "Bailian thinking choices encode only the documented fields on both endpoints" {
    const t = std.testing;
    const Case = struct {
        name: []const u8,
        level: []const u8,
        effort: ?[]const u8 = null,
        enabled: ?bool = null,
        budget: ?i64 = null,
        nested: ?[]const u8 = null,
        tool_stream: bool = false,
    };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ ProviderId.bailian.baseUrl(), "https://llm-abc.cn-beijing.maas.aliyuncs.com/compatible-mode/v1" }) |url| {
        for ([_]Case{
            .{ .name = "qwen4-max", .level = "off", .effort = "none" },
            .{ .name = "qwen3.8-max", .level = "medium", .effort = "medium" },
            .{ .name = "qwen-plus", .level = "off", .enabled = false },
            .{ .name = "qwen-plus", .level = "low", .enabled = true, .budget = 4096 },
            .{ .name = "qwen3.7-plus", .level = "max", .enabled = true },
            .{ .name = "kimi-k2.7-code", .level = "high", .budget = 16384 },
            .{ .name = "glm-5.2", .level = "max", .enabled = true, .effort = "max", .tool_stream = true },
            .{ .name = "glm-5.3", .level = "high", .effort = "high" },
            .{ .name = "deepseek-v4-pro", .level = "off", .enabled = false },
            .{ .name = "kimi-k3.1-pro", .level = "medium", .effort = "medium", .enabled = true },
            .{ .name = "MiniMax/MiniMax-M4", .level = "xhigh", .effort = "xhigh" },
            .{ .name = "MiniMax/MiniMax-M3", .level = "off", .nested = "disabled" },
        }) |case| {
            const declaration = @import("../core/bailian.zig").find(case.name).?.control.declaration().?;
            const capabilities = @import("../core/thinking.zig").resolve(url, case.name, declaration);
            const wire = capabilities.wire(case.level);
            var req = test_support.request(.chat);
            req.scope = .{ .connection = url, .model = case.name, .protocol = .chat };
            req.reasoning_format = capabilities.format;
            req.reasoning_effort = wire.effort;
            req.thinking = wire.thinking;
            const root = try c.parse(a, try encode(a, req));
            if (case.effort) |v| try t.expectEqualStrings(v, try c.text(root, "reasoning_effort")) else try t.expect(j.get(root, "reasoning_effort") == null);
            if (case.enabled) |v| try t.expectEqual(v, j.get(root, "enable_thinking").?.bool) else try t.expect(j.get(root, "enable_thinking") == null);
            if (case.budget) |v| try t.expectEqual(v, j.get(root, "thinking_budget").?.integer) else try t.expect(j.get(root, "thinking_budget") == null);
            if (case.nested) |v| try t.expectEqualStrings(v, try c.text(j.get(root, "thinking").?, "type")) else try t.expect(j.get(root, "thinking") == null);
            try t.expectEqual(case.tool_stream, if (j.get(root, "tool_stream")) |v| v.bool else false);
        }
    }
    var foreign = test_support.request(.chat);
    foreign.scope = .{ .connection = "https://dashscope.aliyuncs.com.example/compatible-mode/v1", .model = "qwen-plus", .protocol = .chat };
    foreign.reasoning_format = .bailian;
    try t.expectError(error.IncompatibleReasoningProtocol, encode(a, foreign));
}
