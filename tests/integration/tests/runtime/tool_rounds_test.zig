test "Runtime observer sees accepted input and canonical results without granting authority" {
    const Capture = struct {
        submitted: usize = 0,
        finished: usize = 0,
        decisions: usize = 0,
        results: usize = 0,
        errors: usize = 0,
        ids_valid: bool = true,

        fn notify(raw: ?*anyopaque, observation: r.Observation) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            switch (observation) {
                .submitted => self.submitted += 1,
                .decision => self.decisions += 1,
                .compaction_committed => {},
                .tool_completed => |value| {
                    self.results += 1;
                    if (value.result.is_error) self.errors += 1;
                    // 在回调期间检查借用的 ID，不把它保存到临时 arena 释放之后。
                    self.ids_valid = self.ids_valid and std.mem.startsWith(u8, value.call_id, "call-");
                },
                .event => |event| if (event == .finished) {
                    self.finished += 1;
                },
            }
        }
    };
    for ([_]bool{ false, true }) |disconnect| {
        var fake = Fake{ .calls_per_response = 3, .disconnect_committed = disconnect };
        const config = configuration();
        var runtime = try r.Runtime.init(std.testing.allocator, std.testing.io, &config, fake.model(), fake.executor(), fake.host(), "");
        defer runtime.deinit();
        fake.current_runtime = &runtime;
        var capture = Capture{};
        runtime.observer = .{ .context = &capture, .notify_fn = Capture.notify };
        var cancel = p.Cancellation{};
        {
            runtime.busy.store(true, .release);
            defer runtime.busy.store(false, .release);
            try std.testing.expectError(error.Busy, runtime.run("not accepted", &cancel));
            try std.testing.expectEqual(@as(usize, 0), capture.submitted);
        }
        const result = try runtime.run("Do the task", &cancel);
        try std.testing.expectEqual(@as(usize, 1), capture.submitted);
        try std.testing.expectEqual(@as(usize, 1), capture.finished);
        try std.testing.expectEqual(@as(usize, 3), capture.results);
        try std.testing.expect(capture.ids_valid);
        if (disconnect) {
            try std.testing.expectEqual(r.Status.failed, result.status);
            try std.testing.expectEqual(@as(usize, 3), capture.errors);
            try std.testing.expectEqual(@as(usize, 0), capture.decisions);
            try std.testing.expectEqual(@as(u32, 0), fake.executions);
        } else {
            try std.testing.expectEqual(r.Status.success, result.status);
            try std.testing.expectEqual(@as(usize, 0), capture.errors);
            try std.testing.expectEqual(@as(usize, 3), capture.decisions);
            try std.testing.expectEqual(@as(u32, 3), fake.executions);
        }
    }
}
test "Runtime local budget rejection recovers first and established turns for every protocol" {
    for ([_]p.Protocol{ .chat, .responses, .auto }) |protocol| {
        var fake = Fake{ .stop_after = 0 };
        var config = smallConfiguration();
        config.model.protocol = protocol;
        var runtime = try r.Runtime.init(std.testing.allocator, std.testing.io, &config, fake.model(), fake.executor(), fake.host(), "");
        defer runtime.deinit();
        fake.current_runtime = &runtime;
        var cancel = p.Cancellation{};
        const oversized: [16000]u8 = @splat('x');
        const first = try runtime.run(&oversized, &cancel);
        try std.testing.expectEqual(r.Status.failed, first.status);
        try std.testing.expectEqual(error.ContextTooLarge, first.detail.?);
        try std.testing.expectEqual(@as(usize, 0), runtime.messages().len);
        try std.testing.expectEqual(@as(u32, 0), fake.normal_calls);
        try std.testing.expectEqual(r.Status.success, (try runtime.run("Do the task", &cancel)).status);
        const before = runtime.messages().len;
        const rejected = try runtime.run(&oversized, &cancel);
        try std.testing.expectEqual(r.Status.failed, rejected.status);
        try std.testing.expectEqual(error.ContextTooLarge, rejected.detail.?);
        try std.testing.expectEqual(before, runtime.messages().len);
        try std.testing.expectEqualStrings("Do the task", runtime.messages()[0].blocks[0].text);
        try std.testing.expectEqualStrings("done", runtime.messages()[1].blocks[0].text);
        try std.testing.expectEqual(r.Status.success, (try runtime.run("short", &cancel)).status);
        try std.testing.expectEqual(@as(u32, 2), fake.normal_calls);
        try std.testing.expectEqual(@as(u32, 0), fake.summary_calls);
    }
}
test "Runtime rejected prompts keep outstanding allocations bounded" {
    const Counting = struct {
        backing: std.mem.Allocator,
        outstanding: usize = 0,

        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
        }
        fn alloc(raw: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const bytes = self.backing.rawAlloc(len, alignment, ra) orelse return null;
            self.outstanding += len;
            return bytes;
        }
        fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
            return false;
        }
        fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
            return null;
        }
        fn free(raw: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.outstanding -= bytes.len;
            self.backing.rawFree(bytes, alignment, ra);
        }
    };
    var bounded = true;
    for ([_]bool{ false, true }) |retained| {
        var counting = Counting{ .backing = std.testing.allocator };
        {
            var fake = Fake{ .stop_after = 0 };
            const config = smallConfiguration();
            var runtime = try r.Runtime.init(counting.allocator(), std.testing.io, &config, fake.model(), fake.executor(), fake.host(), "");
            defer runtime.deinit();
            fake.current_runtime = &runtime;
            var cancel: p.Cancellation = .{};
            if (retained) try std.testing.expectEqual(r.Status.success, (try runtime.run("Do the task", &cancel)).status);
            const calls_before = fake.normal_calls;
            const messages_before = runtime.messages().len;
            const oversized: [16000]u8 = @splat('x');
            var first_outstanding: usize = 0;
            for (0..16) |i| {
                const terminal = try runtime.run(&oversized, &cancel);
                try std.testing.expectEqual(r.Status.failed, terminal.status);
                try std.testing.expectEqual(error.ContextTooLarge, terminal.detail.?);
                try std.testing.expectEqual(messages_before, runtime.messages().len);
                try std.testing.expectEqual(calls_before, fake.normal_calls);
                try std.testing.expectEqual(@as(u32, 0), fake.summary_calls);
                if (i == 0) first_outstanding = counting.outstanding;
            }
            std.debug.print("rejected-input retained={any}: outstanding first={d}, after16={d}\n", .{ retained, first_outstanding, counting.outstanding });
            bounded = bounded and counting.outstanding <= first_outstanding + 4096;
            if (retained) {
                try std.testing.expectEqualStrings("Do the task", runtime.messages()[0].blocks[0].text);
                try std.testing.expectEqualStrings("done", runtime.messages()[1].blocks[0].text);
            }
        }
        try std.testing.expectEqual(@as(usize, 0), counting.outstanding);
    }
    try std.testing.expect(bounded);
}
test "Runtime successful input owns bytes after caller mutation" {
    var fake = Fake{ .stop_after = 0 };
    const config = configuration();
    var runtime = try r.Runtime.init(std.testing.allocator, std.testing.io, &config, fake.model(), fake.executor(), fake.host(), "");
    defer runtime.deinit();
    fake.current_runtime = &runtime;
    var cancel: p.Cancellation = .{};
    var prompt = "Do the task".*;
    try std.testing.expectEqual(r.Status.success, (try runtime.run(&prompt, &cancel)).status);
    @memset(&prompt, 'x');
    try std.testing.expectEqualStrings("Do the task", runtime.messages()[0].blocks[0].text);
    try std.testing.expectEqual(r.Status.success, (try runtime.run("continue", &cancel)).status);
    try std.testing.expectEqualStrings("Do the task", runtime.messages()[0].blocks[0].text);
}
test "Runtime finite tool rounds after compaction retain the remapped explicit goal" {
    var fake = Fake{ .stop_after = 0 };
    var config = configuration();
    var runtime = try r.Runtime.init(std.testing.allocator, std.testing.io, &config, fake.model(), fake.executor(), fake.host(), "");
    defer runtime.deinit();
    fake.current_runtime = &runtime;
    var cancel = p.Cancellation{};
    var small = configuration();
    small.model.context_tokens = windowForInputBudget(6000);
    const trigger = context.threshold(context.inputBudget(small), cfg.Policy.compaction_trigger_percent);
    const older = try std.testing.allocator.alloc(u8, (trigger + 128) * 3);
    defer std.testing.allocator.free(older);
    @memset(older, 'x');
    try std.testing.expectEqual(r.Status.success, (try runtime.run(older, &cancel)).status);
    config = small;
    // One finite tool round followed by a final answer, without a round cap.
    fake.stop_after = 2;
    const terminal = try runtime.run("Do the task", &cancel);
    try std.testing.expectEqual(r.Status.success, terminal.status);
    try std.testing.expectEqual(@as(u32, 1), fake.compactions);
    try std.testing.expectEqual(@as(u32, 3), fake.normal_calls);
    try std.testing.expectEqual(@as(u32, 1), fake.executions);
    var kept_goal = false;
    for (runtime.messages()) |message| {
        if (message.role != .user) continue;
        for (message.blocks) |block| {
            if (block == .text and std.mem.eql(u8, block.text, "Do the task")) kept_goal = true;
        }
    }
    try std.testing.expect(kept_goal);
    try std.testing.expectEqual(p.Role.context, runtime.messages()[0].role);
    fake.stop_after = 0;
    try std.testing.expectEqual(r.Status.success, (try runtime.run("short", &cancel)).status);
}
test "permission ids do not wrap into a non-monotonic host id" {
    var fake = Fake{ .stop_after = 1, .explicit_denial = null };
    const config = configuration();
    var runtime = try r.Runtime.init(std.testing.allocator, std.testing.io, &config, fake.model(), fake.executor(), fake.host(), "");
    defer runtime.deinit();
    fake.current_runtime = &runtime;
    runtime.permission_id = std.math.maxInt(u64);
    var cancel = p.Cancellation{};
    const refused = try runtime.run("Do the task", &cancel);
    try std.testing.expectEqual(error.PermissionIdExhausted, refused.detail.?);
    try std.testing.expectEqual(@as(u32, 0), fake.executions);
    try std.testing.expectEqual(std.math.maxInt(u64), runtime.permission_id);

    fake.rebase_permissions = true;
    runtime.poisoned = false;
    var rebased = try r.Runtime.init(std.testing.allocator, std.testing.io, &config, fake.model(), fake.executor(), fake.host(), "");
    defer rebased.deinit();
    fake.current_runtime = &rebased;
    fake.normal_calls = 0;
    fake.executions = 0;
    rebased.permission_id = std.math.maxInt(u64);
    try std.testing.expectEqual(r.Status.success, (try rebased.run("Do the task", &cancel)).status);
    try std.testing.expectEqual(@as(u64, 1), rebased.permission_id);
    try std.testing.expectEqual(@as(u32, 1), fake.executions);
}
test "Runtime unlimited default and parsed config exceed fifty rounds after checkpoint restore" {
    const a = std.testing.allocator;
    const inputs = [_][]const u8{
        "{\"llm\":{\"default\":\"local/fake\",\"providers\":{\"local\":{\"base_url\":\"http://localhost\",\"models\":{\"fake\":{\"context_tokens\":32768,\"protocol\":\"chat\"}}}}}}",
    };
    for (0..2) |variant| {
        var parsed = try cfg.parse(a, inputs[0]);
        defer cfg.release(&parsed);
        const empty_cache: @import("../app/model_metadata.zig").Cache = .{};
        _ = try @import("../app/model_resolver.zig").applyDefault(parsed.arena.allocator(), &parsed.value, &empty_cache);
        const config = if (variant == 0) configuration() else parsed.value;
        var fake: Fake = .{ .stop_after = 55, .explicit_denial = null };
        var original = try r.Runtime.init(a, std.testing.io, &config, fake.model(), fake.executor(), fake.host(), "");
        defer original.deinit();
        const codec = @import("../core/checkpoint.zig");
        const bytes = try codec.encode(a, try original.checkpoint());
        defer a.free(bytes);
        const saved = try codec.decode(a, bytes);
        defer saved.deinit();
        var runtime = try r.Runtime.init(a, std.testing.io, &config, fake.model(), fake.executor(), fake.host(), "");
        defer runtime.deinit();
        try runtime.restoreCheckpoint(saved.value);
        fake.current_runtime = &runtime;
        var cancel: p.Cancellation = .{};
        const terminal = try runtime.run("Do the task", &cancel);
        try std.testing.expectEqual(r.Status.success, terminal.status);
        try std.testing.expect(terminal.detail == null);
        try std.testing.expectEqual(@as(u32, 56), fake.normal_calls);
        try std.testing.expectEqual(@as(u32, 55), fake.executions);
    }
}
test "Runtime exceeds fifty with config and checkpoint roundtrip and compaction" {
    const a = std.testing.allocator;
    const config = smallConfiguration();
    var copied = try cfg.clone(a, config);
    defer cfg.release(&copied);
    var fake: Fake = .{ .stop_after = 55, .output = &long_output, .explicit_denial = null };
    var original = try r.Runtime.init(a, std.testing.io, &copied.value, fake.model(), fake.executor(), fake.host(), "");
    defer original.deinit();
    const codec = @import("../core/checkpoint.zig");
    const bytes = try codec.encode(a, try original.checkpoint());
    defer a.free(bytes);
    const saved = try codec.decode(a, bytes);
    defer saved.deinit();
    var runtime = try r.Runtime.init(a, std.testing.io, &copied.value, fake.model(), fake.executor(), fake.host(), "");
    defer runtime.deinit();
    try runtime.restoreCheckpoint(saved.value);
    fake.current_runtime = &runtime;
    var cancel: p.Cancellation = .{};
    const terminal = try runtime.run("Do the task", &cancel);
    try std.testing.expectEqual(r.Status.success, terminal.status);
    try std.testing.expectEqual(@as(u32, 56), fake.normal_calls);
    try std.testing.expectEqual(@as(u32, 55), fake.executions);
    try std.testing.expect(fake.summary_calls > 0);
    try std.testing.expectEqual(fake.summary_calls, fake.compactions);
}
test "Runtime unlimited still compacts beyond fifty and cancellation stops it" {
    for ([_]bool{ false, true }) |cancel_run| {
        var cancel: p.Cancellation = .{};
        var fake: Fake = .{
            .stop_after = 55,
            .output = &long_output,
            .explicit_denial = null,
            .cancel_after_execution = if (cancel_run) &cancel else null,
            .cancel_execution_number = 55,
        };
        const config = smallConfiguration();
        var runtime = try r.Runtime.init(std.testing.allocator, std.testing.io, &config, fake.model(), fake.executor(), fake.host(), "");
        defer runtime.deinit();
        fake.current_runtime = &runtime;
        const terminal = try runtime.run("Do the task", &cancel);
        try std.testing.expectEqual(if (cancel_run) r.Status.canceled else r.Status.success, terminal.status);
        if (cancel_run) try std.testing.expectEqual(error.Canceled, terminal.detail.?);
        try std.testing.expectEqual(@as(u32, if (cancel_run) 55 else 56), fake.normal_calls);
        try std.testing.expectEqual(@as(u32, 55), fake.executions);
        try std.testing.expect(fake.summary_calls > 0);
        try std.testing.expectEqual(fake.summary_calls, fake.compactions);
        try std.testing.expectEqual(@as(u32, 1), fake.terminals);
    }
}
test "Runtime cancellation and explicit continuation never replay completed tools" {
    var cancel = p.Cancellation{};
    var fake = Fake{ .stop_after = 1, .cancel_after_execution = &cancel };
    const config = configuration();
    var runtime = try r.Runtime.init(std.testing.allocator, std.testing.io, &config, fake.model(), fake.executor(), fake.host(), "");
    defer runtime.deinit();
    fake.current_runtime = &runtime;
    var goal = "Do the task".*;
    const paused = try runtime.run(&goal, &cancel);
    try std.testing.expectEqual(r.Status.canceled, paused.status);
    try std.testing.expectEqual(error.Canceled, paused.detail.?);
    try std.testing.expect(paused.model_failure == null);
    try std.testing.expectEqual(@as(u32, 1), fake.normal_calls);
    try std.testing.expectEqual(@as(u32, 1), fake.executions);
    try std.testing.expectEqual(@as(usize, 3), runtime.messages().len);
    try std.testing.expectEqualStrings(runtime.messages()[1].blocks[0].tool_call.id, runtime.messages()[2].blocks[0].tool_result.call_id);
    @memset(&goal, 'x');
    try std.testing.expectEqualStrings("Do the task", runtime.messages()[0].blocks[0].text);
    fake.cancel_after_execution = null;
    var next_cancel: p.Cancellation = .{};
    try std.testing.expectEqual(r.Status.success, (try runtime.run("continue", &next_cancel)).status);
    try std.testing.expectEqual(@as(u32, 2), fake.normal_calls);
    try std.testing.expectEqual(@as(u32, 1), fake.executions);
    try std.testing.expectEqual(@as(u32, 2), fake.terminals);
}
test "Runtime rejects historical tool IDs before execution and history remains encodable" {
    var fake = Fake{ .repeat_tool_id = true, .stop_after = 2 };
    const config = configuration();
    var runtime = try r.Runtime.init(std.testing.allocator, std.testing.io, &config, fake.model(), fake.executor(), fake.host(), "");
    defer runtime.deinit();
    fake.current_runtime = &runtime;
    var cancel = p.Cancellation{};
    const terminal = try runtime.run("Do the task", &cancel);
    try std.testing.expectEqual(error.DuplicateToolId, terminal.detail.?);
    try std.testing.expectEqual(@as(u32, 1), fake.executions);
    try std.testing.expectEqual(@as(u32, 1), fake.permissions);
    try std.testing.expectEqual(@as(usize, 3), runtime.messages().len);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const support = @import("adapter_test_support.zig");
    var req = support.request(.chat);
    req.messages = runtime.messages();
    _ = try @import("../llm/chat.zig").encode(arena.allocator(), req);
    req.scope = support.response_scope;
    _ = try @import("../llm/responses.zig").encode(arena.allocator(), req);
    try std.testing.expectEqual(r.Status.success, (try runtime.run("continue", &cancel)).status);
    try std.testing.expectEqual(@as(u32, 1), fake.executions);
}
test "headless Runtime completes model-tool-model and emits one terminal" {
    var fake = Fake{};
    const config = configuration();
    var runtime = try r.Runtime.init(std.testing.allocator, std.testing.io, &config, fake.model(), fake.executor(), fake.host(), "core");
    defer runtime.deinit();
    fake.current_runtime = &runtime;
    var cancel = p.Cancellation{};
    const terminal = try runtime.run("Do the task", &cancel);
    try std.testing.expectEqual(r.Status.success, terminal.status);
    try std.testing.expectEqual(@as(u32, 2), fake.normal_calls);
    try std.testing.expectEqual(@as(u32, 1), fake.executions);
    try std.testing.expectEqual(@as(u32, 1), fake.terminals);
    try std.testing.expectEqual(@as(u32, 1), fake.permissions);
    try std.testing.expectEqual(@as(usize, 4), runtime.messages().len);

    // 无头模式不上报输入 token 数，因此应为 null。
    try std.testing.expectEqual(@as(?u64, null), terminal.usage.normal.input_tokens);
}
test "denied and canceled approval have no tool side effects" {
    var fake = Fake{ .decision = .deny };
    const config = configuration();
    var runtime = try r.Runtime.init(std.testing.allocator, std.testing.io, &config, fake.model(), fake.executor(), fake.host(), "");
    defer runtime.deinit();
    fake.current_runtime = &runtime;
    var cancel = p.Cancellation{};
    const terminal = try runtime.run("Do the task", &cancel);
    try std.testing.expectEqual(r.Status.success, terminal.status);
    try std.testing.expectEqual(@as(u32, 0), fake.executions);
    try std.testing.expect(fake.denied_seen);

    // 延长工具阶段而不重置 ID 序号，保证跨轮历史 ID 唯一。
    fake.stop_after = fake.normal_calls + 1;
    fake.cancel_permission = &cancel;
    const canceled = try runtime.run("Do the task", &cancel);
    try std.testing.expectEqual(r.Status.canceled, canceled.status);
    try std.testing.expectEqual(@as(u32, 0), fake.executions);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // 检查消息历史结构是否合法（边界校验）。
    _ = try context.boundaries(arena.allocator(), runtime.messages());
}
test "explicit denial prompts each time and preserves the denial reason" {
    const denial = "Dangerous bash command was not executed (recursive delete). High-risk bash needs an explicit user allow each time.";
    var fake = Fake{ .decision = .deny, .explicit_denial = denial };
    const config = configuration();
    var runtime = try r.Runtime.init(std.testing.allocator, std.testing.io, &config, fake.model(), fake.executor(), fake.host(), "");
    defer runtime.deinit();
    fake.current_runtime = &runtime;
    var cancel = p.Cancellation{};
    const terminal = try runtime.run("Do the task", &cancel);
    try std.testing.expectEqual(r.Status.success, terminal.status);
    try std.testing.expectEqual(@as(u32, 1), fake.permissions);
    try std.testing.expectEqual(@as(u32, 0), fake.executions);
    try std.testing.expect(fake.denied_seen);
    try std.testing.expect(fake.last_result_denied);
    try std.testing.expectEqualStrings(denial, fake.last_result);

    // AccessDenied from an executor that actually ran is NOT an approval denial.
    var allowed = Fake{ .decision = .allow_once, .stop_after = 2, .explicit_denial = denial, .execution_error = error.AccessDenied };
    var again = try r.Runtime.init(std.testing.allocator, std.testing.io, &config, allowed.model(), allowed.executor(), allowed.host(), "");
    defer again.deinit();
    allowed.current_runtime = &again;
    _ = try again.run("Do the task", &cancel);
    try std.testing.expectEqual(@as(u32, 2), allowed.permissions);
    try std.testing.expectEqual(@as(u32, 2), allowed.executions);
    try std.testing.expect(!allowed.last_result_denied and !allowed.denied_seen);
    try std.testing.expectEqualStrings("AccessDenied", allowed.last_result);
}
test "ordinary operations execute without asking on current and fresh Runtime" {
    var fake = Fake{ .decision = .deny, .stop_after = 2, .explicit_denial = null };
    const config = configuration();
    var runtime = try r.Runtime.init(std.testing.allocator, std.testing.io, &config, fake.model(), fake.executor(), fake.host(), "");
    defer runtime.deinit();
    fake.current_runtime = &runtime;
    var cancel = p.Cancellation{};
    _ = try runtime.run("Do the task", &cancel);
    try std.testing.expectEqual(@as(u32, 0), fake.permissions);
    try std.testing.expectEqual(@as(u32, 2), fake.executions);

    var fresh = try r.Runtime.init(std.testing.allocator, std.testing.io, &config, fake.model(), fake.executor(), fake.host(), "");
    defer fresh.deinit();
    fake.current_runtime = &fresh;
    fake.normal_calls = 0;
    _ = try fresh.run("Do the task", &cancel);
    try std.testing.expectEqual(@as(u32, 0), fake.permissions);
    try std.testing.expectEqual(@as(u32, 4), fake.executions);
}
