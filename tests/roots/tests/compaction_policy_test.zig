//! Offline policy contracts: input budgets, frozen model capacity and compaction disable semantics.
const std = @import("std");
const cfg = @import("../core/config.zig");
const c = @import("../core/context.zig");
const p = @import("../core/protocol.zig");
const r = @import("../core/runtime.zig");
const a = std.testing.allocator;
const anthropic = @import("../llm/anthropic.zig");
const synthetic_replay = "{\"role\":\"assistant\",\"content\":[{\"type\":\"thinking\",\"thinking\":\"fixture thought\",\"signature\":\"fixture-stale-signature\"},{\"type\":\"text\",\"text\":\"retained answer\"},{\"type\":\"tool_use\",\"id\":\"completed-id\",\"name\":\"read_file\",\"input\":{}}]}";

const PrefixFake = struct {
    expect_saved_signature: bool = false,
    summaries: usize = 0,
    normal: usize = 0,
    fn call(raw: *anyopaque, alloc: std.mem.Allocator, req: p.Request, _: p.ModelSink) !p.Outcome {
        const self: *@This() = @ptrCast(@alignCast(raw));
        try std.testing.expectEqualStrings("high", req.reasoning_effort.?);
        try std.testing.expectEqual(@as(?u32, 65536), req.model_output_tokens);
        const wire = try anthropic.encode(alloc, req);
        if (req.purpose == .summary) {
            self.summaries += 1;
            try std.testing.expect(std.mem.indexOf(u8, wire, "fixture-stale-signature") == null);
            try std.testing.expect(std.mem.indexOf(u8, wire, "fixture thought") == null);
            try std.testing.expectEqual(@as(usize, 0), req.tools.len);
            try std.testing.expectEqual(@as(usize, 1), req.messages.len);
            for (req.messages[0].blocks) |block| try std.testing.expect(block == .text);
        } else {
            self.normal += 1;
            try std.testing.expect(c.hasSummaryPrefix(req.messages));
            try std.testing.expectEqual(self.expect_saved_signature, std.mem.indexOf(u8, wire, "fixture-stale-signature") != null);
            try std.testing.expectEqual(self.expect_saved_signature, std.mem.indexOf(u8, wire, "fixture thought") != null);
            try std.testing.expect(std.mem.indexOf(u8, wire, "retained answer") != null);
            try std.testing.expect(std.mem.indexOf(u8, wire, "completed-id") != null);
            try std.testing.expect(std.mem.indexOf(u8, wire, "completed result") != null);
            try std.testing.expect(std.mem.indexOf(u8, wire, "new goal") != null);
        }
        return .{ .success = .{ .finish = .stop, .message = try p.textMessage(alloc, .assistant, "Summary or final answer.") } };
    }
};

// Each closed tool group contributes 8k estimated tokens. One fits comfortably
// in the 20k window; two cross the 80% trigger without exhausting summary room.
const RollingFake = struct {
    const prior_result: [24000]u8 = @splat('P');
    const first_result: [24000]u8 = @splat('A');
    const second_result: [24000]u8 = @splat('B');
    const confirmation = "Proceed with the numbered proposal.";
    const first = "  1. Keep the existing names.\n";
    const second = "2. Preserve the order.  ";
    const native =
        \\{"role":"assistant","content":[{"type":"thinking","thinking":"private fixture thought","signature":"private fixture signature"},
        \\{"type":"text","text":"  1. Keep the existing names.\n"},{"type":"tool_use","id":"prior-probe","name":"probe","input":{}},
        \\{"type":"text","text":"2. Preserve the order.  "}]}
    ;
    const first_call: p.Block = .{ .tool_call = .{ .id = "first-probe", .name = "probe", .arguments = "{}" } };
    const second_call: p.Block = .{ .tool_call = .{ .id = "second-probe", .name = "probe", .arguments = "{}" } };
    const first_reply: []const p.Block = &.{ .{ .text = "Working after confirmation." }, first_call };
    const second_reply: []const p.Block = &.{second_call};
    const summaries = [_][]const u8{ "First closed group summarized.", "Second closed group summarized." };
    normal: usize = 0,
    summarized: usize = 0,

    fn prepare(raw: *anyopaque, _: std.mem.Allocator, tool: p.ToolCall) !r.Prepared {
        return .{ .payload = raw, .description = tool.id };
    }

    fn execute(_: *anyopaque, _: std.mem.Allocator, prepared: r.Prepared, _: *const p.Cancellation) !r.Execution {
        if (std.mem.eql(u8, prepared.description, "first-probe")) return .{ .text = &first_result };
        if (std.mem.eql(u8, prepared.description, "second-probe")) return .{ .text = &second_result };
        return error.UnexpectedTool;
    }

    fn call(raw: *anyopaque, alloc: std.mem.Allocator, req: p.Request, _: p.ModelSink) !p.Outcome {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (req.purpose == .summary) {
            try std.testing.expectEqual(self.summarized + 1, self.normal);
            try std.testing.expect(self.summarized < summaries.len);
            const summary = summaries[self.summarized];
            self.summarized += 1;
            return .{ .success = .{ .finish = .stop, .message = try p.textMessage(alloc, .assistant, summary) } };
        }
        try std.testing.expectEqual(self.summarized, self.normal);
        self.normal += 1;
        const wire = req.wire orelse return error.MissingEncodedRequest;
        if (self.summarized == 0) {
            // The same native history is valid and actually sent before the rewrite.
            try std.testing.expect(std.mem.indexOf(u8, wire, "private fixture signature") != null);
        } else {
            try expectCompactedWire(alloc, req, wire, self.summarized);
        }
        return switch (self.normal) {
            1, 2 => .{ .success = .{ .finish = .tool_calls, .message = .{ .role = .assistant, .blocks = if (self.normal == 1) first_reply else second_reply } } },
            3 => .{ .success = .{ .finish = .stop, .message = try p.textMessage(alloc, .assistant, "Finished.") } },
            else => error.UnexpectedRequest,
        };
    }

    fn expectCompactedWire(alloc: std.mem.Allocator, req: p.Request, wire: []const u8, count: usize) !void {
        const Block = struct { type: []const u8, text: ?[]const u8 = null };
        const Message = struct { role: []const u8, content: []const Block };
        const body = try std.json.parseFromSliceLeaky(struct { messages: []const Message }, alloc, wire, .{ .ignore_unknown_fields = true });
        try std.testing.expectEqual(@as(usize, 5), body.messages.len);
        try std.testing.expectEqualStrings("assistant", body.messages[1].role);
        try std.testing.expectEqualDeep(@as([]const Block, &.{ .{ .type = "text", .text = first }, .{ .type = "text", .text = second } }), body.messages[1].content);
        try std.testing.expectEqualStrings("user", body.messages[2].role);
        try std.testing.expectEqualDeep(@as([]const Block, &.{.{ .type = "text", .text = confirmation }}), body.messages[2].content);
        try std.testing.expect(req.messages[1].replay == null);
        for ([_][]const u8{ "1. Keep the existing names.", second, confirmation, summaries[count - 1] }) |once|
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, wire, once));
        for ([_][]const u8{ "private fixture signature", "private fixture thought", "prior-probe", "PPPPPPPP" }) |gone|
            try std.testing.expect(std.mem.indexOf(u8, wire, gone) == null);
        const id = if (count == 1) "first-probe" else "second-probe";
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, wire, id)); // call and result
        try std.testing.expect(std.mem.indexOf(u8, wire, if (count == 1) "AAAAAAAA" else "BBBBBBBB") != null);
        if (count == 2) for ([_][]const u8{ "first-probe", "AAAAAAAA", "Working after confirmation." }) |gone|
            try std.testing.expect(std.mem.indexOf(u8, wire, gone) == null);
    }
};

fn signedTail(protocol: p.Protocol) p.Message {
    return .{ .role = .assistant, .blocks = &.{
        .{ .reasoning = "fixture thought" },                                                 .{ .text = "retained answer" },
        .{ .tool_call = .{ .id = "completed-id", .name = "read_file", .arguments = "{}" } },
    }, .replay = .{ .scope = .{ .connection = "https://fixture.invalid/v1", .model = "fixture", .protocol = protocol }, .json = synthetic_replay } };
}

const completed_result: p.Message = .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "completed-id", .text = "completed result" } }} };

fn normalizedRestoreAllocation(alloc: std.mem.Allocator) !void {
    var config = configuration();
    config.model.protocol = .anthropic;
    config.model.reasoning.?.format = .anthropic;
    var fake: Fake = .{};
    var runtime = try r.Runtime.init(alloc, std.testing.io, &config, fake.model(), fake.executor(), .{}, "before");
    defer runtime.deinit();
    const system = runtime.system;
    var state = try runtime.checkpoint();
    state.system = "restored";
    state.tool_schema_hash.?[0] ^= 1; // An actual change to the saved prefix.
    state.messages = &.{
        .{ .role = .context, .origin = .summary, .blocks = &.{.{ .text = "translated fixture" }} },
        signedTail(.anthropic),
        completed_result,
    };
    runtime.restoreCheckpoint(state) catch |err| {
        try std.testing.expectEqual(system.ptr, runtime.system.ptr);
        try std.testing.expectEqual(@as(usize, 0), runtime.messages().len);
        try std.testing.expectEqual(@as(usize, 0), fake.normal + fake.summaries);
        try std.testing.expectEqualStrings(synthetic_replay, state.messages[1].replay.?.json);
        return err;
    };
    try std.testing.expect(runtime.messages()[1].replay == null);
    try std.testing.expectEqualStrings("restored", runtime.system);
}

fn configuration() cfg.Config {
    return .{ .provider = .{ .base_url = "https://fixture.invalid/v1" }, .model = .{
        .name = "fixture",
        .protocol = .chat,
        .context_tokens = 1000000,
        .output_tokens = 65536,
        .reasoning_effort = "high",
        .reasoning = .{ .format = .standard, .map = .{ .high = "high" } },
    } };
}

fn windowForInputBudget(budget: u32) u32 {
    std.debug.assert(budget > 0);
    const room = @as(u64, budget) + 1;
    const window: u32 = @intCast(room + @min(cfg.Policy.safety_tokens, room / 7));
    std.debug.assert(@as(u64, window) - cfg.Policy.safetyTokens(window) - 1 == budget);
    return window;
}

const Fake = struct {
    normal: usize = 0,
    summaries: usize = 0,
    capacity: ?u32 = null,
    exhausted: bool = false,
    summary_text: ?[]const u8 = null,
    summary_fault: enum { none, empty, whitespace, non_stop, tool } = .none,
    fn model(self: *Fake) p.Model {
        return .{ .context = self, .call_fn = call };
    }
    fn call(raw: *anyopaque, alloc: std.mem.Allocator, req: p.Request, _: p.ModelSink) !p.Outcome {
        const self: *Fake = @ptrCast(@alignCast(raw));
        try std.testing.expectEqualStrings("high", req.reasoning_effort.?);
        if (req.purpose == .summary) {
            self.summaries += 1;
            self.capacity = req.model_output_tokens;
            if (self.exhausted) return .{ .failure = .{ .kind = .output_limit, .message = "fixture limit", .usage = .{ .input_tokens = 100, .output_tokens = 10 } } };
        } else self.normal += 1;
        if (req.purpose == .summary) switch (self.summary_fault) {
            .none => {},
            .empty, .whitespace => return .{ .success = .{ .finish = .stop, .message = try p.textMessage(alloc, .assistant, if (self.summary_fault == .empty) "" else " \t\r\n") } },
            .non_stop => return .{ .success = .{ .finish = .tool_calls, .message = try p.textMessage(alloc, .assistant, "Incomplete summary") } },
            .tool => return .{ .success = .{ .finish = .stop, .message = .{ .role = .assistant, .blocks = &.{.{ .tool_call = .{ .id = "forbidden", .name = "bash", .arguments = "{}" } }} } } },
        };
        return .{ .success = .{ .finish = .stop, .message = try p.textMessage(alloc, .assistant, self.summary_text orelse "Earlier work completed.") } };
    }
    fn prepare(_: *anyopaque, _: std.mem.Allocator, _: p.ToolCall) !r.Prepared {
        return error.UnexpectedTool;
    }
    fn execute(_: *anyopaque, _: std.mem.Allocator, _: r.Prepared, _: *const p.Cancellation) !r.Execution {
        return error.UnexpectedTool;
    }
    fn executor(self: *Fake) r.Executor {
        return .{ .context = self, .schemas = &.{}, .prepare_fn = prepare, .execute_fn = execute };
    }
};

fn seed(runtime: *r.Runtime, text: []const u8) !void {
    const alloc = runtime.arena.allocator();
    try runtime.history.append(alloc, try p.textMessage(alloc, .user, "old task"));
    try runtime.history.append(alloc, try p.textMessage(alloc, .assistant, text));
    try runtime.history.append(alloc, try p.textMessage(alloc, .user, "recent task"));
    try runtime.history.append(alloc, try p.textMessage(alloc, .assistant, "recent answer"));
}
