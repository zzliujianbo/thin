test "steering interrupts the automatic child wait; withdrawal retries only the wait" {
    const Fixture = struct {
        box: Inbox = .{},
        withdraw: bool,
        waits: usize = 0,
        calls: usize = 0,
        fn finish(raw: *anyopaque, _: std.mem.Allocator, _: *const p.Cancellation, _: ReportSink) !void {
            const f: *@This() = @ptrCast(@alignCast(raw));
            f.waits += 1;
            if (f.waits != 1) return;
            const id = try f.box.enqueueForRun(std.testing.allocator, .steering, "stop child #1");
            if (f.withdraw) {
                var item = f.box.withdraw(id) orelse return error.ExpectedSteering;
                item.deinit();
            }
            return error.Steered;
        }
        fn call(raw: *anyopaque, _: std.mem.Allocator, req: p.Request, _: p.ModelSink) !p.Outcome {
            const f: *@This() = @ptrCast(@alignCast(raw));
            f.calls += 1;
            if (f.calls == 2) {
                const last = req.messages[req.messages.len - 1];
                try std.testing.expect(last.role == .user and std.mem.eql(u8, last.blocks[0].text, "stop child #1"));
            }
            return .{ .success = .{ .message = .{ .role = .assistant, .blocks = &.{.{ .text = "done" }} }, .finish = .stop } };
        }
    };
    for ([_]bool{ true, false }) |withdraw| {
        var f: Fixture = .{ .withdraw = withdraw };
        defer f.box.deinit();
        var config: cfg.Config = .{ .provider = .{ .base_url = "http://unused.invalid" }, .model = .{ .name = "test", .context_tokens = 65536, .protocol = .chat } };
        var rt = try Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &f, .call_fn = Fixture.call }, .{ .context = &f, .schemas = &.{}, .prepare_fn = RequestGateStub.prepare, .execute_fn = RequestGateStub.execute, .before_finish_fn = Fixture.finish }, .{}, "");
        defer rt.deinit();
        rt.inbox = &f.box;
        var cancel: p.Cancellation = .{};
        const out = try rt.run("start", &cancel);
        try std.testing.expectEqual(Status.success, out.status);
        try std.testing.expectEqual(@as(usize, 2), f.waits);
        try std.testing.expectEqual(if (withdraw) @as(usize, 1) else 2, f.calls);
    }
}

test "subagent report delivery retains producer on history OOM and empty drains do not allocate" {
    const Producer = struct {
        body: []u8,
        pending: bool = false,
        releases: usize = 0,

        fn deliver(raw: *anyopaque, _: std.mem.Allocator, _: *const p.Cancellation, sink: ReportSink) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (!self.pending) return;
            try sink.append(self.body);
            // Model a destructive service release, including invalidating the borrowed bytes.
            self.releases += 1;
            self.pending = false;
            @memset(self.body, 'x');
        }
    };
    const a = std.testing.allocator;
    var bytes: [65536]u8 = @splat('r');
    var source = Producer{ .body = &bytes };
    var config: cfg.Config = .{ .provider = .{ .base_url = "http://unused.invalid" }, .model = .{ .name = "test", .context_tokens = 65536, .protocol = .chat } };
    var faults = std.testing.FailingAllocator.init(a, .{ .fail_index = 0, .resize_fail_index = 0 });
    var rt = try Runtime.init(a, std.testing.io, &config, .{ .context = &source, .call_fn = RequestGateStub.call }, .{ .context = &source, .schemas = &.{}, .prepare_fn = RequestGateStub.prepare, .execute_fn = RequestGateStub.execute }, .{}, "");
    defer rt.deinit();
    rt.arena.child_allocator = faults.allocator();
    var token: p.Cancellation = .{};
    // Empty callbacks cannot even attempt a history allocation.
    for (0..32) |_| try std.testing.expect(!try rt.surfaceReports(Producer.deliver, a, &token));
    try std.testing.expect(!faults.has_induced_failure and rt.arena.queryCapacity() == 0);
    source.pending = true;
    try std.testing.expectError(error.OutOfMemory, rt.surfaceReports(Producer.deliver, a, &token));
    try std.testing.expect(source.pending and source.releases == 0 and rt.history.items.len == 0);
    // Header/block room exists; fail only when copying the large report. The producer
    // remains the owner, and neither a partial context nor its usage change was published.
    faults.fail_index = std.math.maxInt(usize);
    try rt.history.ensureUnusedCapacity(rt.arena.allocator(), 1);
    const scratch = try rt.arena.allocator().alloc(p.Block, 1);
    rt.arena.allocator().free(scratch);
    try std.testing.expect(rt.arena.queryCapacity() < bytes.len);
    faults.fail_index = faults.alloc_index;
    rt.last_context_tokens = 77;
    try std.testing.expectError(error.OutOfMemory, rt.surfaceReports(Producer.deliver, a, &token));
    try std.testing.expect(source.pending and source.releases == 0 and rt.history.items.len == 0);
    try std.testing.expectEqual(@as(?u64, 77), rt.last_context_tokens);
    faults.fail_index = std.math.maxInt(usize);
    try std.testing.expect(try rt.surfaceReports(Producer.deliver, a, &token));
    try std.testing.expect(!source.pending and source.releases == 1 and rt.history.items.len == 1);
    try std.testing.expect(rt.last_context_tokens == null);
    const m = rt.history.items[0];
    try std.testing.expect(m.role == .context and m.blocks.len == 1);
    const text = m.blocks[0].text;
    try std.testing.expect(text.len > bytes.len and std.mem.allEqual(u8, text[text.len - bytes.len ..], 'r'));
    try std.testing.expect(std.mem.allEqual(u8, &bytes, 'x'));
    try std.testing.expect(!try rt.surfaceReports(Producer.deliver, a, &token));
}

test "child report recovery acknowledges only the actual canonical get result, never an OOM placeholder" {
    const Ack = struct {
        count: usize = 0,
        fn commit(raw: *anyopaque, id: u64) void {
            const state: *@This() = @ptrCast(@alignCast(raw));
            std.debug.assert(id == 42);
            state.count += 1;
        }
    };
    var ack: Ack = .{};
    const a = std.testing.allocator;
    var config: cfg.Config = .{ .provider = .{ .base_url = "http://unused.invalid" }, .model = .{ .name = "test", .context_tokens = 65536, .protocol = .chat } };
    var faults = std.testing.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
    var rt = try Runtime.init(a, std.testing.io, &config, .{ .context = &ack, .call_fn = RequestGateStub.call }, .{ .context = &ack, .schemas = &.{}, .prepare_fn = RequestGateStub.prepare, .execute_fn = RequestGateStub.execute, .acknowledge_collection_fn = Ack.commit }, .{}, "");
    defer rt.deinit();
    rt.arena.child_allocator = faults.allocator();
    try rt.history.ensureUnusedCapacity(rt.arena.allocator(), 2);
    const bytes: [65536]u8 = @splat('r');
    try std.testing.expect(rt.arena.queryCapacity() < bytes.len);
    const result: Execution = .{ .text = &bytes, .collection_id = 42 };
    faults.fail_index = faults.alloc_index;
    try std.testing.expectError(error.OutOfMemory, rt.appendResult(.ordinary, "failed-get", result, null, null));
    try std.testing.expect(faults.has_induced_failure and ack.count == 0 and rt.messages().len == 0);
    faults.fail_index = std.math.maxInt(usize);
    try rt.appendResult(.ordinary, "failed-get", .{ .is_error = true, .text = "Result unavailable after execution started" }, null, null);
    try std.testing.expectEqual(@as(usize, 0), ack.count);
    try rt.appendResult(.ordinary, "retry-get", result, null, null);
    try std.testing.expectEqual(@as(usize, 1), ack.count);
    try std.testing.expectEqualStrings(&bytes, rt.messages()[1].blocks[0].tool_result.text);
}

test "subagent approval blocker never records a decision or dispatches a tool" {
    const Fixture = struct {
        calls: usize = 0,
        permissions: usize = 0,
        decisions: usize = 0,
        started: usize = 0,
        fn call(raw: *anyopaque, _: std.mem.Allocator, _: p.Request, _: p.ModelSink) !p.Outcome {
            const f: *@This() = @ptrCast(@alignCast(raw));
            f.calls += 1;
            if (f.calls > 1) return error.UnexpectedRequest;
            return .{ .success = .{ .message = .{ .role = .assistant, .blocks = &.{.{ .tool_call = .{ .id = "blocked", .name = "bash", .arguments = "{}" } }} }, .finish = .tool_calls } };
        }
        fn prepare(raw: *anyopaque, _: std.mem.Allocator, _: p.ToolCall) !Prepared {
            return .{ .payload = raw, .description = "synthetic protected action", .explicit_denial = "requires approval" };
        }
        fn blocked(raw: ?*anyopaque, _: Permission, _: *const p.Cancellation) !Decision {
            const f: *@This() = @ptrCast(@alignCast(raw.?));
            f.permissions += 1;
            return error.ApprovalRequired;
        }
        fn observe(raw: ?*anyopaque, ob: Observation) void {
            const f: *@This() = @ptrCast(@alignCast(raw.?));
            if (ob == .decision) f.decisions += 1;
            if (ob == .event and ob.event == .tool_started) f.started += 1;
        }
    };
    var f: Fixture = .{};
    var config: cfg.Config = .{ .provider = .{ .base_url = "http://unused.invalid" }, .model = .{ .name = "test", .context_tokens = 65536, .protocol = .chat } };
    var rt = try Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &f, .call_fn = Fixture.call }, .{ .context = &f, .schemas = &.{}, .prepare_fn = Fixture.prepare, .execute_fn = RequestGateStub.execute }, .{ .context = &f, .authorize_fn = Fixture.blocked }, "");
    defer rt.deinit();
    rt.observer = .{ .context = &f, .notify_fn = Fixture.observe };
    var token: p.Cancellation = .{};
    const terminal = try rt.run("synthetic child task", &token);
    try std.testing.expectEqual(Status.failed, terminal.status);
    try std.testing.expectEqual(@as(?anyerror, error.ApprovalRequired), terminal.detail);
    try std.testing.expectEqual(@as(usize, 1), f.permissions);
    try std.testing.expect(f.calls == 1 and f.started == 0 and f.decisions == 0);
    const last = rt.history.items[rt.history.items.len - 1].blocks[0].tool_result;
    try std.testing.expect(last.is_error and !last.canceled);
    try std.testing.expectEqualStrings("blocked", last.call_id);
}

test "subagent root teardown on canceled local command or compact does not poll or send" {
    const Hooks = struct {
        began: usize = 0,
        ended: usize = 0,
        poison: bool = false,
        fn begin(raw: *anyopaque, _: *const p.Cancellation) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.began += 1;
        }
        fn end(raw: *anyopaque, _: *const p.Cancellation) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.ended += 1;
            if (self.poison) return error.CleanupFailed;
        }
        fn unexpected(_: *anyopaque, _: std.mem.Allocator, _: *const p.Cancellation, _: ReportSink) !void {
            return error.UnexpectedReportCheck;
        }
    };
    var hooks: Hooks = .{};
    var config: cfg.Config = .{ .provider = .{ .base_url = "http://unused.invalid" }, .model = .{ .name = "test", .context_tokens = 65536, .protocol = .chat } };
    var runtime = try Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &hooks, .call_fn = RequestGateStub.call }, .{ .context = &hooks, .schemas = &.{}, .prepare_fn = RequestGateStub.prepare, .execute_fn = RequestGateStub.execute, .begin_task_fn = Hooks.begin, .before_round_fn = Hooks.unexpected, .before_finish_fn = Hooks.unexpected, .end_task_fn = Hooks.end }, .{}, "");
    defer runtime.deinit();
    var token: p.Cancellation = .{};
    token.cancel();
    const command = try runtime.executeCommand("!true", &token);
    try std.testing.expectEqual(Status.canceled, command.status);
    hooks.poison = true;
    const compact = try runtime.compactContext(&token);
    try std.testing.expectEqual(Status.failed, compact.status);
    try std.testing.expectEqual(@as(?anyerror, error.CleanupFailed), compact.detail);
    try std.testing.expect(runtime.poisoned);
    try std.testing.expectEqual(@as(usize, 2), hooks.began);
    try std.testing.expectEqual(@as(usize, 2), hooks.ended);
    try std.testing.expectEqual(@as(u32, 0), command.usage.normal_calls + compact.usage.summary_calls);
}

test "preflight shares the complete raw input but send checks the current estimate and window" {
    var dummy: u8 = 0;
    var config: cfg.Config = .{ .provider = .{ .base_url = "http://unused.invalid" }, .model = .{ .name = "test", .context_tokens = 65536, .protocol = .chat }, .limits = .{ .compaction_enabled = false } };
    const schemas = &[_]p.ToolSchema{.{ .name = "inspect", .description = "Inspect text", .parameters_json = "{}" }};
    var runtime = try Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &dummy, .call_fn = RequestGateStub.call }, .{ .context = &dummy, .schemas = schemas, .prepare_fn = RequestGateStub.prepare, .execute_fn = RequestGateStub.execute }, .{}, "");
    defer runtime.deinit();
    try runtime.history.append(runtime.arena.allocator(), .{ .role = .user, .blocks = &.{.{ .text = "count 字 and ASCII" }} });
    var cancel: p.Cancellation = .{};
    var task: Runtime.Task = .{};
    runtime.estimator.per_mille = 1500;
    const raw = try runtime.preflight(&cancel, &task);
    const req = try runtime.request(.normal, runtime.history.items, &cancel);
    try std.testing.expectEqual(context.rawTokens(req.system, req.tools, req.messages), raw);
    const estimate = runtime.estimator.tokens(raw);
    try std.testing.expectEqual(estimate, runtime.contextSnapshotFromRaw(raw).estimated);
    var gate: Runtime.SendGate = .{ .runtime = &runtime, .raw = raw, .task = &task };
    try std.testing.expectError(error.UnexpectedRequest, gate.model().call(std.testing.allocator, req, .{}));
    config.model.context_tokens = @intCast(estimate); // no room for the safety reserve and a reply
    try std.testing.expectError(error.ContextTooLarge, gate.model().call(std.testing.allocator, req, .{}));
    runtime.estimator.per_mille = 1000;
    try std.testing.expectError(error.UnexpectedRequest, gate.model().call(std.testing.allocator, req, .{})); // same bytes now fit
}

test "summary admission validates outgoing bytes before notifying and charges only a dispatched request" {
    const Fixture = struct {
        mode: enum { send, cancel, shrink },
        config: *cfg.Config,
        token: *p.Cancellation,
        notified: usize = 0,
        sent: usize = 0,

        fn emit(raw: ?*anyopaque, event: Event, _: *const p.Cancellation) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (event != .state or event.state != .compacting) return;
            self.notified += 1;
            switch (self.mode) {
                .cancel => self.token.cancel(),
                .shrink => self.config.model.context_tokens = 1,
                .send => {},
            }
        }
        fn call(raw: *anyopaque, _: std.mem.Allocator, req: p.Request, _: p.ModelSink) !p.Outcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.sent += 1;
            try std.testing.expectEqual(@as(usize, 1), self.notified);
            try std.testing.expectEqual(p.WireCodec.chat, req.codec.?);
            try std.testing.expect(std.mem.find(u8, req.wire.?, "validated summary input") != null);
            try std.testing.expect(std.mem.find(u8, req.wire.?, "UNVALIDATED") == null);
            return .{ .success = .{ .message = .{ .role = .assistant, .blocks = &.{} }, .finish = .stop } };
        }
    };
    inline for (.{ .send, .cancel, .shrink }) |mode| {
        var config: cfg.Config = .{ .provider = .{ .base_url = "http://unused.invalid" }, .model = .{ .name = "fixture", .context_tokens = 65536, .protocol = .chat } };
        var cancel: p.Cancellation = .{};
        var stub: Fixture = .{ .mode = mode, .config = &config, .token = &cancel };
        var runtime = try Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &stub, .call_fn = Fixture.call }, .{ .context = &stub, .schemas = &.{}, .prepare_fn = RequestGateStub.prepare, .execute_fn = RequestGateStub.execute }, .{ .context = &stub, .emit_fn = Fixture.emit }, "");
        defer runtime.deinit();
        var req = try runtime.request(.summary, &.{.{ .role = .user, .blocks = &.{.{ .text = "validated summary input" }} }}, &cancel);
        var unvalidated = "UNVALIDATED".*;
        req.wire = &unvalidated;
        var task: Runtime.Task = .{};
        var gate: Runtime.SendGate = .{ .runtime = &runtime, .raw = context.rawTokens(req.system, req.tools, req.messages), .task = &task };
        const result = gate.model().call(std.testing.allocator, req, .{});
        switch (mode) {
            .send => try std.testing.expect((try result) == .success),
            .cancel => try std.testing.expectError(error.Canceled, result),
            .shrink => try std.testing.expectError(error.ContextTooLarge, result),
            else => unreachable,
        }
        try std.testing.expectEqual(@as(usize, 1), stub.notified);
        try std.testing.expectEqual(@as(usize, @intFromBool(stub.mode == .send)), stub.sent);
        try std.testing.expectEqual(stub.sent, task.summary_attempts);
    }
}

test "thinking runtime normal and summary requests map current model" {
    const Stub = RequestGateStub;
    var dummy: u8 = 0;
    var config: cfg.Config = .{ .provider = .{ .base_url = "https://api.deepseek.com" }, .model = .{ .name = "deepseek-flash", .context_tokens = 32768, .protocol = .chat, .reasoning_effort = "medium", .reasoning = .{ .format = .deepseek, .map = .{ .off = "off", .low = "low", .high = "high", .max = "max" } } } };
    var runtime = try Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &dummy, .call_fn = Stub.call }, .{ .context = &dummy, .schemas = &.{}, .prepare_fn = Stub.prepare, .execute_fn = Stub.execute }, .{}, "");
    defer runtime.deinit();
    const cancel: p.Cancellation = .{};
    var control: ThinkingControl = .{};
    runtime.thinking_control = &control;
    const old_request = try runtime.request(.normal, &.{}, &cancel);
    var strings = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer strings.deinit();
    const opaque_wire = try strings.allocator().dupe(u8, "opaque-wire-value");
    control.publish(.{ .reasoning_effort = "off", .reasoning = .{ .map = .{ .off = "first" } } });
    control.publish(.{ .reasoning_effort = "high", .reasoning = .{ .map = .{ .max = opaque_wire } } });
    const next = try runtime.request(.normal, &.{}, &cancel);
    try std.testing.expectEqualStrings("high", old_request.reasoning_effort.?);
    try std.testing.expectEqualStrings(opaque_wire, next.reasoning_effort.?);
    try std.testing.expectEqualStrings("medium", config.model.reasoning_effort.?);
    // Both constructed requests cross the real model gate without network IO.
    var task: Runtime.Task = .{};
    var gate: Runtime.SendGate = .{ .runtime = &runtime, .raw = context.rawTokens(old_request.system, old_request.tools, old_request.messages), .task = &task };
    try std.testing.expectError(error.UnexpectedRequest, gate.model().call(std.testing.allocator, old_request, .{}));
    try std.testing.expectError(error.UnexpectedRequest, gate.model().call(std.testing.allocator, next, .{}));
    control.clear();
    try std.testing.expectEqualStrings(opaque_wire, next.reasoning_effort.?);
    try std.testing.expectEqualStrings("high", (try runtime.request(.normal, &.{}, &cancel)).reasoning_effort.?);
    for ([_]p.Purpose{ .normal, .summary }) |purpose| {
        const req = try runtime.request(purpose, &.{}, &cancel);
        try std.testing.expectEqualStrings("high", req.reasoning_effort.?);
        try std.testing.expect(req.thinking.?);
        try std.testing.expectEqual(thinking.Format.deepseek, req.reasoning_format);
    }
    config.model.reasoning_effort = null;
    try std.testing.expect((try runtime.request(.summary, &.{}, &cancel)).thinking == null);
    config.provider.base_url = "https://proxy";
    config.model.reasoning = .{ .map = .{ .off = "none", .max = "own-wire" } };
    config.model.reasoning_effort = "high";
    const req = try runtime.request(.normal, &.{}, &cancel);
    try std.testing.expectEqualStrings("own-wire", req.reasoning_effort.?);
    try std.testing.expect(req.thinking == null);
}
test "unlimited round counter saturates without imposing a hidden limit" {
    var task: Runtime.Task = .{ .rounds = std.math.maxInt(u16) };
    task.countRound();
    try std.testing.expectEqual(@as(u32, 65536), task.rounds);
    task.rounds = std.math.maxInt(u32) - 1;
    task.countRound();
    task.countRound();
    try std.testing.expectEqual(std.math.maxInt(u32), task.rounds);
    var usage: UsageTotals = .{ .normal_calls = std.math.maxInt(u32), .summary_calls = std.math.maxInt(u32) };
    usage.add(.normal, zeroUsage());
    usage.add(.summary, zeroUsage());
    try std.testing.expectEqual(std.math.maxInt(u32), usage.normal_calls);
    try std.testing.expectEqual(std.math.maxInt(u32), usage.summary_calls);
}
