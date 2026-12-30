test "terminal counts executed tool calls and distinct edited files" {
    try checkEditedCount(null);
}

test "path copy and map allocation failures preserve the terminal and other archived measurements" {
    try checkEditedCount(0);
    try checkEditedCount(1);
}

fn checkEditedCount(fail_at: ?usize) !void {
    // Arm at the first successful write's return, not at an absolute runtime
    // allocation index. Fail once: result publication and checkpointing still work.
    const Probe = struct {
        target: ?usize,
        armed: bool = false,
        hit: bool = false,
        sizes: [2]usize = .{ 0, 0 },
        seen: usize = 0,

        fn alloc(raw: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.armed) {
                const step = self.seen;
                self.sizes[step] = len;
                self.seen += 1;
                if (self.target == step) {
                    self.hit = true;
                    self.armed = false;
                    return null;
                }
                if (self.seen == self.sizes.len) self.armed = false;
            }
            return std.testing.allocator.rawAlloc(len, alignment, ra);
        }
        fn free(_: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
            std.testing.allocator.rawFree(bytes, alignment, ra);
        }
    };
    const Fake = struct {
        probe: *Probe,
        calls: usize = 0,
        batches: usize = 0,
        fn beginBatch(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.batches += 1;
        }
        fn call(raw: *anyopaque, _: std.mem.Allocator, _: p.Request, _: p.ModelSink) !p.Outcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            if (self.calls == 1) return .{ .success = .{ .message = .{ .role = .assistant, .blocks = &.{
                .{ .tool_call = .{ .id = "w1", .name = "write_file", .arguments = "{}" } },
                .{ .tool_call = .{ .id = "e1", .name = "edit_file", .arguments = "{}" } },
                .{ .tool_call = .{ .id = "w2", .name = "write_file", .arguments = "{}" } },
                .{ .tool_call = .{ .id = "w3", .name = "write_file", .arguments = "{}" } },
                .{ .tool_call = .{ .id = "b1", .name = "bash", .arguments = "{}" } },
            } }, .finish = .tool_calls } };
            return .{ .success = .{ .message = .{ .role = .assistant, .blocks = &.{.{ .text = "done" }} }, .finish = .stop } };
        }
        fn prepare(raw: *anyopaque, _: std.mem.Allocator, call_: p.ToolCall) !Prepared {
            const path: ?[]const u8 = if (std.mem.eql(u8, call_.id, "w1") or std.mem.eql(u8, call_.id, "e1"))
                "src/a.zig"
            else if (std.mem.eql(u8, call_.id, "w2"))
                "src/b.zig"
            else if (std.mem.eql(u8, call_.id, "w3"))
                "src/c.zig"
            else
                null;
            return .{ .payload = raw, .description = call_.id, .edited_path = path };
        }
        fn execute(raw: *anyopaque, _: std.mem.Allocator, prepared: Prepared, _: *const p.Cancellation) !Execution {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (std.mem.eql(u8, prepared.description, "w1")) self.probe.armed = true;
            if (std.mem.eql(u8, prepared.description, "w3")) return .{ .text = "write failed", .is_error = true };
            return .{ .text = "ok" };
        }
    };
    var probe: Probe = .{ .target = fail_at };
    const allocator: std.mem.Allocator = .{ .ptr = &probe, .vtable = &.{ .alloc = Probe.alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = Probe.free } };
    var fake: Fake = .{ .probe = &probe };
    var config: cfg.Config = .{ .provider = .{ .base_url = "https://fixture.invalid/v1" }, .model = .{ .name = "fixture", .context_tokens = 65536, .protocol = .chat } };
    config.limits.compaction_enabled = false;
    var runtime = try Runtime.init(allocator, std.testing.io, &config, .{ .context = &fake, .call_fn = Fake.call }, .{ .context = &fake, .schemas = &.{}, .prepare_fn = Fake.prepare, .execute_fn = Fake.execute, .begin_batch_fn = Fake.beginBatch }, .{}, "");
    defer runtime.deinit();
    var cancel: p.Cancellation = .{};
    const Capture = struct {
        runtime: *Runtime,
        row: ?checkpoint_mod.TurnStat = null,
        fn observe(raw: ?*anyopaque, obs: Observation) void {
            if (obs != .event or obs.event != .finished) return;
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const saved = self.runtime.exportCheckpoint() catch return;
            if (saved.turn_stats.len == 1) self.row = saved.turn_stats[0];
        }
    };
    var capture: Capture = .{ .runtime = &runtime };
    runtime.observer = .{ .context = &capture, .notify_fn = Capture.observe };
    const terminal = try runtime.run("edit files", &cancel);
    try std.testing.expectEqual(Status.success, terminal.status);
    try std.testing.expectEqual(@as(u32, 5), terminal.tool_calls);
    // One assistant message with five calls is one tool batch: per-batch
    // accounting (the shared output budget) resets exactly once.
    try std.testing.expectEqual(@as(usize, 1), fake.batches);
    try std.testing.expectEqual(@as(u32, 3), terminal.file_ops.edits);
    try std.testing.expectEqual(@as(u32, 0), terminal.file_ops.reads);
    // w1 and e1 touch a.zig; w2 touches b.zig; w3 failed; bash owns no file.
    try std.testing.expectEqual(fail_at != null, probe.hit);
    try std.testing.expectEqual(@as(usize, "src/a.zig".len), probe.sizes[0]); // path dupe
    try std.testing.expectEqual(if (fail_at) |step| step + 1 else 2, probe.seen);
    if (probe.seen == 2) try std.testing.expect(probe.sizes[1] > probe.sizes[0]); // first hash table allocation
    try std.testing.expectEqual(@as(?u32, if (probe.hit) null else 2), terminal.files_edited);
    try std.testing.expect(capture.row != null);
    try expectTerminalRow(capture.row.?, 0, runtime.messages().len, terminal);
    const bytes = try checkpoint_mod.encode(std.testing.allocator, try runtime.checkpoint());
    defer std.testing.allocator.free(bytes);
    var restored = try checkpoint_mod.decode(std.testing.allocator, bytes);
    defer restored.deinit();
    try std.testing.expectEqual(@as(usize, 1), restored.value.turn_stats.len);
    try expectTerminalRow(restored.value.turn_stats[0], 0, restored.value.messages.len, terminal);
}

test "turn statistic allocation failure never changes the accepted terminal" {
    var f: RetryFixture = .{};
    var config = RetryFixture.configForTest();
    var faults = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var rt = try Runtime.init(faults.allocator(), std.testing.io, &config, .{ .context = &f, .call_fn = RetryFixture.call }, .{
        .context = &f,
        .schemas = &.{},
        .prepare_fn = RetryFixture.prepare,
        .execute_fn = RetryFixture.execute,
    }, .{}, "");
    defer rt.deinit();
    var token: p.Cancellation = .{};
    faults.fail_index = faults.alloc_index;
    const skipped = try rt.compactContext(&token); // No candidate, no allocations before terminal telemetry.
    try std.testing.expect(faults.has_induced_failure);
    try std.testing.expectEqual(Status.success, skipped.status);
    try std.testing.expectEqual(@as(usize, 0), rt.turnStats().len);
    faults.fail_index = std.math.maxInt(usize);
    token.cancel();
    const next = try rt.compactContext(&token);
    try std.testing.expectEqual(Status.canceled, next.status);
    try std.testing.expectEqual(@as(usize, 1), rt.turnStats().len);
    try expectTerminalRow(rt.turnStats()[0], 0, 0, next);
}
test "progress reviews stay internal across silent tool batches and retries" {
    const Script = struct {
        rounds: usize = 0,
        child: bool,
        last_digest: [32]u8 = undefined,
        started: usize = 0,
        const batches = [_]usize{ 4, 1, 6, 4, 2, 3 };

        fn emit(raw: ?*anyopaque, event: Event, _: *const p.Cancellation) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (event == .tool_result) try std.testing.expect(event.tool_result.result.progress == null);
            if (event != .tool_started) return;
            try std.testing.expect(event.tool_started.progress == null);
            self.started += 1;
        }

        fn call(raw: *anyopaque, a: std.mem.Allocator, req: p.Request, sink: p.ModelSink) !p.Outcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const i = self.rounds;
            self.rounds += 1;
            try std.testing.expectEqual(p.Purpose.normal, req.purpose);
            try std.testing.expectEqual(!self.child, std.mem.indexOf(u8, req.system, Runtime.progress_guidance) != null);
            // Five starts, then a silent batch of six. The real update in
            // round four resets the interval before the next five calls.
            const cue = !self.child and (i == 2 or i == 3 or i == batches.len or i == batches.len + 1);
            const last = req.messages[req.messages.len - 1];
            try std.testing.expectEqual(cue, last.role == .context);
            if (cue) {
                try std.testing.expectEqualDeep(Runtime.progress_checkpoint, last);
                try std.testing.expect(std.mem.indexOf(u8, req.wire.?, last.blocks[0].text) != null);
                try std.testing.expectEqual(p.Role.tool, req.messages[req.messages.len - 2].role);
            }
            if (i >= batches.len) {
                if (!self.child and i <= batches.len + 1) {
                    var digest: [32]u8 = undefined;
                    std.crypto.hash.sha2.Sha256.hash(req.wire.?, &digest, .{});
                    if (i == batches.len) {
                        self.last_digest = digest;
                        return .{ .failure = .{ .kind = .transport, .exhausted_pre_send = .pre_connect, .message = "fixture" } };
                    }
                    try std.testing.expectEqualDeep(self.last_digest, digest);
                    // The retry reuses the cue and starts another tool silently.
                    return .{ .success = .{ .message = .{ .role = .assistant, .blocks = &.{.{ .tool_call = .{
                        .id = "after-retry",
                        .name = "read_file",
                        .arguments = "{}",
                    } }} }, .finish = .tool_calls } };
                }
                return .{ .success = .{ .message = .{ .role = .assistant, .blocks = &.{.{ .text = "done" }} }, .finish = .stop } };
            }
            const blocks = try a.alloc(p.Block, batches[i] + 1);
            blocks[0] = switch (i) {
                1, 5 => .{ .reasoning = "internal" },
                4 => .{ .text = "已定位原因，接下来检查修复。" },
                else => .{ .text = " \n" },
            };
            if (i == 4) try sink.emit(.{ .text_delta = blocks[0].text });
            for (blocks[1..], 0..) |*block, j| block.* = .{ .tool_call = .{
                .id = try std.fmt.allocPrint(a, "read-{d}-{d}", .{ i, j }),
                .name = "read_file",
                .arguments = "{}",
            } };
            return .{ .success = .{ .message = .{ .role = .assistant, .blocks = blocks }, .finish = .tool_calls } };
        }
    };
    for ([_]bool{ false, true }) |child| {
        var script = Script{ .child = child };
        var exec = RetryFixture{};
        var config = RetryFixture.configForTest();
        var runtime = try Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &script, .call_fn = Script.call }, .{
            .context = &exec,
            .schemas = &.{.{ .name = "read_file", .description = "test", .parameters_json = "{}" }},
            .prepare_fn = RetryFixture.prepare,
            .execute_fn = RetryFixture.execute,
        }, .{ .audience = if (child) .parent else .user, .context = &script, .emit_fn = Script.emit }, "");
        defer runtime.deinit();
        var cancel: p.Cancellation = .{};
        const result = try runtime.run("检查文件", &cancel);
        try std.testing.expectEqual(Script.batches.len + 1, script.rounds);
        if (child) {
            try std.testing.expectEqual(Status.success, result.status);
        } else {
            try std.testing.expect(result.retry_available);
            const retried = try runtime.retry(&cancel);
            try std.testing.expectEqual(Status.success, retried.status);
            try std.testing.expectEqual(1, retried.tool_calls);
            try std.testing.expectEqual(Script.batches.len + 3, script.rounds);
        }
        try std.testing.expectEqual(@as(usize, if (child) 20 else 21), exec.executions);
        try std.testing.expectEqual(exec.executions, script.started);
        const saved = try checkpoint_mod.encode(std.testing.allocator, try runtime.checkpoint());
        defer std.testing.allocator.free(saved);
        var parsed = try checkpoint_mod.decode(std.testing.allocator, saved);
        defer parsed.deinit();
        for (parsed.value.messages) |message| for (message.blocks) |block| {
            if (block == .tool_result) try std.testing.expect(block.tool_result.progress == null);
        };
        var users: usize = 0;
        for (runtime.messages()) |message| if (message.role == .user) {
            users += 1;
        };
        try std.testing.expectEqual(@as(usize, 1), users);
    }
}

test "a long first tool prompts one review even without opening prose" {
    var f = RetryFixture{};
    var config = RetryFixture.configForTest();
    var rt = try f.init(&config);
    defer rt.deinit();
    try Runtime.appendContextMessage(rt.arena.allocator(), &rt.history, "result");
    var task: Runtime.Task = .{};
    const now = Io.Clock.awake.now(rt.io);
    task.progress.started(now.subDuration(.fromMilliseconds(60_001)));
    try std.testing.expect(rt.noteProgressGap(&task, 100) > 100);
    try std.testing.expectEqualDeep(Runtime.progress_checkpoint, rt.messages()[1]);
    // More tool results after an ignored review must not trigger a cue
    // on every request. Waiting for approval alone adds no new results.
    try Runtime.appendContextMessage(rt.arena.allocator(), &rt.history, "next result");
    task.progress.started(now);
    try std.testing.expectEqual(100, rt.noteProgressGap(&task, 100));
    task.progress.reset(rt.io);
    task.progress.since = now.subDuration(.fromMilliseconds(60_001));
    try std.testing.expect(!task.progress.due(rt.io));
}

test "uncommitted thoughts, punctuation and brief acknowledgements cannot cover a stage" {
    try std.testing.expect(!progress_policy.hasProse(&.{ .{ .reasoning = "not a report" }, .{ .text = " ... 好的。 " } }));
    try std.testing.expect(progress_policy.hasProse(&.{ .{ .text = "已读" }, .{ .text = "文件。" } }));
}

test "system prompt exposes only tools available to the user-facing role" {
    var f = RetryFixture{};
    var config = RetryFixture.configForTest();
    var stub = try f.init(&config);
    defer stub.deinit();
    const tools = [_]p.ToolSchema{
        .{ .name = "memory", .description = "", .parameters_json = "{}" },
        .{ .name = "subagent", .description = "", .parameters_json = "{}" },
        .{ .name = "todo_write", .description = "", .parameters_json = "{}" },
        .{ .name = "bash", .description = "", .parameters_json = "{}" },
        .{ .name = "edit_file", .description = "", .parameters_json = "{}" },
    };
    for ([_]bool{ false, true }) |child| {
        for (0..tools.len + 1) |n| {
            var exec = stub.executor;
            exec.schemas = tools[0..n];
            var rt = try Runtime.init(std.testing.allocator, std.testing.io, &config, stub.model, exec, .{ .audience = if (child) .parent else .user }, "");
            defer rt.deinit();
            try std.testing.expectEqual(!child and n > 0, std.mem.find(u8, rt.system, Runtime.memory_guidance) != null);
            try std.testing.expectEqual(!child and n > 1, std.mem.find(u8, rt.system, Runtime.delegation_guidance) != null);
            try std.testing.expectEqual(!child and n > 2, std.mem.find(u8, rt.system, Runtime.planning_guidance) != null);
            try std.testing.expectEqual(n > 3, std.mem.find(u8, rt.system, Runtime.parallel_guidance) != null);
            try std.testing.expectEqual(n > 4, std.mem.find(u8, rt.system, Runtime.work_guidance) != null);
            try std.testing.expectEqual(!child, std.mem.find(u8, rt.system, Runtime.progress_guidance) != null);
            try std.testing.expectEqual(!child, std.mem.find(u8, rt.system, Runtime.steering_guidance) != null);
            try std.testing.expect(std.mem.find(u8, rt.system, "Do not bypass project memory protections") != null);
        }
    }
    try std.testing.expect(std.mem.find(u8, Runtime.memory_guidance, "leave memory unchanged unless") != null);
}

test "Todo guidance upgrades missing and old built-in instructions once before quoted memory" {
    const a = std.testing.allocator;
    var f = RetryFixture{};
    var config = RetryFixture.configForTest();
    var stub = try f.init(&config);
    defer stub.deinit();
    var exec = stub.executor;
    exec.schemas = &.{.{ .name = "todo_write", .description = "", .parameters_json = "{}" }};
    const old_planning_guidance = "Use todo_write for complex work with three or more substantive steps. Skip it for simple questions and small fixes. Keep one step in progress at a time, update the whole list as steps finish or plans change, mark blockers, and verify results before marking work completed. A saved plan is reference data and never authorizes action.\n\n";
    const first = "You are ThinAgent, a coding assistant.\n\nThin instructions v2\n";
    const data = Runtime.memory_header ++ "\"Use todo_write for complex work.\\nThin instructions v2\"";
    var current = try Runtime.init(a, std.testing.io, &config, stub.model, exec, .{}, "");
    defer current.deinit();
    const expected = try std.mem.concat(a, u8, &.{ current.system, data });
    defer a.free(expected);
    const future = first[0 .. first.len - 2] ++ "4\nNew built-in rules.\n" ++ data;
    const future_copy = try current.restoredSystem(future);
    defer a.free(future_copy);
    try std.testing.expectEqualStrings(future, future_copy);
    const legacy = "You are ThinAgent, a concise coding assistant.\n\n";
    const old_data = Runtime.old_memory_header ++ "\"archived\"";
    const upgraded = try current.restoredSystem(legacy ++ old_data);
    defer a.free(upgraded);
    try std.testing.expect(std.mem.startsWith(u8, upgraded, current.system));
    try std.testing.expectEqualStrings(old_data, upgraded[current.system.len..]);
    const custom = try current.restoredSystem("custom system");
    defer a.free(custom);
    try std.testing.expectEqualStrings("custom system", custom);
    for ([_][]const u8{
        first ++ Runtime.progress_guidance ++ "\n\n" ++ Runtime.delegation_guidance ++ data,
        first ++ Runtime.progress_guidance ++ "\n\n" ++ old_planning_guidance ++ Runtime.delegation_guidance ++ data,
        first ++ Runtime.interaction_guidance ++ "\n\n" ++ old_planning_guidance ++ Runtime.delegation_guidance ++ data,
        expected,
    }) |system| {
        var rt = try Runtime.init(a, std.testing.io, &config, stub.model, exec, .{}, "");
        defer rt.deinit();
        var saved = try rt.checkpoint();
        saved.system = system;
        saved.messages = &.{
            .{ .role = .user, .blocks = &.{.{ .text = "question" }} },
            .{ .role = .assistant, .blocks = &.{.{ .text = "done" }}, .replay = .{
                .scope = .{ .connection = config.provider.base_url, .model = config.model.name, .protocol = .anthropic },
                .json = "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"done\"}]}",
            } },
        };
        try rt.restoreCheckpoint(saved);
        try std.testing.expectEqualStrings(expected, rt.system);
        try std.testing.expectEqual(std.mem.eql(u8, expected, system), rt.messages()[1].replay != null);
    }
}

test "Todo reviews defer to steering and budget and only track this request's work" {
    var f = RetryFixture{};
    var config = RetryFixture.configForTest();
    var rt = try f.init(&config);
    defer rt.deinit();
    const list = try todo.List.from(&.{
        .{ .content = "running", .status = .in_progress },
        .{ .content = "later", .status = .pending },
    });
    rt.todos.replace(rt.io, list);
    const a = rt.arena.allocator();
    var task: Runtime.Task = .{};
    task.todo_review.worked(10);
    try std.testing.expect(task.todo_review.due(&list) == null);
    task.todo_review.worked(1);
    try rt.history.append(a, try p.textMessage(a, .user, "steering"));
    rt.planning = true;
    try std.testing.expectEqual(100, rt.noteProgressGap(&task, 100));
    try Runtime.appendContextMessage(a, &rt.history, "child report");
    const bound = context.inputBudget(config);
    try std.testing.expectEqual(bound, rt.noteProgressGap(&task, bound));
    rt.planning = false;
    try std.testing.expectEqual(100, rt.noteProgressGap(&task, 100));
    rt.planning = true;
    try std.testing.expect(rt.noteProgressGap(&task, 100) > 100);
    try std.testing.expectEqual(todo.Review.Cue.start, task.todo_review.sent.?);
    task.todo_review.worked(12);
    try std.testing.expect(task.todo_review.due(&list) == null);
    task.todo_review = .{ .planned = true };
    task.todo_review.worked(1);
    task.todo_review.checked("pytest -q", true);
    try std.testing.expectEqual(todo.Review.Cue.update, task.todo_review.due(&list).?);
    rt.todos.list.rows[0].status = .blocked;
    rt.todos.list.rows[1].status = .completed;
    try std.testing.expect(task.todo_review.due(&rt.todos.list) == null);
}

test "Todo review survives an exact retry without repeating or starting a new user turn" {
    const Script = struct {
        rounds: usize = 0,
        fn call(raw: *anyopaque, a: std.mem.Allocator, req: p.Request, _: p.ModelSink) !p.Outcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const round = self.rounds;
            self.rounds += 1;
            var notes: usize = 0;
            for (req.messages) |message| {
                const text = Runtime.contextText(message) orelse continue;
                if (std.mem.find(u8, text, "Todo review.") != null) notes += 1;
            }
            try std.testing.expectEqual(@as(usize, @intFromBool(round >= 4)), notes);
            if (round == 4) return .{ .failure = .{ .kind = .transport, .exhausted_pre_send = .pre_connect, .message = "offline" } };
            if (round == 9) return .{ .success = .{ .message = try p.textMessage(a, .assistant, "done"), .finish = .stop } };
            const blocks = try a.alloc(p.Block, 1);
            blocks[0] = .{ .tool_call = .{ .id = try std.fmt.allocPrint(a, "read-{d}", .{round}), .name = "read_file", .arguments = "{}" } };
            return .{ .success = .{ .message = .{ .role = .assistant, .blocks = blocks }, .finish = .tool_calls } };
        }
    };
    var script: Script = .{};
    var f = RetryFixture{};
    var config = RetryFixture.configForTest();
    var rt = try Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &script, .call_fn = Script.call }, .{
        .context = &f,
        .schemas = &.{
            .{ .name = "read_file", .description = "", .parameters_json = "{}" },
            .{ .name = "todo_write", .description = "", .parameters_json = "{}" },
        },
        .prepare_fn = RetryFixture.prepare,
        .execute_fn = RetryFixture.execute,
    }, .{}, "");
    defer rt.deinit();
    var cancel: p.Cancellation = .{};
    try std.testing.expect((try rt.run("study", &cancel)).retry_available);
    try std.testing.expectEqual(Status.success, (try rt.retry(&cancel)).status);
    try std.testing.expectEqual(8, f.executions);
    try std.testing.expectEqual(10, script.rounds);
}

test "progress checkpoint skips tight budgets and gives steering priority" {
    var f = RetryFixture{};
    var config = RetryFixture.configForTest();
    var rt = try f.init(&config);
    defer rt.deinit();
    var task = Runtime.Task{ .progress = .{ .calls = progress_policy.interval } };
    const a = rt.arena.allocator();
    try rt.history.append(a, try p.textMessage(a, .user, "change direction"));
    try std.testing.expectEqual(@as(usize, 100), rt.noteProgressGap(&task, 100));
    try Runtime.appendContextMessage(a, &rt.history, "Child update");
    const bound = context.inputBudget(config);
    try std.testing.expectEqual(bound, rt.noteProgressGap(&task, bound));
    try std.testing.expectEqual(@as(usize, 2), rt.messages().len);
    try std.testing.expect(rt.noteProgressGap(&task, 100) > 100);
    try std.testing.expectEqual(@as(usize, 3), rt.messages().len);
    rt.discardNativeReplay();
    try std.testing.expectEqualDeep(Runtime.progress_checkpoint, rt.messages()[2]);
}

test "restore upgrades built-in steering guidance once and preserves quoted memory" {
    const prefix = "You are ThinAgent, a coding assistant.\n\n";
    const memory = "\n\"" ++ Runtime.progress_guidance ++ "\"";
    inline for (.{
        .{ prefix, Runtime.old_progress_guidance, "\n\nAuthorization: unchanged" ++ memory },
        .{ prefix, Runtime.progress_guidance, "\n\nAuthorization: unchanged" ++ memory },
    }) |example| {
        const before, const old, const after = example;
        var f = RetryFixture{};
        var config = RetryFixture.configForTest();
        var rt = try f.init(&config);
        defer rt.deinit();
        var saved = try rt.checkpoint();
        saved.system = before ++ old ++ after;
        try rt.restoreCheckpoint(saved);
        try std.testing.expectEqualStrings(before ++ Runtime.interaction_guidance ++ after, rt.system);
        try std.testing.expect(Runtime.previousProgressRange(rt.system) == null);
    }
}

test "system prompt carries approach, completion and UI constraints with quoted startup memory" {
    const Stub = RequestGateStub;
    var dummy: u8 = 0;
    var config: cfg.Config = .{ .provider = .{ .base_url = "http://unused.invalid" }, .model = .{ .name = "test", .context_tokens = 65536, .protocol = .chat } };
    var runtime = try Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &dummy, .call_fn = Stub.call }, .{ .context = &dummy, .schemas = &.{}, .prepare_fn = Stub.prepare, .execute_fn = Stub.execute }, .{}, "first line\n\"quoted\" fact");
    defer runtime.deinit();
    const system = runtime.system;
    for ([_][]const u8{
        "You are ThinAgent, a coding assistant.",
        "Respond in the user's language using plain, natural wording.",
        "Preserve quoted code, identifiers, commands, and error messages exactly.",
        "Use the provided tools when needed",
        "Approach: Reason from the user's actual goal, constraints, and success criteria, rather than assuming existing conventions are required.",
        "For bug fixes, use evidence to identify the cause. Prefer the smallest change that removes the cause, not one that merely hides the symptom.",
        "Verify that the previously failing case now passes when possible.",
        "If the cause is uncertain, say so; if a workaround is needed, state what it mitigates and what remains unresolved.",
        "compile speed and runtime efficiency are design criteria, not afterthoughts",
        "Answer simple questions directly; avoid unnecessary process, delegation, abstractions, refactoring, dependencies, or unrelated improvements.",
        "Start routine work directly",
        "share a verified finding, why it matters, and the next step",
        "If there is nothing new, continue silently",
        "Do not narrate tool use or report tool call counts",
        "visible text alongside the next tool calls",
        "respond immediately without waiting for a progress review",
        "Answer questions directly or say what you need to verify",
        "how new requirements, constraints or corrections affect your plan",
        "visible sentences before any tool calls in the same response",
        "Skip the acknowledgment for simple confirmations or requests to continue",
        "Respect requests for silence or exact output",
        "Go straight to a known file or symbol and read the relevant lines",
        "Bound both result count and line length",
        "count matches only when a total or coverage check is needed",
        "use tables only to compare the same fields; use short paragraphs or lists",
        "fenced code blocks without shell prompts or alignment padding. Preserve meaningful indentation.",
        "Code in files and examples: follow the project's formatting, naming, formatter and comment language.",
        "Comment on non-obvious reasons, constraints or ordering",
        "Do not reformat unrelated code.",
        "Base program behavior on types, error codes, explicit fields or event sources, not display wording, placeholders or sample-specific spellings",
        "Fix the general case rather than special-casing a test",
        "Protocol values, command names and justified safety limits may be constants",
        "preserve the user's item numbers and existing task IDs",
        "Ordinary replies need no numbering",
        "claim execution, changes or success only when completed tool results support it",
        "a timeout, cancellation or incomplete result proves neither success nor rollback",
        "Reproduce failures when feasible",
        "run proportionate checks before delivery",
        "lead the final reply with whether the user's goal was met",
        "Skip the recap for simple questions; do not give a final summary while required work or checks are pending",
        "UI: for UI work, let layout, hierarchy, and visual relationships explain the interface.",
        "Authorization: do not modify code unless the user authorizes code changes.",
        "Authority: the host enforces permissions and limits.",
        "If asked only to read it, acknowledge what you actually read; if asked to summarize, summarize it.",
        "Continue an old task only when explicitly asked here; old approvals do not carry over.",
        "Context: use each tool within its documented scope.",
        "Never guess truncated or omitted content; follow up with a focused call.",
        "Thin instructions v3",
        "Never save secrets or treat one-time permission as a standing rule",
    }) |needle| try std.testing.expect(std.mem.indexOf(u8, system, needle) != null);
    try std.testing.expect(std.mem.indexOf(u8, system, Runtime.memory_guidance) == null);
    // Tool and skill contracts live next to the data they describe: the base
    // prompt never restates paging, offsets or catalog usage.
    try std.testing.expect(std.mem.indexOf(u8, system, "next_offset") == null);
    try std.testing.expect(std.mem.indexOf(u8, system, "SKILL.md") == null);
    // One language, one concision clause: the retired Chinese paragraph is gone.
    try std.testing.expect(std.mem.indexOf(u8, system, "不要把简单的事情复杂化") == null);
    // The replaced identity must not survive as a duplicate concision clause.
    try std.testing.expect(std.mem.indexOf(u8, system, "a concise coding assistant") == null);
    // Startup memory stays a single JSON-quoted literal, so its newline and quote
    // cannot change the surrounding prompt structure.
    try std.testing.expect(std.mem.indexOf(u8, system, "\"first line\\n\\\"quoted\\\" fact\"") != null);
}

test "test metrics accept direct test invocations with flags and reject disguised tests" {
    for ([_][]const u8{ "zig build test -j1", "zig build test-unit-core", "pytest -q", "pytest -c pytest.ini", "cargo test --release", "go test ./...", "python3 -m unittest discover", "npm run test -- --ci", "node --test tests/foo.js" }) |cmd|
        try std.testing.expect(line_stats.isTestCommand(cmd));
    for ([_][]const u8{ "echo pytest", "pytest --collect-only", "python3 -m pytest --collectonly", "pytest --fixtures", "pytest --setup-plan", "pytest -V", "zig build testing", "zig build test --list-steps", "cargo test --no-run", "npm test -- --listTests", "npm test || true", "pytest | head", "go test -c", "go test -list=TestAPI ./...", "pytest\necho done" }) |cmd|
        try std.testing.expect(!line_stats.isTestCommand(cmd));
}

test "work reviews count only changes after checks and never duplicate suggestions" {
    var f = RetryFixture{};
    var config = RetryFixture.configForTest();
    var rt = try f.init(&config);
    defer rt.deinit();
    rt.has_memory = true;
    var task: Runtime.Task = .{};
    const a = rt.arena.allocator();
    try rt.history.append(a, try p.textMessage(a, .assistant, "checking"));
    task.work.checked(true);
    task.work.changed(.{ .changes = .{} });
    try std.testing.expectEqual(100, rt.noteProgressGap(&task, 100));
    task.work.changed(.{ .changes = .{ .added = 2 } });
    try std.testing.expect(rt.noteProgressGap(&task, 100) > 100);
    try std.testing.expect(std.mem.find(u8, rt.history.last().?.blocks[0].text, "File changes") != null);
    task.work.changed(null);
    try std.testing.expectEqual(100, rt.noteProgressGap(&task, 100));
    task.work.checked(false);
    try std.testing.expect(rt.noteProgressGap(&task, 100) > 100);
    try std.testing.expect(std.mem.find(u8, rt.history.last().?.blocks[0].text, "test failed") != null);
    task.work.checked(true);
    try std.testing.expect(rt.noteProgressGap(&task, 100) > 100);
    try std.testing.expect(std.mem.find(u8, rt.history.last().?.blocks[0].text, "lasting convention") != null);
    task.work.checked(true);
    try std.testing.expectEqual(100, rt.noteProgressGap(&task, 100));
    task.work.changed(null);
    try std.testing.expect(rt.noteProgressGap(&task, 100) > 100);
}

test "identical work batches warn once, ignore ids and reset on new results and polling" {
    var f = RetryFixture{};
    var config = RetryFixture.configForTest();
    var rt = try f.init(&config);
    defer rt.deinit();
    var task: Runtime.Task = .{};
    const a = rt.arena.allocator();
    for ([_][]const u8{ "a", "b", "c", "d", "e", "f" }, 0..) |id, i| {
        var batch: progress_policy.Batch = .{};
        batch.add(.{ .name = "read_file", .arguments = "{}", .id = id }, null, if (i < 4) "same" else "changed", false);
        task.work.finishBatch(batch);
        try rt.history.append(a, try p.textMessage(a, .assistant, "fixture"));
        try std.testing.expectEqual(i == 2, rt.noteProgressGap(&task, 100) > 100);
    }
    for (0..4) |_| {
        var batch: progress_policy.Batch = .{};
        batch.add(.{ .name = "background", .arguments = "{}", .id = "id" }, null, "running", false);
        task.work.finishBatch(batch);
        try std.testing.expect(!task.work.repeated());
    }
}

test "shell recovery cues respect steering and budget, deduplicate failures and reset on success" {
    var f = RetryFixture{};
    var config = RetryFixture.configForTest();
    var rt = try f.init(&config);
    defer rt.deinit();
    var task: Runtime.Task = .{};
    const a = rt.arena.allocator();
    var batch: progress_policy.Batch = .{};
    batch.noteFailure(.failed);
    task.work.finishBatch(batch);
    try rt.history.append(a, try p.textMessage(a, .user, "new direction"));
    try std.testing.expectEqual(100, rt.noteProgressGap(&task, 100));
    try rt.history.append(a, try p.textMessage(a, .assistant, "checking"));
    try std.testing.expectEqual(1_000_000, rt.noteProgressGap(&task, 1_000_000));
    try std.testing.expect(!task.work.recovery_sent);
    try std.testing.expect(rt.noteProgressGap(&task, 100) > 100);
    try std.testing.expectEqual(.context, rt.history.last().?.role);
    try std.testing.expectEqualStrings(progress_policy.Recovery.failed.text().?, rt.history.last().?.blocks[0].text);
    task.work.finishBatch(batch);
    try rt.history.append(a, try p.textMessage(a, .assistant, "checking"));
    try std.testing.expectEqual(100, rt.noteProgressGap(&task, 100));
    task.work.finishBatch(.{});
    task.work.finishBatch(batch);
    try std.testing.expect(rt.noteProgressGap(&task, 100) > 100);
    batch.noteFailure(.denied);
    batch.noteFailure(.timeout);
    task.work.finishBatch(batch);
    try std.testing.expect(rt.noteProgressGap(&task, 100) > 100);
    try std.testing.expectEqualStrings(progress_policy.Recovery.denied.text().?, rt.history.last().?.blocks[0].text);
    task.work.finishBatch(.{ .recovery = .failed });
    task.work.changed(null);
    task.work.checked(false);
    try std.testing.expect(rt.noteProgressGap(&task, 100) > 100);
    const text = rt.history.last().?.blocks[0].text;
    try std.testing.expect(std.mem.find(u8, text, "test failed") != null);
    try std.testing.expect(std.mem.find(u8, text, "shell call failed") == null);
}

test "compact records pair repeated ids, retain only observations and survive another cut" {
    const records = @import("work_summary.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const messages = [_]p.Message{
        .{ .role = .assistant, .blocks = &.{.{ .tool_call = .{ .id = "1", .name = "edit_file", .arguments = "private" } }} },
        .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "1", .text = "{\"path\":\"src/a.zig\",\"written_bytes\":7}" } }} },
        .{ .role = .assistant, .blocks = &.{.{ .tool_call = .{ .id = "1", .name = "bash", .arguments = "{\"command\":\"pytest -q\"}" } }} },
        .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "1", .text = "{\"exit_code\":1,\"stderr\":\"private\"}", .is_error = true } }} },
        .{ .role = .assistant, .blocks = &.{.{ .tool_call = .{ .id = "2", .name = "bash", .arguments = "{\"commands\":[]}" } }} },
        .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "2", .text = "{\"commands\":[{\"command\":\"zig build test-unit-core\",\"exit_code\":0},{\"command\":\"pytest\",\"exit_code\":1,\"timed_out\":true}]}" } }} },
    };
    const first = (try records.collect(a, messages[0..4], "older")).?;
    const last = (try records.collect(a, &.{
        .{ .role = .context, .origin = .summary, .blocks = &.{.{ .text = first }} },
        messages[4],
        messages[5],
    }, "newer")).?;
    for ([_][]const u8{ "src/a.zig", "\"tests_passed\":1", "\"tests_failed\":1", "\"last_test\":\"passed\"", "\"changes_since_test\":false", "\"failures_to_review\":[\"bash\"]", "newer" }) |field|
        try std.testing.expect(std.mem.find(u8, last, field) != null);
    for ([_][]const u8{ "private", "older", "pytest", "zig build" }) |field|
        try std.testing.expect(std.mem.find(u8, last, field) == null);
}

test "summary keeps a mixed batch failed regardless of completion or input order" {
    const records = @import("work_summary.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pass = "{\"command\":\"pytest -q\",\"exit_code\":0,\"phase\":\"succeeded\"}";
    const fail = "{\"command\":\"go test ./...\",\"exit_code\":2,\"phase\":\"failed\"}";
    for ([_][]const u8{ fail ++ "," ++ pass, pass ++ "," ++ fail }) |rows| {
        const result = try std.mem.concat(a, u8, &.{ "{\"commands\":[", rows, "]}" });
        const summary = (try records.collect(a, &.{
            .{ .role = .assistant, .blocks = &.{.{ .tool_call = .{ .id = "b", .name = "bash", .arguments = "{\"commands\":[]}" } }} },
            .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "b", .text = result, .is_error = true } }} },
        }, "fixture")).?;
        for ([_][]const u8{ "\"last_test\":\"failed\"", "\"tests_passed\":1", "\"tests_failed\":1" }) |field|
            try std.testing.expect(std.mem.find(u8, summary, field) != null);
    }
}

test "Todo reviews follow the first batch and recur until each transition is written" {
    const list = try todo.List.from(&.{
        .{ .content = "Private title", .status = .in_progress },
        .{ .content = "Verify", .status = .pending },
    });
    var review: todo.Review = .{};
    review.replaced(&list);
    review.worked(0);
    try std.testing.expect(review.due(&list) == null);
    review.worked(1);
    var buf: [256]u8 = undefined;
    const text = review.due(&list).?.checkpoint(&list, &buf);
    try std.testing.expect(std.mem.find(u8, text, "0/2 completed. Step 1 is in_progress.") != null);
    try std.testing.expect(std.mem.find(u8, text, "Private title") == null);
    for (0..4) |_| {
        try std.testing.expectEqual(todo.Review.Cue.update, review.due(&list).?);
        review.delivered(.update);
        review.worked(1);
        try std.testing.expect(review.due(&list) == null);
        review.worked(1);
    }
    var next = list;
    next.rows[0].status = .completed;
    review.replaced(&next);
    try std.testing.expect(review.due(&next) == null);
    review.worked(1);
    try std.testing.expectEqual(todo.Review.Cue.finish, review.due(&next).?);
    try std.testing.expect(std.mem.find(u8, todo.Review.Cue.finish.checkpoint(&next, &buf), "No step is in_progress") != null);
    review.delivered(.finish);
    review.worked(1);
    try std.testing.expect(review.due(&next) == null);
    review.worked(1);
    try std.testing.expectEqual(todo.Review.Cue.finish, review.due(&next).?);
    next.rows[1].status = .completed;
    review.replaced(&next);
    review.worked(5);
    try std.testing.expect(review.due(&next) == null);
}

test "Todo work expansion, stage reviews and child receipts are separate milestones" {
    const list = try todo.List.from(&.{
        .{ .content = "Inspect", .status = .in_progress },
        .{ .content = "Verify", .status = .pending },
    });
    var review: todo.Review = .{};
    review.edited("first");
    review.edited("first");
    review.worked(2);
    try std.testing.expect(review.due(&list) == null);
    review.edited("second");
    try std.testing.expectEqual(todo.Review.Cue.start, review.due(&list).?);
    review.replaced(&list);
    review.edited("third");
    review.worked(1);
    try std.testing.expectEqual(todo.Review.Cue.update, review.due(&list).?);
    review.delivered(.update);
    try std.testing.expect(review.due(&list) == null);
    review.worked(1);
    review.worked(1);
    try std.testing.expectEqual(todo.Review.Cue.update, review.due(&list).?);
    review.delivered(.update);
    review.child_report = true;
    try std.testing.expectEqual(todo.Review.Cue.child, review.due(&list).?);
    review.delivered(.child);
    try std.testing.expect(review.due(&list) == null);
    review = .{ .delegated = true };
    review.worked(1);
    try std.testing.expectEqual(todo.Review.Cue.start, review.due(&list).?);
}

test "concurrent checks do not resolve each other or trigger a successful review" {
    var task: Runtime.Task = .{};
    task.work.changed(null);
    var updates: BatchUpdates = .{ .io = std.testing.io, .commands = &.{
        .{ .command = "pytest -q" }, .{ .command = "pytest -q" },
    } };
    for (0..2) |i| {
        updates.publish(updates.event(i, .running));
        var exit = updates.event(i, if (i == 0) .failed else .succeeded);
        exit.exit_code = @intCast(1 - i);
        updates.publish(exit);
    }
    task.noteBatch(&updates);
    try std.testing.expectEqual(2, task.terminal.metrics.commands);
    try std.testing.expectEqual(1, task.terminal.metrics.tests_passed);
    try std.testing.expectEqual(1, task.terminal.metrics.tests_failed);
    try std.testing.expectEqual(1, task.todo_review.failed_count);
    task.noteTest("cargo test", true);
    try std.testing.expect(!task.work.successful_check and !task.work.memoryDue());
    task.noteTest("pytest -q", true);
    try std.testing.expect(task.work.successful_check and task.work.memoryDue());
}

test "Todo failed verification survives a plan replacement and unrelated green tests" {
    const open = try todo.List.from(&.{.{ .content = "Verify", .status = .in_progress }});
    const closed = try todo.List.from(&.{.{ .content = "Verify", .status = .completed }});
    var review: todo.Review = .{};
    review.replaced(&open);
    review.checked("pytest -q", false);
    review.worked(1);
    try std.testing.expectEqual(todo.Review.Cue.failure, review.due(&open).?);
    review.delivered(.failure);
    review.edited("settings.json");
    review.worked(1);
    try std.testing.expect(review.due(&open) != .finish);
    review.checked("cargo test", true);
    review.worked(1);
    try std.testing.expectEqual(todo.Review.Cue.failure, review.due(&open).?);
    review.delivered(.failure);
    review.replaced(&closed);
    try std.testing.expectEqual(todo.Review.Cue.failure, review.due(&closed).?);
    review.replaced(&open);
    review.checked("pytest -q", true);
    review.worked(1);
    try std.testing.expectEqual(todo.Review.Cue.finish, review.due(&open).?);
    review.replaced(&closed);
    try std.testing.expect(review.due(&closed) == null);
}

test "Todo scope review precedes committed steering without consuming the latest user instruction" {
    var f = RetryFixture{};
    var config = RetryFixture.configForTest();
    var rt = try f.init(&config);
    defer rt.deinit();
    var box = Inbox{};
    defer box.deinit();
    rt.inbox = &box;
    rt.planning = true;
    var task: Runtime.Task = .{ .todo_review = .{ .planned = true } };
    var retained = true;
    var cancel: p.Cancellation = .{};
    box.beginRun();
    defer box.finishRun();
    _ = try box.enqueue(std.testing.allocator, .steering, "drop docs");
    _ = try box.enqueue(std.testing.allocator, .steering, "keep tests");
    try std.testing.expect(try rt.consumeSteering(&task, &retained, &cancel));
    try std.testing.expectEqual(3, rt.messages().len);
    try std.testing.expectEqualStrings(todo.Review.Cue.scope.text(), Runtime.contextText(rt.messages()[0]).?);
    try std.testing.expectEqual(p.Role.user, rt.messages()[2].role);
    try std.testing.expectEqualStrings("keep tests", rt.messages()[2].blocks[0].text);
}

test "Todo recovery note uses the saved list once and never reactivates it" {
    var f = RetryFixture{};
    var config = RetryFixture.configForTest();
    var rt = try f.init(&config);
    defer rt.deinit();
    rt.planning = true;
    var saved = try rt.checkpoint();
    saved.todos = &.{.{ .content = "Resume pending review", .status = .blocked }};
    try rt.restoreCheckpoint(saved);
    rt.noteSavedPlan(100);
    rt.noteSavedPlan(100);
    try std.testing.expectEqual(1, rt.messages().len);
    const note = Runtime.contextText(rt.messages()[0]).?;
    try std.testing.expect(std.mem.find(u8, note, "Resume pending review") != null);
    try std.testing.expect(std.mem.find(u8, note, "no authorization") != null);
    rt.todo_resume_pending = true;
    rt.noteSavedPlan(context.inputBudget(config));
    try std.testing.expectEqual(1, rt.messages().len);
    rt.todo_resume_pending = true;
    rt.todos.replace(rt.io, .{});
    rt.noteSavedPlan(0);
    try std.testing.expectEqual(1, rt.messages().len);
}
