const ChildReportCapture = struct {
    allocator: A,
    reports: ?[]const u8 = null,
    fail: bool = false,
    fn sink(c: *ChildReportCapture) r.ReportSink {
        return .{ .context = c, .append_fn = append };
    }
    fn append(raw: *anyopaque, body: []const u8) !void {
        const c: *ChildReportCapture = @ptrCast(@alignCast(raw));
        if (c.fail) return error.OutOfMemory;
        if (c.reports != null) return error.DuplicateReport;
        c.reports = try c.allocator.dupe(u8, body);
    }
};
const ChildFixture = struct {
    tmp: std.testing.TmpDir,
    root: fs.Root,
    env: std.process.Environ.Map,
    config: cfg.Config,
    client: http.Client,
    parent: r.Runtime,
    token: Token = .{},
    host: SubagentService = .{},
    arena: std.heap.ArenaAllocator,

    fn create() !*ChildFixture {
        const a = std.testing.allocator;
        const f = try a.create(ChildFixture);
        errdefer a.destroy(f);
        f.tmp = std.testing.tmpDir(.{});
        errdefer f.tmp.cleanup();
        var buf: [4096]u8 = undefined;
        f.root = try fs.Root.open(a, std.testing.io, buf[0..try f.tmp.dir.realPath(std.testing.io, &buf)]);
        errdefer f.root.deinit();
        f.env = .init(a);
        errdefer f.env.deinit();
        try f.env.put("PATH", "/usr/bin:/bin");
        f.config = .{ .provider = .{ .base_url = "http://127.0.0.1:1/v1" }, .model = .{ .protocol = .chat, .name = "local", .context_tokens = 65536, .reasoning = .{ .map = .{ .off = "off", .high = "high" } } } };
        f.client = try http.Client.initWithEnv(a, std.testing.io, &f.config, "fixture-key", &f.env);
        errdefer f.client.deinit();
        f.parent = try r.Runtime.init(a, std.testing.io, &f.config, .{ .context = f, .call_fn = unexpected }, .{ .context = f, .schemas = &.{}, .prepare_fn = unexpectedPrepare, .execute_fn = unexpectedExecute }, .{}, "");
        f.token = .{};
        f.host = .{};
        f.arena = .init(a);
        f.host.deps = .{ .allocator = a, .config = &f.config, .http_client = &f.client, .root = &f.root, .environment = &f.env, .auth_path = null, .home_path = "", .shell_name = "bash", .session_cwd = f.root.path, .runtime = &f.parent, .secret_guard = .{ .context = f, .contains_fn = containsFixtureSecret } };
        f.host.deps.client_factory = .{ .context = f, .prepare_fn = prepareClient };
        f.host.beginTask(&f.token);
        return f;
    }
    fn containsFixtureSecret(_: *anyopaque, text: []const u8) bool {
        for ([_][]const u8{ "fixture-key", " leading-key", "trailing-key " }) |key| {
            if (std.mem.find(u8, text, key) != null) return true;
        }
        return false;
    }
    fn prepareClient(raw: *anyopaque, a: A, owned: *std.json.Parsed(cfg.Config), model: ?[]const u8, effort: ?[]const u8, _: *const Token) !http.Client {
        const f: *ChildFixture = @ptrCast(@alignCast(raw));
        try std.testing.expect(model == null);
        try std.testing.expectEqualStrings("high", effort.?);
        owned.value.model.reasoning_effort = "high";
        return f.client.cloneForConfig(a, std.testing.io, &owned.value);
    }
    fn unexpected(_: *anyopaque, _: A, _: p.Request, _: p.ModelSink) !p.Outcome {
        return error.UnexpectedParentModel;
    }
    fn unexpectedPrepare(_: *anyopaque, _: A, _: p.ToolCall) !r.Prepared {
        return error.UnexpectedParentTool;
    }
    fn unexpectedExecute(_: *anyopaque, _: A, _: r.Prepared, _: *const Token) !r.Execution {
        return error.UnexpectedParentTool;
    }
    fn close(f: *ChildFixture) void {
        f.host.deinit();
        f.parent.deinit();
        f.client.deinit();
        f.env.deinit();
        f.root.deinit();
        f.tmp.cleanup();
        f.arena.deinit();
        std.testing.allocator.destroy(f);
    }
    fn start(f: *ChildFixture, fake: *ChildModel, task: []const u8) ![]const u8 {
        f.host.deps.model_factory = .{ .context = fake, .make_fn = ChildModel.make };
        const a = f.arena.allocator();
        const receipt = try f.host.service().run(a, .{ .name = task, .task = task, .effort = "high" }, &f.token);
        return (try std.json.parseFromSliceLeaky(std.json.Value, a, receipt.text, .{})).object.get("id").?.string;
    }
};

const blocker_fixture =
    \\ { "report": "Checked both local manifests\u002e", "thin_child_blocked": "Target release not specifi\u0065d" }
;
const ChildModel = struct {
    kind: enum { blocked, decision_needed, gated_report, file, cancel, process, cleanup_failure, billed_image },
    final_text: ?[]const u8 = null,
    entered: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),
    saw_cancel: std.atomic.Value(bool) = .init(false),
    calls: usize = 0,
    session: [32]u8 = @splat(0),
    saw_note: bool = false,

    fn make(raw: *anyopaque, _: A, _: *const cfg.Config) !p.Model {
        return .{ .context = raw, .call_fn = call };
    }
    fn call(raw: *anyopaque, a: A, req: p.Request, _: p.ModelSink) !p.Outcome {
        const m: *ChildModel = @ptrCast(@alignCast(raw));
        m.calls += 1;
        try std.testing.expectEqualStrings("high", req.reasoning_effort.?);
        for (req.tools) |tool| for ([_][]const u8{ "subagent", "message_parent", "memory", "background" }) |bad| {
            try std.testing.expect(!std.mem.eql(u8, bad, tool.name));
        };
        for (req.messages) |msg| for (msg.blocks) |block| {
            if (block == .text) {
                if (msg.role == .user and std.mem.indexOf(u8, block.text, "note A") != null) m.saw_note = true;
                if (std.mem.indexOf(u8, block.text, "session_id: ")) |i| @memcpy(&m.session, block.text[i + 12 ..][0..32]);
            }
        };
        if (m.kind == .billed_image) {
            if (m.calls == 1) {
                var outcome = try oneCall(a, "inspect", "read_image", "{\"path\":\"owned.gif\"}");
                outcome.success.usage = .{ .input_tokens = 5, .output_tokens = 1 };
                return outcome;
            }
            return .{ .success = .{ .message = try p.textMessage(a, .assistant, "done"), .finish = .stop, .usage = .{ .input_tokens = 9, .output_tokens = 2 } } };
        }
        if (m.calls == 1) {
            m.entered.store(true, .release);
            if (m.kind == .cleanup_failure) return error.CleanupFailed;
            if (m.kind == .gated_report) try waitForChildFlag(&m.release);
            if (m.kind == .decision_needed or m.kind == .gated_report) return .{ .success = .{ .message = try p.textMessage(a, .assistant, m.final_text orelse blocker_fixture), .finish = .stop } };
            if (m.kind == .cancel) {
                const until = std.Io.Clock.awake.now(std.testing.io);
                while (!req.cancellation.?.isRequested()) {
                    if (until.untilNow(std.testing.io, .awake).toMilliseconds() > 3000) return error.CancelNotDelivered;
                    try std.Io.sleep(std.testing.io, .fromMilliseconds(2), .awake);
                }
                m.saw_cancel.store(true, .release);
                try waitForChildFlag(&m.release);
                if (m.final_text) |text| return .{ .success = .{ .message = try p.textMessage(a, .assistant, text), .finish = .stop } };
                return error.Canceled;
            }
            if (m.kind == .file) {
                try waitForChildFlag(&m.release);
                // A pending notification supersedes this unstarted read. The next model round sees it.
                return oneCall(a, "read", "read_file", "{\"path\":\"absent\"}");
            }
            if (m.kind == .process) return oneCall(a, "cmd", "bash", "{\"command\":\"printf '%s' \\\"$$\\\" > started.pid; exec sleep 20\"}");
            const blocks = try a.alloc(p.Block, 3);
            blocks[0] = .{ .text = blocker_fixture }; // Not a final report: host approval wins.
            blocks[1] = .{ .tool_call = .{ .id = "needs-approval", .name = "bash", .arguments = "{\"command\":\"false && rm -f /etc/thin-fixture-never-executed\"}" } };
            blocks[2] = .{ .tool_call = .{ .id = "must-not-run", .name = "write_file", .arguments = "{\"path\":\"unexpected\",\"content\":\"bad\"}" } };
            return .{ .success = .{ .message = .{ .role = .assistant, .blocks = blocks }, .finish = .tool_calls } };
        }
        if (m.kind == .file and m.calls == 2) return oneCall(a, "write", "write_file", "{\"path\":\"observed.txt\",\"content\":\"actual\"}");
        return .{ .success = .{ .message = try p.textMessage(a, .assistant, "child report"), .finish = .stop } };
    }
    fn oneCall(a: A, id: []const u8, name: []const u8, args: []const u8) !p.Outcome {
        const blocks = try a.alloc(p.Block, 1);
        blocks[0] = .{ .tool_call = .{ .id = id, .name = name, .arguments = args } };
        return .{ .success = .{ .message = .{ .role = .assistant, .blocks = blocks }, .finish = .tool_calls } };
    }
};
fn waitForChildFlag(flag: *const std.atomic.Value(bool)) !void {
    const start = std.Io.Clock.awake.now(std.testing.io);
    while (!flag.load(.acquire)) {
        if (start.untilNow(std.testing.io, .awake).toMilliseconds() > 3000) return error.ChildFixtureTimeout;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(2), .awake);
    }
}

test "child session file diagnostics use the inherited credential guard" {
    const f = try ChildFixture.create();
    defer f.close();
    const a = std.testing.allocator;
    var job: Job = .{ .owner = &f.host, .row = .{}, .cancel = .{}, .wiping = undefined, .arena = .init(a) };
    defer job.arena.deinit();
    const child = try a.create(ChildSession);
    child.* = .{ .allocator = a, .job = &job };
    defer child.close();
    try child.init(f.host.deps, .{ .task = "inspect fixture", .effort = "high" });
    const executor = child.runtime.?.executor;
    const scratch = f.arena.allocator();
    const public = try executor.prepare_fn(executor.context, scratch, .{ .id = "public", .name = "read_file", .arguments = "{\"path\":\"missing.txt\"}" });
    const failure = try executor.execute_fn(executor.context, scratch, public, &job.cancel);
    try std.testing.expectEqualStrings("FileNotFound: open missing.txt", (try @import("../presentation/tools.zig").failureReason(scratch, .read, failure)).?);
    const private = try executor.prepare_fn(executor.context, scratch, .{ .id = "private", .name = "read_file", .arguments = "{\"path\":\"missing-fixture-key.txt\"}" });
    try std.testing.expectError(error.FileNotFound, executor.execute_fn(executor.context, scratch, private, &job.cancel));
}

test "child session accounting bills root, child rounds and child image before collection exactly once" {
    const io = std.testing.io;
    const f = try ChildFixture.create();
    defer f.close();
    const a = f.arena.allocator();
    const Mock = struct {
        fn root(raw: *anyopaque, alloc: A, _: p.Request, _: p.ModelSink) !p.Outcome {
            const calls: *usize = @ptrCast(@alignCast(raw));
            calls.* += 1;
            return .{ .success = .{ .message = try p.textMessage(alloc, .assistant, "root answer"), .finish = .stop, .usage = .{ .input_tokens = 21, .output_tokens = 3 } } };
        }
        fn image(server: *std.Io.net.Server) !void {
            const conn = try server.accept(std.testing.io);
            defer conn.close(std.testing.io);
            var rb: [4096]u8 = undefined;
            var wb: [1024]u8 = undefined;
            var rbuf = conn.reader(std.testing.io, &rb);
            var wbuf = conn.writer(std.testing.io, &wb);
            var httpd = std.http.Server.init(&rbuf.interface, &wbuf.interface);
            var req = try httpd.receiveHead();
            try std.testing.expectEqual(std.http.Method.POST, req.head.method);
            try std.testing.expectEqualStrings("/chat/completions", req.head.target);
            var body: [4096]u8 = undefined;
            const n = req.head.content_length orelse return error.MissingLength;
            try std.testing.expect(n <= body.len);
            try req.readerExpectNone(&.{}).readSliceAll(body[0..@intCast(n)]);
            // Even when no useful image text returns, its reported usage was billed.
            try req.respond("{\"choices\":[{\"finish_reason\":\"length\"}],\"usage\":{\"prompt_tokens\":101,\"completion_tokens\":7}}", .{ .keep_alive = false, .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} });
        }
    };
    var root_calls: usize = 0;
    f.parent.model = .{ .context = &root_calls, .call_fn = Mock.root };
    try std.testing.expectEqual(r.Status.success, (try f.parent.run("root task", &f.token)).status);
    try std.testing.expectEqual(@as(usize, 1), root_calls);
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{server.socket.address.getPort()});
    const image: ?*ImageClient = try ImageClient.create(std.testing.allocator, io, &f.env, .{ .base_url = url, .api_key = "fixture", .request_timeout_ms = 3000 });
    defer image.?.deinit();
    f.host.deps.image = &image;
    try f.tmp.dir.writeFile(io, .{ .sub_path = "owned.gif", .data = @import("../tools/image_file.zig").test_gif });
    var reply = try std.Io.concurrent(io, Mock.image, .{&server});
    defer reply.cancel(io) catch {};
    var fake: ChildModel = .{ .kind = .billed_image };
    const id = try f.start(&fake, "image task");
    try f.host.first.?.finished.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(6) } });
    const expected: @import("../core/session_usage.zig").Totals = .{ .input = 136, .output = 13, .total = 149 };
    try std.testing.expectEqual(expected, f.parent.session_usage.snapshot(io));
    try reply.await(io);
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
    try std.testing.expectEqual(@as(?u64, 24), f.parent.last_context_tokens);
    const svc = f.host.service();
    _ = try svc.cancel(a, .{ .id = id }, &f.token); // Already finished; signal and collect are not charges.
    try std.testing.expect(!(try svc.get(a, .{ .id = id }, &f.token)).is_error);
    try svc.endTask(&f.token);
    try std.testing.expectEqual(expected, (try f.parent.checkpoint()).usage_totals.?);
}

test "child session accounting excludes unsent work and marks an admitted throw incomplete" {
    const Totals = @import("../core/session_usage.zig").Totals;
    var fake: ChildModel = .{ .kind = .cancel };
    const f = try ChildFixture.create();
    defer f.close();
    defer fake.release.store(true, .release);
    const svc = f.host.service();
    const a = f.arena.allocator();
    var canceled_token: Token = .{};
    canceled_token.cancel();
    try std.testing.expect((try svc.run(a, .{ .task = "not started" }, &canceled_token)).canceled);
    try std.testing.expectEqual(Totals{}, f.parent.session_usage.snapshot(std.testing.io));
    const id = try f.start(&fake, "stop an admitted attempt");
    try waitForChildFlag(&fake.entered);
    _ = try svc.cancel(a, .{ .id = id }, &f.token);
    try waitForChildFlag(&fake.saw_cancel);
    try std.testing.expectEqual(Totals{}, f.parent.session_usage.snapshot(std.testing.io));
    fake.release.store(true, .release);
    _ = try svc.get(a, .{ .id = id }, &f.token);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqual(Totals{ .incomplete = true }, f.parent.session_usage.snapshot(std.testing.io));
}

test "child report recovery after root model failure preserves confirmed write without inference" {
    const Model = struct {
        fixture: *ChildFixture,
        child: ChildModel = .{ .kind = .file },
        calls: usize = 0,
        fn call(raw: *anyopaque, a: A, _: p.Request, _: p.ModelSink) !p.Outcome {
            const m: *@This() = @ptrCast(@alignCast(raw));
            m.calls += 1;
            if (m.calls == 1) return ChildModel.oneCall(a, "dispatch", "subagent", "{\"task\":\"write fixture\",\"effort\":\"high\"}");
            if (m.calls != 2) return error.UnexpectedRequest;
            // Only let the child write once the root passed the post-batch drain.
            m.child.release.store(true, .release);
            try m.fixture.host.first.?.finished.waitTimeout(std.testing.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
            return error.FixtureModelFailure;
        }
    };
    const f = try ChildFixture.create();
    defer f.close();
    try f.host.service().endTask(&f.token); // The real Runtime owns begin/end below.
    var model: Model = .{ .fixture = f };
    defer model.child.release.store(true, .release);
    var store = mem.Store.init(&f.root);
    var executor: tools.Tools = .{ .root = &f.root, .memory = &store, .config = &f.config, .environment = &f.env, .subagent = f.host.service() };
    f.parent.executor = executor.executor();
    f.parent.model = .{ .context = &model, .call_fn = Model.call };
    f.host.deps.model_factory = .{ .context = &model.child, .make_fn = ChildModel.make };
    const outcome = try f.parent.run("delegate a write", &f.token);
    try std.testing.expectEqual(r.Status.failed, outcome.status);
    try std.testing.expectEqual(@as(?anyerror, error.FixtureModelFailure), outcome.detail);
    try std.testing.expectEqual(@as(usize, 2), model.calls);
    try std.testing.expectEqual(@as(usize, 3), model.child.calls);
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("actual", try f.tmp.dir.readFile(std.testing.io, "observed.txt", &buf));
    var reports: usize = 0;
    for (f.parent.messages()) |m| {
        if (m.role != .context or !std.mem.startsWith(u8, m.blocks[0].text, "Child task update")) continue;
        reports += 1;
        const text = m.blocks[0].text;
        const body = text[(std.mem.findScalar(u8, text, '\n') orelse return error.MissingReport) + 1 ..];
        const values = (try std.json.parseFromSliceLeaky(std.json.Value, f.arena.allocator(), body, .{})).array.items;
        try std.testing.expectEqual(@as(usize, 1), values.len);
        try std.testing.expectEqualStrings("child report", values[0].object.get("report").?.string);
        const effects = values[0].object.get("side_effects").?.object;
        try std.testing.expectEqual(@as(i64, 1), effects.get("file_writes_confirmed").?.integer);
        try std.testing.expectEqualStrings("observed.txt", effects.get("written_files").?.array.items[0].string);
    }
    try std.testing.expectEqual(@as(usize, 1), reports);
    try std.testing.expect(f.host.view().rows.len == 0 and f.host.root_cancel == null);
}

test "child report recovery retains joined terminal report across canceled teardown history OOM" {
    var fake: ChildModel = .{ .kind = .decision_needed };
    const f = try ChildFixture.create();
    defer f.close();
    const svc = f.host.service();
    const id = try f.start(&fake, "stage");
    const staged = try svc.get(f.arena.allocator(), .{ .id = id }, &f.token);
    try std.testing.expect(staged.collection_id == 1 and f.host.view().rows.len == 1);
    var faults = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
    f.parent.arena.child_allocator = faults.allocator();
    defer f.parent.arena.child_allocator = std.testing.allocator;
    f.token.cancel();
    try std.testing.expectError(error.ChildReportPending, svc.endTask(&f.token));
    try std.testing.expect(faults.has_induced_failure and f.parent.messages().len == 0);
    const retained = f.host.first.?;
    try std.testing.expect(retained.future == null and retained.child == null and retained.cancel.parent == null);
    try std.testing.expect(f.host.root_cancel == null and f.host.view().rows[0].phase == .blocked);
    faults.fail_index = std.math.maxInt(usize);
    var next: Token = .{};
    svc.beginTask(&next);
    try std.testing.expect(f.host.view().rows.len == 0 and f.parent.messages().len == 1);
    try std.testing.expect(std.mem.indexOf(u8, f.parent.messages()[0].blocks[0].text, "Checked both local manifests") != null);
    try svc.endTask(&next);
    try std.testing.expectEqual(@as(usize, 1), f.parent.messages().len);
}

test "an unfinished child remains controllable when user steering interrupts either wait" {
    var child: ChildModel = .{ .kind = .cancel };
    var box: Inbox = .{};
    defer box.deinit();
    const f = try ChildFixture.create();
    defer f.close();
    defer child.release.store(true, .release);
    box.beginRun();
    f.parent.inbox = &box;
    const id = try f.start(&child, "unfinished");
    try waitForChildFlag(&child.entered);
    const a = f.arena.allocator();
    const svc = f.host.service();
    const note = try box.enqueueForRun(std.testing.allocator, .steering, "stop the unfinished child");
    var capture: ChildReportCapture = .{ .allocator = a };
    try std.testing.expectError(error.Steered, svc.beforeFinish(a, &f.token, capture.sink()));
    try std.testing.expect(capture.reports == null);
    const interim = try svc.get(a, .{ .id = id }, &f.token);
    const state = (try std.json.parseFromSliceLeaky(std.json.Value, a, interim.text, .{})).object;
    try std.testing.expectEqualStrings("wait_interrupted", state.get("status").?.string);
    try std.testing.expect(!state.get("collected").?.bool and f.host.view().rows.len == 1);
    var removed = box.withdraw(note) orelse return error.ExpectedSteering;
    removed.deinit();
    _ = try svc.cancel(a, .{ .id = id }, &f.token);
    child.release.store(true, .release);
    try svc.beforeFinish(a, &f.token, capture.sink());
    try std.testing.expect(capture.reports != null and f.host.view().rows.len == 0);
}

test "explicit child blocker exits without waiting and preserves its partial report" {
    var fake: ChildModel = .{ .kind = .decision_needed };
    const f = try ChildFixture.create();
    defer f.close();
    const id = try f.start(&fake, "version");
    const a = f.arena.allocator();
    const svc = f.host.service();
    const result = try svc.get(a, .{ .id = id }, &f.token);
    try std.testing.expect(result.is_error and !result.cleanup_failed);
    try std.testing.expect(f.host.first.?.child == null); // The job, not the closed child, owns decoded fields.
    try std.testing.expectEqualStrings("Needs parent input", f.host.view().rows[0].detail.slice());
    try std.testing.expect(f.host.view().rows[0].duration_ms != null);
    svc.acknowledge(result.collection_id.?); // The returned receipt independently survives job destruction.
    const out = (try std.json.parseFromSliceLeaky(std.json.Value, a, result.text, .{})).object;
    try std.testing.expectEqualStrings("blocked", out.get("status").?.string);
    try std.testing.expectEqualStrings("Target release not specified", out.get("reason").?.string);
    try std.testing.expectEqualStrings("Checked both local manifests.", out.get("report").?.string);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
}

test "child report starting with BLOCKED is an ordinary successful result" {
    const body = "BLOCKED: Target release not specified\nThis is the requested example.";
    var fake: ChildModel = .{ .kind = .decision_needed, .final_text = body };
    const f = try ChildFixture.create();
    defer f.close();
    const a = f.arena.allocator();
    const id = try f.start(&fake, "example");
    const result = try f.host.service().get(a, .{ .id = id }, &f.token);
    const out = (try std.json.parseFromSliceLeaky(std.json.Value, a, result.text, .{})).object;
    try std.testing.expect(!result.is_error and !result.cleanup_failed);
    try std.testing.expectEqualStrings("completed", out.get("status").?.string);
    try std.testing.expect(out.get("reason") == null);
    try std.testing.expectEqualStrings(body, out.get("report").?.string);
}

test "child blocker requires the entire exact envelope and a nonblank reason" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "Stalled: unresolved",
        "```json\n" ++ blocker_fixture ++ "\n```",
        blocker_fixture ++ " afterword",
        "{\"thin_child_blocked\":\"x\"}",
        "{\"thin_child_blocked\":\" \\t\\r\\n\",\"report\":\"x\"}",
        "{\"thin_child_blocked\":[65],\"report\":\"x\"}",
        "{\"thin_child_blocked\":\"x\",\"report\":null}",
        "{\"thin_child_blocked\":\"x\",\"report\":\"\",\"report\":\"y\"}",
        "{\"thin_child_blocked\":\"x\",\"report\":\"\",\"cleanup_failed\":true}",
        "{\"status\":\"blocked\",\"report\":\"example\"}",
    }) |text| {
        const report = try decodeFinalReport(a, a, text);
        try std.testing.expect(report.blocker == null);
        try std.testing.expectEqualStrings(text, report.body);
    }
    const empty = try decodeFinalReport(a, a, "{\"thin_child_blocked\":\"missing input\",\"report\":\"\"}");
    try std.testing.expectEqualStrings("missing input", empty.blocker.?);
    try std.testing.expectEqualStrings("", empty.body);
    // Allocation failure is not a malformed envelope or a successful report.
    var faults = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, decodeFinalReport(a, faults.allocator(), blocker_fixture));
    try std.testing.expectError(error.OutOfMemory, decodeFinalReport(faults.allocator(), a, blocker_fixture));
}

test "child report decode OOM delivers the owned original through get" {
    const Fault = struct {
        rt: *r.Runtime,
        faults: std.testing.FailingAllocator,
        history: ?std.heap.ArenaAllocator = null,

        fn observe(raw: ?*anyopaque, observation: r.Observation) void {
            if (observation != .event or observation.event != .finished or observation.event.finished.status != .success) return;
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            // Preserve committed history. Only post-run parsing sees the new,
            // empty scratch arena, so the fault cannot hit model/history setup.
            self.history = self.rt.arena;
            self.rt.arena = .init(self.faults.allocator());
        }
    };
    var fault: Fault = .{ .rt = undefined, .faults = .init(std.testing.allocator, .{ .fail_index = 0 }) };
    defer if (fault.history) |*arena| arena.deinit();
    var fake: ChildModel = .{ .kind = .gated_report };
    const f = try ChildFixture.create();
    defer f.close();
    defer fake.release.store(true, .release);
    const a = f.arena.allocator();
    const svc = f.host.service();
    const id = try f.start(&fake, "report fault");
    try waitForChildFlag(&fake.entered);
    fault.rt = &f.host.first.?.child.?.runtime.?;
    fault.rt.observer = .{ .context = &fault, .notify_fn = Fault.observe };
    fake.release.store(true, .release);

    try f.host.first.?.finished.waitTimeout(std.testing.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    try std.testing.expect(fault.faults.has_induced_failure and fault.history != null);
    fault.history.?.deinit(); // get must not borrow the closed child's history.
    fault.history = null;
    const result = try svc.get(a, .{ .id = id }, &f.token);
    try std.testing.expect(result.is_error and !result.cleanup_failed);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    svc.acknowledge(result.collection_id.?); // Receipt must outlive the job as well.
    const out = (try std.json.parseFromSliceLeaky(std.json.Value, a, result.text, .{})).object;
    try std.testing.expectEqualStrings("failed", out.get("status").?.string);
    try std.testing.expectEqualStrings("OutOfMemory", out.get("reason").?.string);
    try std.testing.expectEqualStrings(blocker_fixture, out.get("report").?.string);
}

test "child cancellation takes precedence over a late declared blocker" {
    var fake: ChildModel = .{ .kind = .cancel, .final_text = blocker_fixture };
    const f = try ChildFixture.create();
    defer f.close();
    defer fake.release.store(true, .release);
    const a = f.arena.allocator();
    const svc = f.host.service();
    const id = try f.start(&fake, "cancel me");
    try waitForChildFlag(&fake.entered);
    _ = try svc.cancel(a, .{ .id = id }, &f.token);
    fake.release.store(true, .release);
    const result = try svc.get(a, .{ .id = id }, &f.token);
    const out = (try std.json.parseFromSliceLeaky(std.json.Value, a, result.text, .{})).object;
    try std.testing.expectEqualStrings("canceled", out.get("status").?.string);
    try std.testing.expectEqualStrings("Canceled", out.get("reason").?.string);
}

test "child execution blocks an approval before any dispatch and never retries or mirrors" {
    var fake: ChildModel = .{ .kind = .blocked };
    const f = try ChildFixture.create();
    defer f.close();
    const id = try f.start(&fake, "blocked");
    const a = f.arena.allocator();
    const svc = f.host.service();
    const result = try svc.get(a, .{ .id = id }, &f.token);
    const out = (try std.json.parseFromSliceLeaky(std.json.Value, a, result.text, .{})).object;
    try std.testing.expectEqualStrings("blocked", out.get("status").?.string);
    try std.testing.expectEqualStrings("ApprovalRequired", out.get("reason").?.string);
    try std.testing.expectEqualStrings("Approval required", f.host.view().rows[0].detail.slice());
    try std.testing.expectEqual(@as(i64, 0), out.get("side_effects").?.object.get("bash_calls_started").?.integer);
    try std.testing.expectEqual(@as(i64, 0), out.get("side_effects").?.object.get("file_writes_confirmed").?.integer);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectError(error.FileNotFound, f.tmp.dir.access(std.testing.io, "unexpected", .{}));
    svc.acknowledge(result.collection_id.?);
    try std.testing.expectError(error.UnknownSubagentId, svc.get(a, .{ .id = id }, &f.token));
}

test "subagent activity: live turns, outcomes, private data and collection" {
    const f = try ChildFixture.create();
    defer f.close();
    var model: ChildModel = .{ .kind = .gated_report, .final_text = "Final review." };
    defer model.release.store(true, .release);
    const id = try f.start(&model, "reader");
    try waitForChildFlag(&model.entered);
    const c = f.host.first.?.child.?;
    try ChildSession.observe(c, .{ .reasoning = "transient" }, &f.token);
    try std.testing.expect(f.host.view().rows[0].activity.thinking);
    try ChildSession.observe(c, .{ .text = "检查" }, &f.token);
    try ChildSession.observe(c, .{ .text = "中" }, &f.token);
    try std.testing.expectEqualStrings("检查中", f.host.view().rows[0].activity.live.slice());
    try ChildSession.observe(c, .{ .assistant_committed = &.{.{ .text = "Checking files." }} }, &f.token);
    const key: p.ToolDisplayKey = .{ .generation = 20, .index = 0 };
    try ChildSession.observe(c, .{ .tool_view = .{ .key = key, .name = "bash", .ready = true, .fields = .{ .command = .{ .text = "git status --short" } } } }, &f.token);
    try ChildSession.observe(c, .{ .tool_started = .{ .name = "bash", .id = 3, .display_key = key } }, &f.token);
    try ChildSession.observe(c, .{ .tool_result = .{ .id = 3, .name = "bash", .result = .{ .text = "{\"stderr\":\"build failed\\nsecond line\",\"exit_code\":1}", .duration_ms = 45, .is_error = true } } }, &f.token);
    const notes = &f.host.view().rows[0].activity;
    try std.testing.expectEqual(@as(usize, 3), notes.count);
    try std.testing.expectEqualStrings("Checking files.", notes.recent[0].text.slice());
    try std.testing.expectEqual(display.Note.Kind.failed, notes.recent[1].kind);
    try std.testing.expectEqualStrings("git status --short · exit 1 · 45ms", notes.recent[1].text.slice());
    try std.testing.expectEqualStrings("build failed second line", notes.recent[2].text.slice());
    try ChildSession.observe(c, .{ .tool_views = .{ .generation = 21, .phase = .begin } }, &f.token);
    try ChildSession.observe(c, .{ .text = "fixture-" }, &f.token);
    try ChildSession.observe(c, .{ .text = "key" }, &f.token);
    try std.testing.expect(f.host.view().rows[0].activity.live.len == 0);
    try ChildSession.observe(c, .{ .tool_started = .{ .id = 4, .name = "read_file" } }, &f.token);
    try ChildSession.observe(c, .{ .tool_result = .{ .id = 4, .name = "read_file", .result = .{ .text = "private body", .file_stats = .{ .read = 12 } } } }, &f.token);
    const guard = f.host.deps.secret_guard;
    const hidden = activity.summarize(std.testing.allocator, guard, "bash", "run", .{ .text = "{\"stdout\":\"fixture-key\"}" });
    try std.testing.expectEqual(@as(usize, 0), hidden.output.len);
    model.release.store(true, .release);
    const svc = f.host.service();
    const receipt = try svc.get(f.arena.allocator(), .{ .id = id }, &f.token);
    try std.testing.expectEqualStrings("#1 reader · completed", receipt.agent.?.title.slice());
    svc.acknowledge(receipt.collection_id.?);
    const view = f.host.view();
    try std.testing.expect(view.rows.len == 0 and view.archive.len == 1);
    const saved = &view.archive[0].activity;
    try std.testing.expectEqualStrings("Final review.", saved.live.slice());
    try std.testing.expect(!saved.thinking and saved.count == 4);
    try std.testing.expectEqualStrings("read_file · 12 lines", saved.recent[3].text.slice());
}

test "child activity pairs ready calls and clears all outcomes without displaying bodies or secrets" {
    const f = try ChildFixture.create();
    defer f.close();
    // A real child is paused inside its mock model. No other thread can emit
    // runtime events while this fixture drives the actual host callback.
    var model: ChildModel = .{ .kind = .gated_report };
    defer model.release.store(true, .release);
    _ = try f.start(&model, "stable title");
    try waitForChildFlag(&model.entered);
    const c = f.host.first.?.child.?;
    const k0 = p.ToolDisplayKey{ .generation = 100, .index = 2 };
    const k1 = p.ToolDisplayKey{ .generation = 100, .index = 0 };
    const k2 = p.ToolDisplayKey{ .generation = 100, .index = 1 };
    const k3 = p.ToolDisplayKey{ .generation = 100, .index = 3 };
    try ChildSession.observe(c, .{ .tool_view = .{ .key = k3, .name = "bash", .ready = true, .fields = .{ .command = .{ .text = "git status --short && sleep 30" } } } }, &f.token);
    try ChildSession.observe(c, .{ .tool_view = .{ .key = k1, .name = "bash", .ready = true, .fields = .{ .command = .{ .text = "git status --short" } } } }, &f.token);
    try ChildSession.observe(c, .{ .tool_view = .{ .key = k2, .name = "bash", .ready = true, .fields = .{ .command = .{ .text = "curl -H 'Bearer fixture-key'" } } } }, &f.token);
    try ChildSession.observe(c, .{ .tool_view = .{ .key = k0, .name = "edit_file", .ready = true, .fields = .{ .path = .{ .text = "src/parser.zig" }, .command = .{ .text = "unrelated body" } } } }, &f.token);
    try ChildSession.observe(c, .{ .tool_view = .{ .key = k0, .name = "edit_file", .fields = .{ .path = .{ .text = "draft" } } } }, &f.token);
    try std.testing.expectEqualStrings("Waiting for model response", f.host.view().rows[0].detail.slice());
    const Case = struct { key: p.ToolDisplayKey, id: u64, name: []const u8, detail: []const u8 };
    for ([_]Case{
        .{ .key = k0, .id = 5, .name = "edit_file", .detail = "edit src/parser.zig" },
        .{ .key = k1, .id = 6, .name = "bash", .detail = "git status --short" },
        .{ .key = k2, .id = 7, .name = "bash", .detail = "bash" },
        .{ .key = k3, .id = 8, .name = "bash", .detail = "bash" },
    }) |v| {
        const before_start = f.host.view().revision;
        try ChildSession.observe(c, .{ .state = .awaiting_permission }, &f.token);
        try ChildSession.observe(c, .{ .state = .executing_tool }, &f.token);
        try std.testing.expectEqual(before_start, f.host.view().revision);
        try ChildSession.observe(c, .{ .tool_started = .{ .id = v.id, .display_key = v.key, .name = v.name, .started_ms = 500 } }, &f.token);
        try ChildSession.observe(c, .{ .tool_result = .{ .id = 99, .name = "unknown", .result = .{ .text = "stray" } } }, &f.token);
        var buf: [100]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "Running: {s}", .{v.detail}), f.host.view().rows[0].detail.slice());
        try std.testing.expectEqual(@as(?u64, 500), f.host.view().rows[0].tool_started_ms);
        try std.testing.expectEqualStrings("stable title", f.host.view().rows[0].name.slice());
        try ChildSession.observe(c, .{ .tool_result = .{ .id = v.id, .display_key = v.key, .name = v.name, .result = .{ .text = "private output", .is_error = true } } }, &f.token);
        const after_result = f.host.view();
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "Waiting for model response · last: {s}", .{v.detail}), after_result.rows[0].detail.slice());
        try std.testing.expect(after_result.rows[0].tool_started_ms == null);
        try ChildSession.observe(c, .{ .state = .calling_model }, &f.token);
        try std.testing.expectEqual(after_result.revision, f.host.view().revision);
    }
    try ChildSession.observe(c, .{ .retry_progress = .{ .ordinal = 2, .delay_ms = 500 } }, &f.token);
    try std.testing.expectEqualStrings("Connection retry 2/3 in 500 ms.", f.host.view().rows[0].detail.slice());
    const guard = f.host.deps.secret_guard;
    try std.testing.expectEqualStrings("Inspect parser", taskTitle(guard, .{ .task = "Inspect parser\nPrivate task body" }).slice());
    try std.testing.expectEqualStrings("Delegated task", taskTitle(guard, .{ .task = "Check", .name = " leading-key" }).slice());
    try std.testing.expectEqualStrings("Delegated task", taskTitle(guard, .{ .task = "Check trailing-key " }).slice());
    try std.testing.expectEqualStrings("Delegated task", taskTitle(guard, .{ .task = "Check\nfixture-key" }).slice());
    try std.testing.expectEqualStrings("Check", taskTitle(guard, .{ .name = " Check ", .task = "fixture-key", .context = "trailing-key " }).slice());
    try std.testing.expectEqualStrings("Delegated task", taskTitle(guard, .{ .task = "one very long task first line which places its credential after the normal 72 byte display cut fixture-key" }).slice());
    try std.testing.expectEqualStrings("Delegated task", taskTitle(guard, .{ .task = "Inspect\x1b[2J" }).slice());
    try std.testing.expect(readyDetail(guard, .{ .key = k0, .name = "bash", .fields = .{ .command = .{ .text = "private-executable document" } } }) == null);
    try std.testing.expectEqualStrings("printf", readyDetail(guard, .{ .key = k0, .name = "bash", .fields = .{ .command = .{ .text = "printf '%s' 'private body'" } } }).?.slice());
    try std.testing.expect(readyDetail(guard, .{ .key = k0, .name = "read_file", .fields = .{ .path = .{ .text = "fixture", .truncated = true } } }) == null);
}

test "child command captions only expose operands with a known role" {
    var buf: [192]u8 = undefined;
    for ([_][2][]const u8{
        .{ "zig build test-unit", "zig build test-unit" },
        .{ "zig fmt src/app.zig", "zig fmt src/app.zig" },
        .{ "npm run build", "npm run build" },
        .{ "npm run build -- private", "npm run" },
        .{ "python3 tests/run.py --private", "python3 tests/run.py" },
        .{ "git diff -- src/ui/tui.zig", "git diff -- src/ui/tui.zig" },
        .{ "cd /tmp/project && git diff --stat", "git diff --stat" },
        .{ "git -c credential.helper=private log", "git" },
        .{ "git grep -- secret-pattern", "git grep" },
        .{ "rg -n hiddenPattern src/ui/tui.zig", "rg … src/ui/tui.zig" },
        .{ "grep -r hiddenPattern src", "grep … src" },
        .{ "grep -R hiddenPattern src", "grep … src" },
        .{ "rg -i -r MASK privatePattern", "rg" },
        .{ "rg -R MASK privatePattern", "rg" },
        .{ "cd src && cat app.zig", "cat app.zig" },
        .{ "printf '%s' 'a && b'", "printf" },
        .{ "rg --regexp private src/ui.zig", "rg" },
        .{ "head -n 3 src/ui/tui.zig", "head -n 3 src/ui/tui.zig" },
        .{ "curl -H 'Authorization: private' https://example.test", "curl" },
        .{ "bash -c 'private script'", "bash" },
    }) |case| try std.testing.expectEqualStrings(case[1], commandSubject(case[0], &buf).?);
    for ([_][]const u8{
        "SECRET=value custom-program", "git status --short && sleep 30", "git diff -- src/ui.zig ; printf private",
        "cd src && git status | cat",  "git status\nsleep 30",           "cat src/$(private)",
        "cat \"$(private)\"",          "git log `private`",              "cat <(private)",
        "cat file >out",               "cat <<EOF\nprivate\nEOF",        "git status &",
    }) |script| try std.testing.expect(commandSubject(script, &buf) == null);
}

test "child tool clock is the matching execution start and never a wait or stop clock" {
    var host: SubagentService = .{};
    host.deps.secret_guard = .{ .context = &host, .contains_fn = ChildFixture.containsFixtureSecret };
    var j: Job = .{ .owner = &host, .row = .{}, .cancel = .{}, .wiping = undefined, .arena = undefined };
    var c: ChildSession = .{ .allocator = std.testing.allocator, .job = &j };
    const t: Token = .{};
    try ChildSession.observe(&c, .{ .tool_started = .{ .id = 1, .name = "bash" } }, &t);
    try std.testing.expect(j.row.tool_started_ms == null);
    try ChildSession.observe(&c, .{ .tool_started = .{ .id = 2, .name = "bash", .started_ms = 0 } }, &t);
    const rev = host.revision;
    try ChildSession.observe(&c, .{ .tool_started = .{ .id = 3, .name = "bash", .started_ms = 499 } }, &t);
    try std.testing.expect(host.revision != rev); // Same caption, different execution.
    try ChildSession.observe(&c, .{ .tool_result = .{ .id = 2, .name = "bash", .result = .{ .text = "" } } }, &t);
    try std.testing.expectEqual(@as(?u64, 499), j.row.tool_started_ms);
    try ChildSession.observe(&c, .{ .tool_result = .{ .id = 3, .name = "bash", .result = .{ .text = "", .is_error = true } } }, &t);
    try std.testing.expect(j.row.tool_started_ms == null);
    try ChildSession.observe(&c, .{ .state = .calling_model }, &t);
    try std.testing.expect(j.row.tool_started_ms == null);
    try ChildSession.observe(&c, .{ .retry_progress = .{ .ordinal = 2, .delay_ms = 500 } }, &t);
    try std.testing.expect(j.row.tool_started_ms == null);
    try ChildSession.observe(&c, .{ .tool_started = .{ .id = 4, .name = "bash", .started_ms = 800 } }, &t);
    j.stopLocked(false);
    try std.testing.expect(j.row.tool_started_ms == null);
    try ChildSession.observe(&c, .{ .tool_started = .{ .id = 5, .name = "bash", .started_ms = 900 } }, &t);
    try std.testing.expect(j.row.tool_started_ms == null);
}

test "child batch detail counts distinct observed slots only for the current parent call" {
    var host: SubagentService = .{};
    host.deps.secret_guard = .{ .context = &host, .contains_fn = ChildFixture.containsFixtureSecret };
    var j: Job = .{ .owner = &host, .row = .{}, .cancel = .{}, .wiping = undefined, .arena = undefined };
    var c: ChildSession = .{ .allocator = std.testing.allocator, .job = &j };
    const token: Token = .{};
    const send = struct {
        fn event(child: *ChildSession, id: u64, i: u8, total: u8, phase: p.BatchProgress.Phase, t: *const Token) !void {
            try ChildSession.observe(child, .{ .batch_progress = .{ .id = id, .index = i, .total = total, .phase = phase, .command = "cat fixture-key" } }, t);
        }
    }.event;
    try ChildSession.observe(&c, .{ .tool_started = .{ .id = 4, .name = "bash", .started_ms = 100 } }, &token);
    try send(&c, 3, 0, 3, .running, &token);
    try std.testing.expectEqualStrings("Running: bash", j.row.detail.slice());
    try send(&c, 4, 2, 3, .queued, &token);
    try std.testing.expectEqualStrings("batch_bash · 0 running · 0/3 done", j.row.detail.slice());
    try send(&c, 4, 1, 3, .running, &token);
    try send(&c, 4, 0, 3, .running, &token);
    try send(&c, 4, 0, 3, .running, &token);
    try std.testing.expectEqualStrings("batch_bash · 2 running · 0/3 done", j.row.detail.slice());
    try send(&c, 4, 0, 3, .failed, &token);
    try send(&c, 4, 1, 2, .succeeded, &token); // different total
    try std.testing.expectEqual(@as(?u64, 100), j.row.tool_started_ms);
    try std.testing.expectEqualStrings("batch_bash · 1 running · 1/3 done", j.row.detail.slice());
    try send(&c, 4, 2, 3, .skipped, &token);
    try send(&c, 4, 1, 3, .succeeded, &token);
    try std.testing.expect(j.row.tool_started_ms == null);
    try std.testing.expectEqualStrings("batch_bash · 0 running · 3/3 done", j.row.detail.slice());
    try ChildSession.observe(&c, .{ .tool_result = .{ .id = 4, .name = "bash", .result = .{ .text = "private output" } } }, &token);
    try ChildSession.observe(&c, .{ .state = .calling_model }, &token);
    try send(&c, 4, 1, 3, .running, &token);
    try std.testing.expectEqualStrings("Waiting for model response · last: batch_bash", j.row.detail.slice());
    try ChildSession.observe(&c, .{ .tool_started = .{ .id = 5, .name = "bash" } }, &token);
    try send(&c, 5, 0, 2, .running, &token);
    try std.testing.expectEqualStrings("batch_bash · 1 running · 0/2 done", j.row.detail.slice());
    for (j.row.activity.recent[0..j.row.activity.count]) |*note| try std.testing.expect(std.mem.find(u8, note.text.slice(), "fixture-key") == null);
    var progress: p.BatchProgress = .{ .id = 5, .index = 1, .total = 2, .phase = .running, .command = "zig build test-unit" };
    c.batchProgress(progress);
    try std.testing.expect(std.mem.endsWith(u8, j.row.detail.slice(), "#2 zig build test-unit"));
    progress.phase = .failed;
    progress.exit_code = 1;
    progress.duration_ms = 100;
    const before = j.row.activity.count;
    c.batchProgress(progress);
    c.batchProgress(progress);
    try std.testing.expectEqual(before + 1, j.row.activity.count);
    try std.testing.expectEqual(.failed, j.row.activity.recent[before].kind);
    try std.testing.expectEqualStrings("#2 zig build test-unit · exit 1 · 100ms", j.row.activity.recent[before].text.slice());
}

test "child canceled before runtime admission never acquires a clock or a duration" {
    const f = try ChildFixture.create();
    defer f.close();
    var fake: ChildModel = .{ .kind = .blocked };
    f.host.deps.model_factory = .{ .context = &fake, .make_fn = ChildModel.make };
    var job: Job = .{ .owner = &f.host, .row = .{}, .cancel = .{}, .wiping = .{ .backing = std.testing.allocator }, .arena = undefined };
    job.arena = .init(job.wiping.allocator());
    defer job.arena.deinit();
    const c = try std.testing.allocator.create(ChildSession);
    c.* = .{ .allocator = std.testing.allocator, .job = &job };
    c.init(f.host.deps, .{ .effort = "high", .task = "not started" }) catch |err| {
        c.close();
        return err;
    };
    job.child = c;
    job.stopLocked(true);
    worker(&job);
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expectEqual(display.Phase.interrupted, job.row.phase);
    try std.testing.expect(job.row.started_ms == null and job.row.duration_ms == null);
}

test "child registry publishes every launch without mutating the previous borrow" {
    const f = try ChildFixture.create();
    var models: [12]ChildModel = @splat(.{ .kind = .decision_needed });
    defer f.close();
    _ = try f.start(&models[0], "first");
    const previous = f.host.view();
    const first = previous.rows[0];
    for (models[1..]) |*model| _ = try f.start(model, "later");
    try std.testing.expectEqualDeep(first, previous.rows[0]);
    const all = f.host.view();
    try std.testing.expectEqual(models.len, all.rows.len);
    for (all.rows, 1..) |row, id| try std.testing.expectEqual(id, row.id);
    // Once joined/collected, no historical child is invented for the band.
    try f.host.service().endTask(&f.token);
    try std.testing.expectEqual(@as(usize, 0), f.host.view().rows.len);
}

test "child execution signals one job without join and discloses read versus unread notifications" {
    var one: ChildModel = .{ .kind = .cancel };
    var two: ChildModel = .{ .kind = .file };
    const f = try ChildFixture.create();
    defer f.close();
    defer {
        one.release.store(true, .release);
        two.release.store(true, .release);
    }
    const a = f.arena.allocator();
    const svc = f.host.service();
    const i = try f.start(&one, "one");
    const k = try f.start(&two, "two");
    try waitForChildFlag(&one.entered);
    try waitForChildFlag(&two.entered);
    for ([_][]const u8{ i, k }) |id| _ = try svc.send(a, .{ .id = id, .message = "note A" }, &f.token);
    try std.testing.expectEqual(@as(usize, 1), f.host.view().rows[1].unread);
    const rows = f.host.view().rows;
    try std.testing.expectEqualStrings("one", rows[0].name.slice());
    try std.testing.expectEqualStrings("two", rows[1].name.slice());
    const one_start = rows[0].started_ms.?;
    const now = awakeMs(std.testing.io);
    try std.testing.expect(one_start <= now and rows[1].started_ms.? <= now);
    try std.testing.expectEqualStrings("Waiting for model response", rows[0].detail.slice());
    try std.testing.expect(rows[0].duration_ms == null and rows[1].duration_ms == null);
    _ = try svc.cancel(a, .{ .id = i }, &f.token);
    try waitForChildFlag(&one.saw_cancel);
    try std.testing.expectEqual(display.Phase.stopping, f.host.view().rows[0].phase);
    try std.testing.expectEqualStrings("Cancellation requested", f.host.view().rows[0].detail.slice());
    try std.testing.expect(f.host.view().rows[0].duration_ms == null);
    try std.testing.expectError(error.SubagentFinished, svc.send(a, .{ .id = i, .message = "late" }, &f.token));
    try std.testing.expect(!f.token.isRequested());
    var capture: ChildReportCapture = .{ .allocator = a };
    try svc.takeCompleted(a, &f.token, capture.sink());
    try std.testing.expect(capture.reports == null);
    one.release.store(true, .release);
    two.release.store(true, .release);
    const collected = try svc.get(a, .{ .id = i }, &f.token);
    const stopped = (try std.json.parseFromSliceLeaky(std.json.Value, a, collected.text, .{})).object;
    const stopped_row = f.host.view().rows[0];
    try std.testing.expectEqual(one_start, stopped_row.started_ms.?);
    try std.testing.expect(stopped_row.duration_ms.? <= awakeMs(std.testing.io) - one_start);
    try std.testing.expectEqualDeep(stopped_row, f.host.view().rows[0]);
    svc.acknowledge(collected.collection_id.?);
    try std.testing.expectEqualStrings("canceled", stopped.get("status").?.string);
    try std.testing.expectEqual(@as(i64, 1), stopped.get("unread").?.integer);
    const began = std.Io.Clock.awake.now(std.testing.io);
    while (f.host.view().rows[0].phase != .completed) {
        if (began.untilNow(std.testing.io, .awake).toMilliseconds() > 3000) return error.ChildFixtureTimeout;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(2), .awake);
    }
    for (0..2) |_| {
        const snap = (try std.json.parseFromSliceLeaky(std.json.Value, a, (try svc.status(a, .{ .id = k }, &f.token)).text, .{})).object;
        try std.testing.expectEqual(@as(i64, 0), snap.get("unread").?.integer);
        try std.testing.expect(snap.get("report") == null);
        try std.testing.expect(snap.get("notifications").?.array.items[0].object.get("read").?.bool);
    }
    var no_space = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, svc.takeCompleted(no_space.allocator(), &f.token, capture.sink()));
    capture.fail = true;
    try std.testing.expectError(error.OutOfMemory, svc.beforeFinish(a, &f.token, capture.sink()));
    try std.testing.expectEqual(@as(usize, 1), f.host.view().rows.len);
    capture.fail = false;
    try svc.beforeFinish(a, &f.token, capture.sink());
    const reports = (try std.json.parseFromSliceLeaky(std.json.Value, a, capture.reports.?, .{})).array.items;
    try std.testing.expectEqual(@as(usize, 1), reports.len);
    const out = reports[0].object;
    try std.testing.expectEqualStrings("child report", out.get("report").?.string);
    try std.testing.expectEqualStrings("observed.txt", out.get("side_effects").?.object.get("written_files").?.array.items[0].string);
    try std.testing.expect(two.saw_note);
    try std.testing.expect(!std.mem.eql(u8, &one.session, &two.session));
    try std.testing.expectError(error.UnknownSubagentId, svc.get(a, .{ .id = k }, &f.token));
    try std.testing.expectEqual(@as(usize, 0), f.host.view().rows.len);
    try svc.takeCompleted(a, &f.token, capture.sink()); // Duplicate append would fail.
    try svc.endTask(&f.token);
    svc.beginTask(&f.token);
    var redispatched: ChildModel = .{ .kind = .blocked };
    const fresh = try f.start(&redispatched, "one");
    try std.testing.expectEqualStrings("3", fresh);
    _ = try svc.get(a, .{ .id = fresh }, &f.token);
    try std.testing.expect(!std.mem.eql(u8, &one.session, &redispatched.session));
}

test "child execution cleanup poison signals siblings before the parent collects or exits" {
    var sibling: ChildModel = .{ .kind = .cancel };
    var faulty: ChildModel = .{ .kind = .cleanup_failure };
    const f = try ChildFixture.create();
    defer f.close();
    defer sibling.release.store(true, .release);
    _ = try f.start(&sibling, "sibling");
    try waitForChildFlag(&sibling.entered);
    const id = try f.start(&faulty, "faulty");
    try waitForChildFlag(&sibling.saw_cancel);
    try std.testing.expectError(error.CleanupFailed, f.host.checkReady());
    const svc = f.host.service();
    const result = try svc.get(f.arena.allocator(), .{ .id = id }, &f.token);
    try std.testing.expect(result.is_error and result.cleanup_failed);
    try std.testing.expectEqual(display.Phase.stopping, f.host.view().rows[0].phase);
    sibling.release.store(true, .release);
    try std.testing.expectError(error.CleanupFailed, svc.endTask(&f.token));
    // Cleanup outranks cancellation, but neither the interrupted sibling nor the
    // poisoned child's unacknowledged get loses its authoritative final report.
    const history = f.parent.messages();
    try std.testing.expectEqual(@as(usize, 2), history.len);
    try std.testing.expect(std.mem.indexOf(u8, history[0].blocks[0].text, "RootInterrupted") != null);
    try std.testing.expect(std.mem.indexOf(u8, history[1].blocks[0].text, "CleanupFailed") != null);
    try std.testing.expectEqual(@as(usize, 0), f.host.view().rows.len);
}

test "child execution root teardown joins the owned real process before returning" {
    var fake: ChildModel = .{ .kind = .process };
    const f = try ChildFixture.create();
    defer f.close();
    _ = try f.start(&fake, "process");
    const began = std.Io.Clock.awake.now(std.testing.io);
    const pid = while (true) {
        if (began.untilNow(std.testing.io, .awake).toMilliseconds() > 3000) return error.ChildFixtureTimeout;
        var buf: [32]u8 = undefined;
        if (f.tmp.dir.readFile(std.testing.io, "started.pid", &buf)) |text| {
            if (text.len != 0) break try std.fmt.parseInt(std.c.pid_t, text, 10);
        } else |err| if (err != error.FileNotFound) return err;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(2), .awake);
    };
    try f.host.service().endTask(&f.token);
    try std.testing.expect(pid > 1);
    const rc = std.c.kill(pid, @fromBackingInt(0));
    try std.testing.expect(rc != 0 and std.c.errno(rc) == .SRCH);
    try std.testing.expectEqual(@as(usize, 0), f.host.view().rows.len);
}

test "child preview screens large chunks and cross-boundary values before discarding any prefix" {
    var marker: u8 = 0;
    const guard = SecretGuard{ .context = &marker, .contains_fn = ChildFixture.containsFixtureSecret };
    const long: [1400]u8 = @splat('a');
    var stream: activity.Stream = .{};
    try std.testing.expectEqual(@as(usize, 0), stream.append(guard, false, " \n{\"report\":\"" ++ long ++ "\"}").len);
    try std.testing.expect(stream.hidden);
    try std.testing.expectEqual(@as(usize, 0), stream.append(guard, false, "tail").len);

    stream = .{};
    _ = stream.append(guard, false, "review fixture-");
    try std.testing.expectEqual(@as(usize, 0), stream.append(guard, false, "key" ++ long).len);
    try std.testing.expect(stream.hidden);

    stream = .{};
    _ = stream.append(guard, true, "Authoriz");
    try std.testing.expectEqual(@as(usize, 0), stream.append(guard, true, "ation: " ++ long).len);
    try std.testing.expect(stream.hidden);
    const visible = stream.append(guard, false, long ++ "检查完成");
    try std.testing.expect(!stream.hidden);
    try std.testing.expect(std.unicode.utf8ValidateSlice(visible.slice()));
    try std.testing.expect(std.mem.startsWith(u8, visible.slice(), "…"));
    try std.testing.expect(std.mem.endsWith(u8, visible.slice(), "检查完成"));
}

test "child preview never releases an unresolved prefix larger than the rolling window" {
    const Prefix = struct {
        fn safeEnd(_: *anyopaque, s: []const u8) usize {
            return std.mem.find(u8, s, "private-prefix-") orelse s.len;
        }
    };
    var marker: u8 = 0;
    const guard = SecretGuard{ .context = &marker, .contains_fn = ChildFixture.containsFixtureSecret, .stream_prefix_fn = Prefix.safeEnd };
    var stream: activity.Stream = .{};
    const part: [512]u8 = @splat('x');
    try std.testing.expectEqualStrings("before", stream.append(guard, false, "before private-prefix-" ++ part).slice());
    try std.testing.expectEqual(@as(usize, 0), stream.append(guard, false, &part).len);
    try std.testing.expect(stream.hidden);
    try std.testing.expectEqual(@as(usize, 0), stream.append(guard, false, "after").len);
}

test "steering skip in child activity has a neutral marker and no raw output" {
    var marker: u8 = 0;
    const guard = SecretGuard{ .context = &marker, .contains_fn = ChildFixture.containsFixtureSecret };
    const result = activity.summarize(std.testing.allocator, guard, "write_file", "write_file", .{ .is_error = true, .text = p.ToolResult.steering_skip });
    try std.testing.expectEqual(.canceled, result.kind);
    try std.testing.expectEqualStrings("[skipped after new input] write_file", result.action.slice());
    try std.testing.expectEqual(@as(usize, 0), result.output.len);
    const path: [512]u8 = @splat('x');
    const long = activity.summarize(std.testing.allocator, guard, "write_file", "write " ++ path, .{ .is_error = true, .text = p.ToolResult.result_unknown });
    try std.testing.expect(std.mem.startsWith(u8, long.action.slice(), "[result unknown, check before retrying]"));
}

test "child single and batch signal summaries use the same status" {
    var marker: u8 = 0;
    const guard = SecretGuard{ .context = &marker, .contains_fn = ChildFixture.containsFixtureSecret };
    const result = activity.summarize(std.testing.allocator, guard, "bash", "build", .{ .is_error = true, .text = "{\"signal\":15}" });
    try std.testing.expectEqualStrings("build · SIGTERM (15)", result.action.slice());
    const note = activity.batchResult(guard, .{ .id = 1, .index = 0, .total = 2, .command = "build", .phase = .failed, .signal = 15 }, "build");
    try std.testing.expectEqualStrings("#1 build · SIGTERM (15)", note.text.slice());
}
