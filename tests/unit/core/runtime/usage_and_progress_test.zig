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
test "progress checkpoints follow actual tool batches and visible text resets the interval" {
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
            const row = event.tool_started.progress;
            // Opening, ignored reminder, then mid-batch. At 15 a real
            // update precedes the tools and suppresses a duplicate row.
            const expected = !self.child and (self.started == 0 or self.started == 5 or self.started == 10 or self.started == 20);
            try std.testing.expectEqual(expected, row != null);
            if (row) |r| {
                try std.testing.expect(r.chinese);
                try std.testing.expectEqual(@as(u8, if (self.started == 0) 0 else 5), r.reads);
                try std.testing.expectEqual(self.started, r.prior_calls + r.total());
            }
            self.started += 1;
        }

        fn call(raw: *anyopaque, a: std.mem.Allocator, req: p.Request, sink: p.ModelSink) !p.Outcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const i = self.rounds;
            self.rounds += 1;
            try std.testing.expectEqual(p.Purpose.normal, req.purpose);
            try std.testing.expectEqual(!self.child, std.mem.indexOf(u8, req.system, Runtime.progress_guidance) != null);
            const cue = !self.child and (i == 2 or i == 4 or i == batches.len or i == batches.len + 1);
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
                    // The retry dispatches another tool. The pending report
                    // must keep its language and all five preceding reads.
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
        var rows: usize = 0;
        for (parsed.value.messages) |message| for (message.blocks) |block| {
            if (block == .tool_result and block.tool_result.progress != null) rows += 1;
        };
        try std.testing.expectEqual(@as(usize, if (child) 0 else 4), rows);
        var users: usize = 0;
        for (runtime.messages()) |message| if (message.role == .user) {
            users += 1;
        };
        try std.testing.expectEqual(@as(usize, 1), users);
    }
}

test "elapsed time alone prompts a check and sending the reminder never resets progress" {
    var f = RetryFixture{};
    var config = RetryFixture.configForTest();
    var rt = try f.init(&config);
    defer rt.deinit();
    try Runtime.appendContextMessage(rt.arena.allocator(), &rt.history, "result");
    var task = Runtime.Task{ .progress = .{ .stage = .{ .commands = 1 }, .last_report = Io.Clock.awake.now(rt.io) } };
    try std.testing.expectEqual(100, rt.noteProgressGap(&task, 100));
    task.progress.last_report = task.progress.last_report.?.subDuration(.fromMilliseconds(60_001));
    try std.testing.expect(rt.noteProgressGap(&task, 100) > 100);
    try std.testing.expectEqualDeep(Runtime.progress_checkpoint, rt.messages()[1]);
    try std.testing.expect(task.progress.due(rt.io));
    try std.testing.expectEqual(100, rt.noteProgressGap(&task, 100));
    task.progress.reportedNow(rt.io);
    try std.testing.expect(!task.progress.due(rt.io));
    // Waiting for approval alone adds no new progress.
    task.progress.last_report = task.progress.last_report.?.subDuration(.fromMilliseconds(60_001));
    try std.testing.expect(!task.progress.due(rt.io));
    try std.testing.expect(task.progress.beforeTool(rt.io, "bash", true) == null);
    task.progress.reportedNow(rt.io);
    task.progress.stage.reads = 4;
    try std.testing.expect(!task.progress.due(rt.io));
    task.progress.stage.failed = 1;
    try std.testing.expect(task.progress.due(rt.io));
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
    };
    for ([_]bool{ false, true }) |child| {
        for (0..3) |n| {
            var exec = stub.executor;
            exec.schemas = tools[0..n];
            var rt = try Runtime.init(std.testing.allocator, std.testing.io, &config, stub.model, exec, .{ .audience = if (child) .parent else .user }, "");
            defer rt.deinit();
            try std.testing.expectEqual(!child and n > 0, std.mem.find(u8, rt.system, Runtime.memory_guidance) != null);
            try std.testing.expectEqual(!child and n > 1, std.mem.find(u8, rt.system, Runtime.delegation_guidance) != null);
            try std.testing.expectEqual(!child, std.mem.find(u8, rt.system, Runtime.progress_guidance) != null);
            try std.testing.expect(std.mem.find(u8, rt.system, "Do not bypass project memory protections") != null);
        }
    }
    try std.testing.expect(std.mem.find(u8, Runtime.memory_guidance, "leave memory unchanged unless") != null);
}

test "progress checkpoint skips tight budgets and gives steering priority" {
    var f = RetryFixture{};
    var config = RetryFixture.configForTest();
    var rt = try f.init(&config);
    defer rt.deinit();
    var task = Runtime.Task{ .progress = .{ .stage = .{ .reads = progress_policy.interval } } };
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

test "restoring a built-in prompt updates progress guidance while preserving quoted memory" {
    var f = RetryFixture{};
    var config = RetryFixture.configForTest();
    var rt = try f.init(&config);
    defer rt.deinit();
    var saved = try rt.checkpoint();
    const prefix = "You are ThinAgent, a coding assistant.\n\n";
    const suffix = "\n\nAuthorization: unchanged\n\"" ++ Runtime.old_progress_guidance ++ "\"";
    saved.system = prefix ++ Runtime.old_progress_guidance ++ suffix;
    try rt.restoreCheckpoint(saved);
    try std.testing.expectEqualStrings(prefix ++ Runtime.progress_guidance ++ suffix, rt.system);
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
        "At each meaningful milestone, before the next group of tools",
        "what you found or completed, why it matters, and what you will do next and why",
        "If the last message is a progress checkpoint",
        "visible text alongside the next tool calls",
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
        "Thin instructions v2",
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

test "stage changes use confirmed activity and distinguish failed operations" {
    var row = p.StageProgress{ .chinese = progress_policy.usesChinese("请检查文档") };
    try std.testing.expect(row.chinese);
    try std.testing.expect(!progress_policy.usesChinese("inspect"));
    row.record("read_file", false);
    try std.testing.expect(row.changesPhase("edit_file"));
    try std.testing.expect(!row.changesPhase("read_file"));
    row.record("edit_file", true);
    try std.testing.expectEqual(@as(u8, 1), row.failed);
    try std.testing.expect(!row.changesPhase("bash"));
    row.record("write_file", false);
    try std.testing.expect(row.changesPhase("bash"));
    try std.testing.expect(!row.changesPhase("edit_file"));
}
