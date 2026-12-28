test "tool argument types reject coercion across every published tool" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const Case = struct { []const u8, []const u8, anyerror };
    const cases = [_]Case{
        .{ "memory", "{\"action\":0}", error.UnexpectedToken },
        .{ "memory", "{\"action\":\"0\"}", error.InvalidEnumTag },
        .{ "memory", "{\"action\":\"List\"}", error.InvalidEnumTag },
        .{ "memory", "{\"action\":\"read\",\"topic\":[97]}", error.UnexpectedToken },
        .{ "memory", "{\"action\":\"list\",\"limit\":null}", error.UnexpectedToken },
        .{ "memory", "{\"action\":\"list\",\"offset\":\"0\"}", error.UnexpectedToken },
        .{ "write_file", "{\"path\":\"sample\",\"content\":[65]}", error.UnexpectedToken },
        .{ "write_file", "{\"path\":\"sample\",\"content\":\"\",\"overwrite\":1}", error.UnexpectedToken },
        .{ "read_file", "{\"path\":[97]}", error.UnexpectedToken },
        .{ "read_file", "{\"path\":\"a\",\"limit\":\"8\"}", error.UnexpectedToken },
        .{ "read_file", "{\"path\":\"a\",\"limit\":8.0}", error.InvalidNumber },
        .{ "read_file", "{\"path\":\"a\",\"offset\":8e0}", error.InvalidNumber },
        .{ "read_file", "{\"path\":\"a\",\"offset\":18446744073709551616}", error.InvalidNumber },
        .{ "read_image", "{\"path\":\"a\",\"question\":[63]}", error.UnexpectedToken },
        .{ "edit_file", "{\"path\":\"a\",\"edits\":[{\"old_text\":\"a\",\"new_text\":[98]}]}", error.UnexpectedToken },
        .{ "bash", "{\"command\":\"true\",\"commands\":null}", error.UnexpectedToken },
        .{ "bash", "{\"commands\":[{\"command\":\"true\",\"timeout_ms\":\"1\"}]}", error.UnexpectedToken },
        .{ "bash", "{\"commands\":[{\"command\":\"true\",\"command\":\"true\"}]}", error.DuplicateField },
        .{ "bash", "{\"commands\":[{}]}", error.MissingField },
        .{ "background", "{\"action\":\"list\",\"limit\":\"1\"}", error.InvalidBackgroundQuery },
        .{ "subagent", "{\"task\":\"summarize\",\"context\":[97]}", error.UnexpectedToken },
        .{ "subagent", "{\"task\":\"summarize\",\"effort\":2}", error.UnexpectedToken },
        .{ "send_subagent_message", "{\"id\":\"1\",\"message\":[65]}", error.UnexpectedToken },
        .{ "subagent_status", "{\"id\":[49]}", error.UnexpectedToken },
        .{ "cancel_subagent", "{\"id\":1}", error.UnexpectedToken },
        .{ "get_subagent_result", "{\"id\":\"1\",\"wait\":\"true\"}", error.UnexpectedToken },
    };
    for (cases) |case| try std.testing.expectError(case[2], parse(arena.allocator(), case[0], case[1], .{}));
}

test "work observations ignore JSON layout and explicit defaults but preserve paths, paging, scripts and timeouts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const limits: cfg.Limits = .{ .command_timeout_ms = 500 };
    const cases = [_]struct { []const u8, []const u8, []const u8, bool }{
        .{ "read_file", "{\"path\":\"a\"}", "{ \"offset\":0, \"limit\":32768, \"path\":\"\\u0061\" }", true },
        .{ "read_file", "{\"path\":\"a\"}", "{\"path\":\"a\",\"offset\":1}", false },
        .{ "read_file", "{\"path\":\"a\"}", "{\"path\":\"a\",\"limit\":10}", false },
        .{ "read_file", "{\"path\":\"a\"}", "{\"path\":\"b\"}", false },
        .{ "bash", "{\"command\":\"echo x\"}", "{ \"timeout_ms\":500, \"command\":\"echo\\u0020x\" }", true },
        .{ "bash", "{\"command\":\"echo x\"}", "{\"command\":\"echo  x\"}", false },
        .{ "bash", "{\"command\":\"echo x\"}", "{\"command\":\"echo x\\n\"}", false },
        .{ "bash", "{\"command\":\"echo x\"}", "{\"command\":\"echo x\",\"timeout_ms\":501}", false },
        .{ "bash", "{\"command\":\"echo x\"}", "{\"commands\":[{\"command\":\"echo x\"}]}", false },
        .{ "bash", "{\"commands\":[{\"command\":\"a\"}],\"timeout_ms\":99}", "{\"commands\":[{\"command\":\"a\",\"timeout_ms\":99}]}", true },
        .{ "bash", "{\"commands\":[{\"command\":\"a\"},{\"command\":\"b\"}]}", "{\"commands\":[{\"command\":\"b\"},{\"command\":\"a\"}]}", false },
    };
    for (cases) |case| {
        const left = try parse(a, case[0], case[1], limits);
        const right = try parse(a, case[0], case[2], limits);
        try std.testing.expectEqual(case[3], left.observationKey(limits).? == right.observationKey(limits).?);
    }
}

test "tool argument types preserve nullable fields defaults precision and owned text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var source = "{\"path\":\"a\",\"content\":\"hi\\u0021\",\"overwrite\":true}".*;
    const write = (try parse(a, "write_file", &source, .{})).write_file;
    @memset(&source, 0);
    try std.testing.expectEqualStrings("a", write.path);
    try std.testing.expectEqualStrings("hi!", write.content);
    try std.testing.expect(write.overwrite);
    const read = (try parse(a, "read_file", "{\"path\":\"a\",\"offset\":18446744073709551615}", .{})).read_file;
    try std.testing.expectEqual(std.math.maxInt(u64), read.offset);
    try std.testing.expect(read.limit == null);
    // Ordinary unsigned DTOs accepted numeric -0; only background requires digit-only cursors.
    try std.testing.expectEqual(@as(u64, 0), (try parse(a, "read_file", "{\"path\":\"a\",\"offset\":-0}", .{})).read_file.offset);
    try std.testing.expectError(error.InvalidBackgroundQuery, parse(a, "background", "{\"action\":\"list\",\"after\":-0}", .{}));
    const req = (try parse(a, "subagent", "{\"task\":\"summarize\",\"name\":null,\"context\":null,\"model\":null,\"effort\":null}", .{})).subagent;
    try std.testing.expect(req.name == null and req.context == null and req.model == null and req.effort == null);
    try std.testing.expect((try parse(a, "memory", "{\"action\":\"l\\u0069st\",\"offset\":0,\"limit\":1}", .{})).memory.action == .list);
}

test "tool argument types stop invalid preparation before fake child dispatch" {
    const Fake = struct {
        calls: usize = 0,
        fn start(ctx: *anyopaque, _: std.mem.Allocator, _: subagent.Request, _: *const p.Cancellation) !subagent.Result {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            return .{ .text = "ok" };
        }
        fn dispatch(tools: *Tools, a: std.mem.Allocator, arguments: []const u8) !void {
            const e = tools.executor();
            const prepared = try e.prepare_fn(e.context, a, .{ .id = "call", .name = "subagent", .arguments = arguments });
            var cancel: p.Cancellation = .{};
            _ = try e.execute_fn(e.context, a, prepared, &cancel);
        }
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cfg_fixture: cfg.Config = .{ .provider = .{ .base_url = "http://unused.invalid" }, .model = .{ .name = "fake", .context_tokens = 65536 } };
    var fake: Fake = .{};
    var tools: Tools = .{ .root = undefined, .memory = undefined, .environment = undefined, .config = &cfg_fixture, .subagent = .{ .context = &fake, .run_fn = Fake.start } };
    try std.testing.expectError(error.UnexpectedToken, Fake.dispatch(&tools, arena.allocator(), "{\"task\":[65]}"));
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try Fake.dispatch(&tools, arena.allocator(), "{\"task\":\"A\"}");
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
}

test "subagent tools are root capabilities with distinct non-consuming status and blocking collect" {
    const Fake = struct {
        fn start(_: *anyopaque, _: std.mem.Allocator, req: subagent.Request, _: *const p.Cancellation) !subagent.Result {
            try std.testing.expectEqualStrings("compare", req.name.?);
            if (std.mem.eql(u8, req.effort.?, "low")) return error.UnsupportedReasoningEffort;
            try std.testing.expectEqualStrings("high", req.effort.?);
            return .{ .text = "{\"id\":\"1\",\"status\":\"running\"}" };
        }
        fn status(_: *anyopaque, _: std.mem.Allocator, q: subagent.Query, _: *const p.Cancellation) !subagent.Result {
            try std.testing.expect(!q.wait);
            return .{ .text = "status without report" };
        }
        fn get(_: *anyopaque, _: std.mem.Allocator, q: subagent.Query, _: *const p.Cancellation) !subagent.Result {
            try std.testing.expect(q.wait);
            return .{ .text = "terminal report" };
        }
    };
    var dummy: u8 = 0;
    const config: cfg.Config = .{ .provider = .{ .base_url = "http://unused.invalid" }, .model = .{ .name = "fake", .context_tokens = 65536 } };
    var tools: Tools = .{ .root = undefined, .memory = undefined, .config = &config, .environment = undefined, .allow_memory = false };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cancel: p.Cancellation = .{};
    const start = try parse(a, "subagent", "{\"task\":\"check the two files\",\"name\":\"compare\",\"effort\":\"high\"}", .{});
    const hidden = tools.executor();
    try std.testing.expectEqual(@as(usize, 4), hidden.schemas.len);
    for (parent_schemas) |schema| {
        try std.testing.expectError(error.SubagentDisabled, Tools.prepare(&tools, a, .{ .id = "call", .name = schema.name, .arguments = "not JSON" }));
    }
    try std.testing.expectError(error.MemoryDisabled, Tools.prepare(&tools, a, .{ .id = "call", .name = "memory", .arguments = "not JSON" }));
    try std.testing.expectError(error.SubagentDisabled, tools.execute(a, start, &cancel));
    try std.testing.expectError(error.UnknownTool, parse(a, "message_parent", "{}", .{}));
    try std.testing.expectError(error.UnknownField, parse(a, "subagent_status", "{\"id\":\"1\",\"wait\":false}", .{}));
    try std.testing.expectError(error.UseSubagentStatus, parse(a, "get_subagent_result", "{\"id\":\"1\",\"wait\":false}", .{}));
    tools.subagent = .{ .context = &dummy, .run_fn = Fake.start, .status_fn = Fake.status, .get_fn = Fake.get };
    tools.allow_memory = true;
    const enabled = tools.executor();
    try std.testing.expectEqual(@as(usize, 11), enabled.schemas.len);
    try std.testing.expect(std.mem.find(u8, enabled.schemas[4].description, "Omit model and effort") != null);
    const override = try parse(a, "subagent", "{\"task\":\"check\",\"name\":\"compare\",\"effort\":\"low\"}", .{});
    const rejected = try tools.execute(a, override, &cancel);
    try std.testing.expect(rejected.is_error and rejected.agent == null and rejected.collection_id == null);
    const detail = try std.json.parseFromSliceLeaky(std.json.Value, a, rejected.text, .{});
    try std.testing.expectEqualStrings("UnsupportedReasoningEffort", detail.object.get("code").?.string);
    try std.testing.expect(std.mem.find(u8, detail.object.get("hint").?.string, "Omit effort") != null);
    try std.testing.expect(!detail.object.contains("id"));
    for (parent_schemas, enabled.schemas[4..][0..parent_schemas.len]) |expected, offered| {
        try std.testing.expectEqualStrings(expected.name, offered.name);
        _ = try std.json.parseFromSliceLeaky(std.json.Value, a, offered.parameters_json, .{});
    }
    try std.testing.expectEqualStrings("{\"id\":\"1\",\"status\":\"running\"}", (try tools.execute(a, start, &cancel)).text);
    const q = "{\"id\":\"1\"}";
    try std.testing.expectEqualStrings("status without report", (try tools.execute(a, try parse(a, "subagent_status", q, .{}), &cancel)).text);
    try std.testing.expectEqualStrings("terminal report", (try tools.execute(a, try parse(a, "get_subagent_result", q, .{}), &cancel)).text);
    const failed = Tools.mapChildResult(.{ .text = "cleanup", .canceled = true, .cleanup_failed = true });
    try std.testing.expect(failed.is_error and failed.cleanup_failed and !failed.canceled);
}

test "bash batch parses independent commands and rejects mixed modes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const batch = try parse(a, "bash", "{\"commands\":[{\"command\":\"printf one\"},{\"command\":\"printf two\",\"timeout_ms\":5000}]}", .{});
    try std.testing.expect(batch.bash.command.len == 0);
    try std.testing.expectEqual(@as(usize, 2), batch.bash.commands.len);
    try std.testing.expectEqualStrings("printf two", batch.bash.commands[1].command);
    try std.testing.expectEqual(@as(?u32, 5000), batch.bash.commands[1].timeout_ms);
    try std.testing.expectError(error.InvalidCommand, parse(a, "bash", "{\"command\":\"true\",\"commands\":[{\"command\":\"true\"}]}", .{}));
    try std.testing.expectError(error.InvalidCommand, parse(a, "bash", "{}", .{}));
    try std.testing.expectError(error.InvalidCommand, parse(a, "bash", "{\"commands\":[{\"command\":\"true\"}],\"background\":true}", .{}));
    try std.testing.expectError(error.InvalidCommandTimeout, parse(a, "bash", "{\"commands\":[{\"command\":\"true\",\"timeout_ms\":0}]}", .{}));
    const entry = "{\"command\":\"true\"}";
    var max_entries: [20][]const u8 = undefined;
    for (&max_entries) |*item| item.* = entry;
    const max_joined = try std.mem.join(a, ",", &max_entries);
    const max_batch = try std.fmt.allocPrint(a, "{{\"commands\":[{s}]}}", .{max_joined});
    try std.testing.expectEqual(@as(usize, 20), (try parse(a, "bash", max_batch, .{})).bash.commands.len);
    var entries: [21][]const u8 = undefined;
    for (&entries) |*item| item.* = entry;
    const joined = try std.mem.join(a, ",", &entries);
    const too_many = try std.fmt.allocPrint(a, "{{\"commands\":[{s}]}}", .{joined});
    try std.testing.expectError(error.InvalidCommand, parse(a, "bash", too_many, .{}));
}

test "bash batch returns ordered bounded results and rejects high-risk batches" {
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    const config: cfg.Config = .{ .provider = .{ .base_url = "http://127.0.0.1" }, .model = .{ .name = "fake", .context_tokens = 10000 } };
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tools: Tools = .{ .root = &sandbox.root, .memory = undefined, .config = &config, .environment = &env };
    var cancel: p.Cancellation = .{};
    const commands = [_]BashCommand{
        .{ .command = "printf one" },
        .{ .command = "printf two" },
        .{ .command = "sh -c 'exit 3'" },
        .{ .command = "printf four" },
        .{ .command = "printf five" },
        .{ .command = "printf six" },
    };
    const result = try tools.execute(a, .{ .bash = .{ .commands = &commands } }, &cancel);
    try std.testing.expect(result.is_error);
    try std.testing.expect(!result.canceled);
    const json = try std.json.parseFromSliceLeaky(std.json.Value, a, result.text, .{});
    const rows = json.object.get("commands").?.array.items;
    try std.testing.expectEqual(@as(usize, 6), rows.len);
    try std.testing.expectEqualStrings("one", rows[0].object.get("stdout").?.string);
    try std.testing.expectEqualStrings("two", rows[1].object.get("stdout").?.string);
    try std.testing.expectEqual(@as(i64, 3), rows[2].object.get("exit_code").?.integer);
    try std.testing.expect(rows[2].object.get("failed").?.bool);
    try std.testing.expectEqualStrings("four", rows[3].object.get("stdout").?.string);
    try std.testing.expectEqualStrings("five", rows[4].object.get("stdout").?.string);
    try std.testing.expectEqualStrings("six", rows[5].object.get("stdout").?.string);
    const blocked = try Tools.prepare(&tools, a, .{ .id = "b", .name = "bash", .arguments = "{\"commands\":[{\"command\":\"printf one\"},{\"command\":\"rm -rf /\"}]}" });
    try std.testing.expectEqual(@as(u8, 2), blocked.batch_rejection.?.blocked_index);
    try std.testing.expectEqual(p.BatchRiskKind.sensitive_write, blocked.batch_rejection.?.risk);
    try std.testing.expect(blocked.batch_updates == null);
}

test "bash capture facts preserve ownership, truncation and optional termination" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out = "stdout".*;
    var err = "stderr".*;
    const result = process.Result{ .stdout = &out, .stderr = &err, .stdout_bytes = 100, .stderr_bytes = 6, .truncated = true, .term = .{ .signal = .TERM }, .timed_out = true };
    var single = j.object(a);
    var batch = j.object(a);
    try std.testing.expect(try putBashResult(a, &single, result, .borrow, result.term));
    try std.testing.expect(try putBashResult(a, &batch, result, .own, result.term));
    try std.testing.expectEqualStrings(try j.encode(a, single), try j.encode(a, batch));
    @memset(&out, 'x');
    @memset(&err, 'y');
    try std.testing.expectEqualStrings("xxxxxx", single.object.get("stdout").?.string);
    try std.testing.expectEqualStrings("yyyyyy", single.object.get("stderr").?.string);
    try std.testing.expectEqualStrings("stdout", batch.object.get("stdout").?.string);
    try std.testing.expectEqualStrings("stderr", batch.object.get("stderr").?.string);
    try std.testing.expectEqual(@as(i64, 100), batch.object.get("stdout_bytes").?.integer);
    try std.testing.expectEqual(@as(i64, 6), batch.object.get("stderr_bytes").?.integer);
    try std.testing.expect(batch.object.get("timed_out").?.bool and batch.object.get("truncated").?.bool);
    try std.testing.expect(!batch.object.get("canceled").?.bool and !batch.object.get("cleanup_failed").?.bool);
    try std.testing.expectEqual(@as(i64, @backingInt(result.term.?.signal)), batch.object.get("signal").?.integer);
    try std.testing.expectEqualStrings("SIGTERM", batch.object.get("signal_name").?.string);
    try std.testing.expect(!batch.object.contains("exit_code"));
    var unlaunched = j.object(a);
    _ = try putBashResult(a, &unlaunched, result, .own, null);
    try std.testing.expect(!unlaunched.object.contains("signal") and !unlaunched.object.contains("signal_name") and !unlaunched.object.contains("exit_code"));

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var denied = j.object(failing.allocator());
    try std.testing.expectError(error.OutOfMemory, putBashResult(failing.allocator(), &denied, result, .own, result.term));
}

test "bash signal names follow the target and only describe actual termination signals" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result: process.Result = .{ .stdout = "", .stderr = "", .stdout_bytes = 0, .stderr_bytes = 0, .truncated = false, .canceled = true };
    var canceled = j.object(a);
    _ = try putBashResult(a, &canceled, result, .borrow, .{ .signal = .USR1 });
    try std.testing.expect(canceled.object.get("canceled").?.bool);
    try std.testing.expectEqual(@as(i64, @backingInt(std.posix.SIG.USR1)), canceled.object.get("signal").?.integer);
    try std.testing.expectEqualStrings("SIGUSR1", canceled.object.get("signal_name").?.string);
    var unknown = j.object(a);
    _ = try putBashResult(a, &unknown, result, .borrow, .{ .signal = @fromBackingInt(63) });
    try std.testing.expectEqual(@as(i64, 63), unknown.object.get("signal").?.integer);
    try std.testing.expect(!unknown.object.contains("signal_name"));
    var exited = j.object(a);
    _ = try putBashResult(a, &exited, result, .borrow, .{ .exited = 143 });
    try std.testing.expectEqual(@as(i64, 143), exited.object.get("exit_code").?.integer);
    try std.testing.expect(!exited.object.contains("signal") and !exited.object.contains("signal_name"));
}

test "bash batch starts independent commands concurrently" {
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    const config: cfg.Config = .{ .provider = .{ .base_url = "http://127.0.0.1" }, .model = .{ .name = "fake", .context_tokens = 10000 } };
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tools: Tools = .{ .root = &sandbox.root, .memory = undefined, .config = &config, .environment = &env };
    var cancel: p.Cancellation = .{};
    const first_cmd = try std.fmt.allocPrint(a, "/usr/bin/touch {s}/first; while [ ! -f {s}/second ]; do /bin/sleep 0.01; done", .{ sandbox.root.path, sandbox.root.path });
    const second_cmd = try std.fmt.allocPrint(a, "while [ ! -f {s}/first ]; do /bin/sleep 0.01; done; /usr/bin/touch {s}/second", .{ sandbox.root.path, sandbox.root.path });
    const commands = [_]BashCommand{
        .{ .command = first_cmd },
        .{ .command = second_cmd },
    };
    const result = try tools.execute(a, .{ .bash = .{ .commands = &commands, .timeout_ms = 2000 } }, &cancel);
    try std.testing.expect(!result.is_error);
    _ = try sandbox.root.dir.statFile(std.testing.io, "first", .{});
    _ = try sandbox.root.dir.statFile(std.testing.io, "second", .{});
}

const BatchProgressFixture = struct {
    const Mode = enum { complete, cancel, disconnect };
    mode: Mode,
    dir: std.Io.Dir,
    commands: []const BashCommand,
    arguments: []const u8,
    cancel: *p.Cancellation,
    owner: std.Thread.Id,
    calls: usize = 0,
    parent: ?u64 = null,
    result_count: usize = 0,
    events: [60]p.BatchProgress = undefined,
    count: usize = 0,
    valid: bool = true,

    fn call(raw: *anyopaque, a: std.mem.Allocator, _: p.Request, _: p.ModelSink) !p.Outcome {
        const f: *@This() = @ptrCast(@alignCast(raw));
        f.calls += 1;
        if (f.calls == 1) {
            const blocks = try a.alloc(p.Block, 1);
            blocks[0] = .{ .tool_call = .{ .id = "model-id", .name = "bash", .arguments = f.arguments } };
            return .{ .success = .{ .message = .{ .role = .assistant, .blocks = blocks }, .finish = .tool_calls } };
        }
        return .{ .success = .{ .message = .{ .role = .assistant, .blocks = &.{.{ .text = "done" }} }, .finish = .stop } };
    }

    fn emit(raw: ?*anyopaque, event: runtime.Event, _: *const p.Cancellation) !void {
        const f: *@This() = @ptrCast(@alignCast(raw.?));
        switch (event) {
            .tool_started => |s| f.parent = s.id,
            .tool_result => |s| {
                f.result_count += 1;
                f.valid = f.valid and f.parent == s.id;
            },
            .batch_progress => |v| {
                if (v.index >= f.commands.len or f.count >= f.events.len) return error.InvalidProgress;
                f.valid = f.valid and f.owner == std.Thread.getCurrentId() and f.result_count == 0 and f.parent == v.id and
                    v.total == f.commands.len and std.unicode.utf8ValidateSlice(v.command) and
                    std.mem.eql(u8, v.command, if (v.index == 3) f.commands[3].command[0..511] else f.commands[v.index].command);
                f.events[f.count] = v;
                f.events[f.count].command = ""; // Host borrows bytes only during emit.
                f.count += 1;
                if (v.index == 1 and v.phase == .succeeded) switch (f.mode) {
                    .complete => try f.dir.writeFile(std.testing.io, .{ .sub_path = "release", .data = "ok" }),
                    .cancel => f.cancel.cancel(),
                    .disconnect => return error.Disconnected,
                };
            },
            else => {},
        }
    }

    fn run(mode: Mode) !void {
        var sandbox = try TempProject.init();
        defer sandbox.deinit();
        var config: cfg.Config = .{ .provider = .{ .base_url = "http://unused.invalid" }, .model = .{ .name = "fake", .context_tokens = 65536, .protocol = .chat } };
        var env = std.process.Environ.Map.init(std.testing.allocator);
        defer env.deinit();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var tools: Tools = .{ .root = &sandbox.root, .memory = undefined, .config = &config, .environment = &env, .allow_memory = false };
        var cancel: p.Cancellation = .{};
        var commands: [20]BashCommand = @splat(.{ .command = ":" });
        // Only the Runtime's live callback can release the first process. Its
        // sibling confirms that it has really started before triggering action.
        commands[0].command = ": > ready; while [ ! -f release ]; do /bin/sleep 0.01; done; printf released";
        commands[1].command = "while [ ! -f ready ]; do /bin/sleep 0.01; done";
        commands[2] = .{ .command = "/bin/sleep 5", .timeout_ms = 60 };
        const padding: [503]u8 = @splat(' ');
        commands[3].command = try std.mem.concat(arena.allocator(), u8, &.{ "exit 7 #", &padding, "中文" });
        commands[4].command = "kill -TERM $$";
        commands[5].command = ": > sixth";
        const args = try std.json.Stringify.valueAlloc(arena.allocator(), .{ .commands = commands, .timeout_ms = 3000 }, .{ .emit_null_optional_fields = false });
        var f: @This() = .{ .mode = mode, .dir = sandbox.tmp.dir, .commands = &commands, .arguments = args, .cancel = &cancel, .owner = std.Thread.getCurrentId() };
        var rt = try runtime.Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &f, .call_fn = call }, tools.executor(), .{ .context = &f, .emit_fn = emit }, "");
        defer rt.deinit();
        const terminal = try rt.run("exercise batch", &cancel);
        const expected: runtime.Status = switch (mode) {
            .complete => .success,
            .cancel => .canceled,
            .disconnect => .failed,
        };
        try std.testing.expectEqual(expected, terminal.status);
        if (mode == .disconnect) {
            try std.testing.expectEqual(error.HostDisconnected, terminal.detail.?);
            try std.testing.expect(!cancel.isRequested());
        }
        try std.testing.expect(f.valid and f.parent != null and f.result_count == 1 and !rt.poisoned);
        try std.testing.expectEqual(@as(usize, if (mode == .complete) 2 else 1), f.calls);
        var results: ?[]const std.json.Value = null;
        var result_text: []const u8 = "";
        for (rt.messages()) |m| for (m.blocks) |b| if (b == .tool_result) {
            try std.testing.expect(results == null);
            const value = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), b.tool_result.text, .{});
            results = value.object.get("commands").?.array.items;
            result_text = b.tool_result.text;
        };
        const rows = results orelse return error.MissingToolResult;
        try std.testing.expectEqual(commands.len, rows.len);
        var phases: [commands.len]?p.BatchProgress.Phase = @splat(null);
        var starts: [commands.len]?u64 = @splat(null);
        for (f.events[0..f.count], 0..) |v, ordinal| {
            const idx = v.index;
            if (ordinal < commands.len) {
                try std.testing.expect(v.phase == .queued and idx == ordinal and v.duration_ms == null and v.started_ms == null);
            } else switch (v.phase) {
                .queued => return error.DuplicateQueue,
                .running => {
                    try std.testing.expect(phases[idx] == .queued and v.started_ms != null and v.duration_ms == null);
                    if (idx >= 5) for (phases[0..5]) |phase| try std.testing.expect(phase != .running and phase != .queued);
                    starts[idx] = v.started_ms;
                },
                .skipped => try std.testing.expect(phases[idx] == .queued and v.duration_ms == null and v.started_ms == null and v.exit_code == null and v.signal == null),
                else => {
                    try std.testing.expect(phases[idx] == .running and v.started_ms == starts[idx]);
                    try std.testing.expectEqual(@as(i64, @intCast(v.duration_ms.?)), rows[idx].object.get("duration_ms").?.integer);
                    if (rows[idx].object.get("exit_code")) |code| try std.testing.expectEqual(code.integer, @as(i64, v.exit_code.?));
                    if (rows[idx].object.get("signal")) |sig| try std.testing.expectEqual(sig.integer, @as(i64, v.signal.?));
                },
            }
            phases[idx] = v.phase;
        }
        // Cold history has no ephemeral events. Pass the actual tool result
        // through the same safe projection and row settlement as a new view.
        const Batch = @import("../presentation/batch.zig").Batch;
        const parsed_args = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), args, .{});
        const cold = (try Batch.fromArguments(std.testing.allocator, parsed_args.object)).?;
        defer cold.deinit(std.testing.allocator);
        const safe = try @import("../util/batch_display.zig").project(arena.allocator(), result_text);
        try cold.settle(std.testing.allocator, safe, false);
        for (cold.rows, phases, rows) |child, live, saved| {
            try std.testing.expectEqual(live, child.phase);
            try std.testing.expectEqualStrings(@tagName(live.?), saved.object.get("phase").?.string);
            if (live == .skipped) try std.testing.expect(child.duration_ms == null and !saved.object.contains("duration_ms"));
        }
        try std.testing.expect(phases[1] == .succeeded);
        if (mode == .complete) {
            try std.testing.expectEqual(@as(usize, 60), f.count);
            try std.testing.expect(phases[0] == .succeeded and phases[2] == .timed_out and phases[3] == .failed and phases[4] == .failed);
            try std.testing.expectEqualStrings("released", rows[0].object.get("stdout").?.string);
            try std.testing.expectEqual(@as(i64, 7), rows[3].object.get("exit_code").?.integer);
            try std.testing.expectEqual(@as(i64, 15), rows[4].object.get("signal").?.integer);
            try std.testing.expectEqualStrings("SIGTERM", rows[4].object.get("signal_name").?.string);
            try std.testing.expect(!rows[0].object.contains("signal_name") and !rows[3].object.contains("signal_name"));
            for (phases[5..]) |phase| try std.testing.expect(phase == .succeeded);
        } else {
            try std.testing.expect(phases[0] == .canceled);
            for (phases[5..]) |phase| try std.testing.expect(phase == .skipped);
            try std.testing.expectError(error.FileNotFound, sandbox.tmp.dir.statFile(std.testing.io, "sixth", .{}));
        }
    }
};

test "bash batch progress streams real child lifecycles before group join" {
    try BatchProgressFixture.run(.complete);
}

test "bash batch progress pre-exec failure never reports running or elapsed time" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const len = try tmp.dir.realPath(t.io, &path);
    var root = try fs.Root.open(t.allocator, t.io, path[0..len]);
    defer root.deinit();
    const file = try tmp.dir.createFile(t.io, "not-a-directory", .{});
    defer file.close(t.io);
    // Valid, borrowed fd of the wrong kind: fchdir fails before exec. The
    // real process runner owns cleanup; the original Root still owns its dir.
    var borrowed = root;
    borrowed.dir.handle = file.handle;
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    var cancel: p.Cancellation = .{};
    const commands = [_]BashCommand{.{ .command = ":" }};
    var updates: runtime.BatchUpdates = .{ .commands = &commands, .io = t.io };
    var job = Tools.BatchJob.init(&borrowed, &env, commands[0].command, 2000, 128, &cancel);
    defer job.deinit();
    job.updates = &updates;
    job.run();
    try t.expectEqual(@as(usize, 1), updates.written);
    const terminal = updates.entries[0];
    try t.expect(terminal.phase == .failed and terminal.started_ms == null and terminal.duration_ms == null);
    try t.expect(terminal.exit_code == null and terminal.signal == null);
}

test "bash batch progress cancellation skips later waves without a start time and restores cold" {
    try BatchProgressFixture.run(.cancel);
}

test "bash batch progress host failure joins children and keeps the actual result" {
    try BatchProgressFixture.run(.disconnect);
}

test "todo_write accepts a bounded Unicode plan and rejects ambiguous or unsafe replacements" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const valid = try parse(a, "todo_write",
        \\{"todos":[{"content":"检查布局","status":"in_progress"},{"content":"Run checks","status":"blocked"}]}
    , .{});
    try std.testing.expectEqualStrings("检查布局", valid.todo_write.rows[0].text());
    try std.testing.expectEqual(todo.Status.blocked, valid.todo_write.rows[1].status);
    try std.testing.expectError(error.EmptyTodoList, parse(a, "todo_write", "{\"todos\":[]}", .{}));
    try std.testing.expectError(error.DuplicateTodoContent, parse(a, "todo_write",
        \\{"todos":[{"content":"检查配置","status":"completed"},{"content":" 检查配置 ","status":"pending"}]}
    , .{}));
    try std.testing.expectError(error.MultipleActiveTodos, parse(a, "todo_write",
        \\{"todos":[{"content":"a","status":"in_progress"},{"content":"b","status":"in_progress"}]}
    , .{}));
    try std.testing.expectError(error.UnexpectedToken, parse(a, "todo_write",
        \\{"todos":[{"content":"a","status":1}]}
    , .{}));
    try std.testing.expectError(error.UnknownField, parse(a, "todo_write",
        \\{"todos":[{"content":"a","status":"blocked","extra":true}]}
    , .{}));
    const too_long: [todo.max_bytes + 1]u8 = @splat('x');
    for ([_][]const u8{ " ", "a\r\nb", "x\x1b[0m", "a\u{202e}b", &too_long }) |bad| {
        try std.testing.expectError(error.InvalidTodoContent, todo.validate(&.{.{ .content = bad, .status = .pending }}));
    }
    const too_many: [todo.max_items + 1]todo.Item = @splat(.{ .content = "Task", .status = .pending });
    try std.testing.expectError(error.TooManyTodos, todo.validate(&too_many));
}
