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
    try std.testing.expectEqual(@as(usize, 10), enabled.schemas.len);
    try std.testing.expect(std.mem.find(u8, enabled.schemas[4].description, "Omit model and effort") != null);
    const override = try parse(a, "subagent", "{\"task\":\"check\",\"name\":\"compare\",\"effort\":\"low\"}", .{});
    const rejected = try tools.execute(a, override, &cancel);
    try std.testing.expect(rejected.is_error and rejected.agent == null and rejected.collection_id == null);
    const detail = try std.json.parseFromSliceLeaky(std.json.Value, a, rejected.text, .{});
    try std.testing.expectEqualStrings("UnsupportedReasoningEffort", detail.object.get("code").?.string);
    try std.testing.expect(std.mem.find(u8, detail.object.get("hint").?.string, "Omit effort") != null);
    try std.testing.expect(!detail.object.contains("id"));
    for (parent_schemas, enabled.schemas[4..9]) |expected, offered| {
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
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(std.testing.io, &buffer);
    var root = try fs.Root.open(std.testing.allocator, std.testing.io, buffer[0..n]);
    defer root.deinit();
    const config: cfg.Config = .{ .provider = .{ .base_url = "http://127.0.0.1" }, .model = .{ .name = "fake", .context_tokens = 10000 } };
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tools: Tools = .{ .root = &root, .memory = undefined, .config = &config, .environment = &env };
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
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(std.testing.io, &buffer);
    var root = try fs.Root.open(std.testing.allocator, std.testing.io, buffer[0..n]);
    defer root.deinit();
    const config: cfg.Config = .{ .provider = .{ .base_url = "http://127.0.0.1" }, .model = .{ .name = "fake", .context_tokens = 10000 } };
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tools: Tools = .{ .root = &root, .memory = undefined, .config = &config, .environment = &env };
    var cancel: p.Cancellation = .{};
    const first_cmd = try std.fmt.allocPrint(a, "/usr/bin/touch {s}/first; while [ ! -f {s}/second ]; do /bin/sleep 0.01; done", .{ root.path, root.path });
    const second_cmd = try std.fmt.allocPrint(a, "while [ ! -f {s}/first ]; do /bin/sleep 0.01; done; /usr/bin/touch {s}/second", .{ root.path, root.path });
    const commands = [_]BashCommand{
        .{ .command = first_cmd },
        .{ .command = second_cmd },
    };
    const result = try tools.execute(a, .{ .bash = .{ .commands = &commands, .timeout_ms = 2000 } }, &cancel);
    try std.testing.expect(!result.is_error);
    _ = try root.dir.statFile(std.testing.io, "first", .{});
    _ = try root.dir.statFile(std.testing.io, "second", .{});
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
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffer: [4096]u8 = undefined;
        const n = try tmp.dir.realPath(std.testing.io, &buffer);
        var root = try fs.Root.open(std.testing.allocator, std.testing.io, buffer[0..n]);
        defer root.deinit();
        var config: cfg.Config = .{ .provider = .{ .base_url = "http://unused.invalid" }, .model = .{ .name = "fake", .context_tokens = 65536, .protocol = .chat } };
        var env = std.process.Environ.Map.init(std.testing.allocator);
        defer env.deinit();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var tools: Tools = .{ .root = &root, .memory = undefined, .config = &config, .environment = &env, .allow_memory = false };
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
        var f: @This() = .{ .mode = mode, .dir = tmp.dir, .commands = &commands, .arguments = args, .cancel = &cancel, .owner = std.Thread.getCurrentId() };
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
            try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "sixth", .{}));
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

test "tool schemas have stable order and valid JSON" {
    try std.testing.expectEqualStrings("read_file", schemas[0].name);
    try std.testing.expectEqualStrings("memory", schemas[3].name);

    for (schemas) |schema| {
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, schema.parameters_json, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value == .object);
    }
}
test "edit parsing accepts more than 128 edits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const item = "{\"old_text\":\"a\",\"new_text\":\"b\"},";
    const count = 160;
    const prefix = try a.alloc(u8, item.len * (count - 1));
    for (0..count - 1) |i| @memcpy(prefix[i * item.len ..][0..item.len], item);
    const suffix = "{\"old_text\":\"a\",\"new_text\":\"b\"}";
    const at_limit = try std.fmt.allocPrint(a, "{{\"path\":\"a\",\"edits\":[{s}{s}]}}", .{ prefix, suffix });
    const valid = try parse(a, "edit_file", at_limit, .{});
    try std.testing.expectEqual(@as(usize, count), valid.edit_file.edits.len);
}
test "memory prepare carries its parsed payload and no review input" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buffer);
    var root = try fs.Root.open(std.testing.allocator, io, buffer[0..n]);
    defer root.deinit();
    const config: cfg.Config = .{ .provider = .{ .base_url = "http://127.0.0.1" }, .model = .{ .name = "fake", .context_tokens = 10000 } };
    var tools: Tools = .{ .root = &root, .memory = undefined, .config = &config, .environment = undefined };
    const selected = tools.executor().schemas;
    try std.testing.expectEqualStrings(schemas[2].description, selected[2].description);
    try std.testing.expectEqualStrings(schemas[3].description, selected[3].description);
    for ([_][]const u8{ "Respect read-only tasks", "skip unchanged facts and one-off requests", "only after a successful write", "read before updating to preserve unrelated entries" }) |rule|
        try std.testing.expect(std.mem.indexOf(u8, selected[3].description, rule) != null);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const calls = [_][]const u8{
        "{\"action\":\"write\",\"topic\":\"notes\",\"content\":\"durable fact\"}",
        "{\"action\":\"read\",\"topic\":\"notes\"}",
        "{\"action\":\"delete\",\"topic\":\"notes\"}",
        "{\"action\":\"write\",\"topic\":\"notes.md\",\"content\":\"durable fact\"}",
        "{\"action\":\"read\",\"topic\":\"notes.md\"}",
        "{\"action\":\"delete\",\"topic\":\"notes.md\"}",
        "{\"action\":\"list\"}",
    };
    for (calls) |arguments| {
        const prepared = try Tools.prepare(&tools, a, .{ .id = "m", .name = "memory", .arguments = arguments });
        const action: *const Action = @ptrCast(@alignCast(prepared.payload));
        try std.testing.expect(action.* == .memory);
        // The on-disk `.md` suffix is accepted and normalized for the store.
        if (action.memory.action != .list) try std.testing.expectEqualStrings("notes", action.memory.topic.?);
        if (action.memory.action == .write) try std.testing.expectEqualStrings("durable fact", action.memory.content.?);
    }
}
test "prepare reports the one file a write or edit will change" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buffer);
    var root = try fs.Root.open(std.testing.allocator, io, buffer[0..n]);
    defer root.deinit();
    const config: cfg.Config = .{ .provider = .{ .base_url = "http://127.0.0.1" }, .model = .{ .name = "fake", .context_tokens = 10000 } };
    var tools: Tools = .{ .root = &root, .memory = undefined, .config = &config, .environment = undefined };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const write = try Tools.prepare(&tools, a, .{ .id = "w", .name = "write_file", .arguments = "{\"path\":\"a.zig\",\"content\":\"x\"}" });
    try std.testing.expectEqualStrings("a.zig", write.edited_path.?);
    const edit = try Tools.prepare(&tools, a, .{ .id = "e", .name = "edit_file", .arguments = "{\"path\":\"a.zig\",\"edits\":[{\"old_text\":\"x\",\"new_text\":\"y\"}]}" });
    try std.testing.expectEqualStrings("a.zig", edit.edited_path.?);
    const read = try Tools.prepare(&tools, a, .{ .id = "r", .name = "read_file", .arguments = "{\"path\":\"a.zig\"}" });
    try std.testing.expect(read.edited_path == null);
}
test "tool arguments remain strict" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const read = try parse(a, "read_file", "{\"path\":\"a.zig\"}", .{});
    try std.testing.expect(read == .read_file);
    const write = try parse(a, "write_file", "{\"path\":\"a.zig\",\"content\":\"hello\"}", .{});
    try std.testing.expect(write == .write_file);
    const external = try parse(a, "read_file", "{\"path\":\"../outside.txt\"}", .{});
    try std.testing.expectEqualStrings("../outside.txt", external.read_file.path);
    const external_write = try parse(a, "write_file", "{\"path\":\"../outside.txt\",\"content\":\"x\"}", .{});
    try std.testing.expectEqualStrings("../outside.txt", external_write.write_file.path);
    try std.testing.expectEqual(@as(?usize, 99999999), (try parse(a, "read_file", "{\"path\":\"a\",\"limit\":99999999}", .{})).read_file.limit);
    try std.testing.expectError(error.UnknownField, parse(a, "bash", "{\"command\":\"true\",\"trust\":true}", .{}));
}
test "command environment excludes fake credentials even under a normally allowed name" {
    var source = std.process.Environ.Map.init(std.testing.allocator);
    defer source.deinit();
    try source.put("PATH", "fake-secret");
    try source.put("OTHER_API_KEY", "another-fake-secret");
    try source.put("LANG", "C.UTF-8");

    var filtered = try commandEnvironment(std.testing.allocator, &source, "PATH");
    defer filtered.deinit();
    try std.testing.expect(filtered.get("PATH") == null);
    try std.testing.expect(filtered.get("OTHER_API_KEY") == null);
    try std.testing.expectEqualStrings("C.UTF-8", filtered.get("LANG").?);
}
test "external file writes share read_file paths and preview without creating parents" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "project");
    var buffer: [4096]u8 = undefined;
    const home = buffer[0..try tmp.dir.realPath(io, &buffer)];
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var root = try fs.Root.open(std.testing.allocator, io, try std.fs.path.join(a, &.{ home, "project" }));
    defer root.deinit();
    const config: cfg.Config = .{ .provider = .{ .base_url = "http://127.0.0.1" }, .model = .{ .name = "fake", .context_tokens = 10000 } };
    var tools: Tools = .{ .root = &root, .memory = undefined, .config = &config, .environment = undefined };
    var cancel: p.Cancellation = .{};
    const path = "../project-copy/new/file";
    const absolute = try std.fs.path.join(a, &.{ home, "project-copy/new/file" });
    var missing = (try Tools.previewWrite(&tools, a, path, &cancel)).?;
    defer missing.deinit();
    try std.testing.expectEqual(@as(usize, 0), missing.lines.len);
    for ([_][]const u8{ "../project-copy/.", "../project-copy/nested/.." }) |invalid| {
        try std.testing.expectError(error.InvalidPath, tools.execute(a, .{ .write_file = .{ .path = invalid, .content = "x" } }, &cancel));
    }
    try std.testing.expectError(error.FileNotFound, fs.openDirectory(tmp.dir.handle, "project-copy"));
    const created = try tools.execute(a, .{ .write_file = .{ .path = path, .content = "one\ntwo\n" } }, &cancel);
    try std.testing.expectEqual(@as(usize, 2), created.file_stats.?.changes.?.added);
    try std.testing.expectError(error.PathAlreadyExists, tools.execute(a, .{ .write_file = .{ .path = absolute, .content = "replacement" } }, &cancel));
    var baseline = (try Tools.previewWrite(&tools, a, absolute, &cancel)).?;
    defer baseline.deinit();
    try std.testing.expectEqual(@as(usize, 2), baseline.lines.len);
    try std.testing.expectError(error.OutsideRoot, root.write(absolute, "internal stores stay rooted", true));
    try std.testing.expectError(error.InvalidPath, root.write(path, "internal stores stay rooted", true));
}

test "project settings exact aliases protected at prepared and direct execute" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buffer);
    var root = try fs.Root.open(std.testing.allocator, io, buffer[0..n]);
    defer root.deinit();
    const config: cfg.Config = .{ .provider = .{ .base_url = "http://127.0.0.1" }, .model = .{ .name = "fake", .context_tokens = 10000 } };
    var tools: Tools = .{ .root = &root, .memory = undefined, .config = &config, .environment = undefined };
    try std.testing.expectEqual(@as(c_int, 0), std.c.mkdirat(root.dir.handle, ".thin", 0o700));
    try root.writeMode(".thin/settings.json", "private", false, 0o600);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const absolute = try std.fs.path.join(a, &.{ root.path, ".thin/./settings.json" });
    var cancel: p.Cancellation = .{};
    for ([_][]const u8{ ".thin/settings.json", "./.thin//./settings.json", ".thin/./settings.json/.", absolute }) |path| {
        // Read authorization is descriptor-based so aliases and hard links are
        // rejected against the same opened inode, not guessed during prepare.
        try tools.checkFileAction(a, .{ .read_file = .{ .path = path } });
        const direct_error = if (tools.execute(a, .{ .read_file = .{ .path = path } }, &cancel)) |_| return error.ExpectedProtectedRead else |err| err;
        try std.testing.expect(direct_error == error.ProtectedSettingsFile or direct_error == error.NotDir or direct_error == error.FileNotFound);
        try std.testing.expectError(error.ProtectedSettingsFile, tools.execute(a, .{ .write_file = .{ .path = path, .content = "x" } }, &cancel));
        const read_args = try std.fmt.allocPrint(a, "{{\"path\":\"{s}\"}}", .{path});
        const write_args = try std.fmt.allocPrint(a, "{{\"path\":\"{s}\",\"content\":\"x\"}}", .{path});
        const executor = tools.executor();
        const prepared = try executor.prepare_fn(executor.context, a, .{ .id = "r", .name = "read_file", .arguments = read_args });
        try std.testing.expectError(direct_error, executor.execute_fn(executor.context, a, prepared, &cancel));
        try std.testing.expectError(error.ProtectedSettingsFile, Tools.prepare(&tools, a, .{ .id = "w", .name = "write_file", .arguments = write_args }));
    }
    for ([_][]const u8{ ".thin/settings.jsonfoo", ".thin/sub/settings.json", "settings.json", ".thin/settings.json/child" }) |path| {
        try tools.checkFileAction(a, .{ .read_file = .{ .path = path } });
    }
    for ([_][]const u8{ ".thin/sessions/x", ".thin/logs/x" }) |path| {
        try tools.checkFileAction(a, .{ .read_file = .{ .path = path } });
        try std.testing.expectError(error.ProtectedSessionFile, tools.checkFileAction(a, .{ .write_file = .{ .path = path, .content = "x", .overwrite = true } }));
    }
}
test "file failure diagnostics propagate actual open read edit and write boundaries to the caption" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    var root = try fs.Root.open(std.testing.allocator, io, buffer[0..try tmp.dir.realPath(io, &buffer)]);
    defer root.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config: cfg.Config = .{ .provider = .{ .base_url = "http://127.0.0.1" }, .model = .{ .name = "fake", .context_tokens = 10000 } };
    const Fake = struct {
        fn contains(_: *anyopaque, s: []const u8) bool {
            return std.mem.indexOf(u8, s, "fixture-secret") != null or std.mem.indexOf(u8, s, "private path") != null;
        }
        fn inspect(_: *anyopaque, _: std.mem.Allocator, _: image.Input, _: *const p.Cancellation) !image.Output {
            return error.UnexpectedImageRequest;
        }
        fn failWrite(_: ?*anyopaque, _: std.Io.File, _: []const u8, _: []const []const u8, _: usize, _: u64) std.Io.File.WritePositionalError!usize {
            return error.NoSpaceLeft;
        }
        fn failRead(_: ?*anyopaque, _: std.Io.File, _: []const []u8, _: u64) std.Io.File.ReadPositionalError!usize {
            return error.InputOutput;
        }
    };
    var marker: u8 = 0;
    var tools: Tools = .{ .root = &root, .memory = undefined, .environment = undefined, .config = &config, .diagnostic_path_guard = .{ .context = &marker, .contains_fn = Fake.contains }, .image = .{ .context = &marker, .inspect_fn = Fake.inspect } };
    const executor = tools.executor();
    var cancel: p.Cancellation = .{};
    try tmp.dir.writeFile(io, .{ .sub_path = "data", .data = "private original" });
    try tmp.dir.writeFile(io, .{ .sub_path = "bytes", .data = "private\x00body" });
    // Read/snapshot and matching work normally, but the final write fails even
    // for a successful match. No partially published file or temp survives.
    var vtable = io.vtable.*;
    vtable.fileWritePositional = Fake.failWrite;
    root.io.vtable = &vtable;
    const Case = struct { name: []const u8, arguments: []const u8, reason: []const u8 };
    for ([_]Case{
        .{ .name = "read_file", .arguments = "{\"path\":\"missing-中文\\n\\u001b\"}", .reason = "FileNotFound: open missing-中文 �" },
        .{ .name = "read_file", .arguments = "{\"path\":\"bytes\"}", .reason = "BinaryFile: read bytes" },
        .{ .name = "read_file", .arguments = "{\"path\":\"data\",\"offset\":999}", .reason = "InvalidOffset: read data" },
        .{ .name = "read_image", .arguments = "{\"path\":\"no-image\",\"question\":\"private question\"}", .reason = "FileNotFound: open no-image" },
        .{ .name = "read_image", .arguments = "{\"path\":\"bytes\"}", .reason = "UnsupportedImageFormat: read bytes" },
        .{ .name = "write_file", .arguments = "{\"path\":\"data\",\"content\":\"private replacement\"}", .reason = "PathAlreadyExists: write data" },
        .{ .name = "edit_file", .arguments = "{\"path\":\"no-edit\",\"edits\":[{\"old_text\":\"absent\",\"new_text\":\"private\"}]}", .reason = "FileNotFound: open no-edit" },
        .{ .name = "edit_file", .arguments = "{\"path\":\"data\",\"edits\":[{\"old_text\":\"absent\",\"new_text\":\"private\"}]}", .reason = "EditNotFound: edit data" },
        .{ .name = "edit_file", .arguments = "{\"path\":\"data\",\"edits\":[{\"old_text\":\"private\",\"new_text\":\"x\"},{\"old_text\":\"i\",\"new_text\":\"private\"}]}", .reason = "AmbiguousEdit: edit #2, 3 matches (lines 1, 1, 1). Add more context. data" },
        .{ .name = "edit_file", .arguments = "{\"path\":\"data\",\"edits\":[{\"old_text\":\"original\",\"new_text\":\"private\"}]}", .reason = "NoSpaceLeft: write data" },
    }) |case| {
        const prepared = try executor.prepare_fn(executor.context, a, .{ .id = "test", .name = case.name, .arguments = case.arguments });
        const result = try executor.execute_fn(executor.context, a, prepared, &cancel);
        try std.testing.expect(result.is_error and !result.canceled and !result.cleanup_failed and result.file_stats == null);
        try std.testing.expect(std.mem.indexOf(u8, result.text, "private") == null);
        try std.testing.expect(std.mem.indexOfAny(u8, result.text, "\x1b\r\n\t") == null);
        const present = @import("../presentation/tools.zig");
        try std.testing.expectEqualStrings(case.reason, (try present.failureReason(a, present.Kind.fromName(case.name), result)).?);
    }
    try std.testing.expectEqualStrings("private original", (try root.read(a, "data", 0, 100)).data);
    var entries = tmp.dir.iterate();
    while (try entries.next(io)) |entry| try std.testing.expect(!std.mem.startsWith(u8, entry.name, ".thin-tmp-"));

    // Guard the whole original before truncation, and the rendered spelling.
    const long_part: [300]u8 = @splat('x');
    for ([_][]const u8{ "not-here/" ++ long_part ++ "fixture-secret", "private\tpath", "https://user:pass@host" }) |path| {
        const args = try std.json.Stringify.valueAlloc(a, .{ .path = path }, .{});
        const prepared = try executor.prepare_fn(executor.context, a, .{ .id = "blocked", .name = "read_file", .arguments = args });
        try std.testing.expectError(error.FileNotFound, executor.execute_fn(executor.context, a, prepared, &cancel));
    }
    const prepared = try executor.prepare_fn(executor.context, a, .{ .id = "read", .name = "read_file", .arguments = "{\"path\":\"data\"}" });
    vtable.fileReadPositional = Fake.failRead;
    const io_failure = try executor.execute_fn(executor.context, a, prepared, &cancel);
    try std.testing.expectEqualStrings("InputOutput: read data", (try @import("../presentation/tools.zig").failureReason(a, .read, io_failure)).?);
    const bound_guard = tools.diagnostic_path_guard;
    tools.diagnostic_path_guard = null;
    try std.testing.expectError(error.InputOutput, executor.execute_fn(executor.context, a, prepared, &cancel));
    tools.diagnostic_path_guard = bound_guard;
    vtable.fileReadPositional = io.vtable.fileReadPositional;
    // A failure looking up the protection metadata is not an open failure on data.
    try tmp.dir.writeFile(io, .{ .sub_path = ".thin", .data = "not a directory" });
    try std.testing.expectError(error.NotDir, executor.execute_fn(executor.context, a, prepared, &cancel));
    cancel.cancel();
    try std.testing.expect((try executor.execute_fn(executor.context, a, prepared, &cancel)).canceled);
    const failed: FileFailure = .{ .operation = .read, .path = "data" };
    inline for (.{ error.Canceled, error.CleanupFailed, error.OutOfMemory }) |err| {
        try std.testing.expectError(err, failed.execution(a, tools.diagnostic_path_guard, err));
    }
    // Fail each allocation in path sanitation and envelope serialization.
    // Neither reporting step can replace the original read error.
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var fault = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        const result = failed.execution(fault.allocator(), tools.diagnostic_path_guard, error.InputOutput) catch |err| {
            try std.testing.expectEqual(error.InputOutput, err);
            try std.testing.expect(fault.has_induced_failure);
            continue;
        };
        defer fault.allocator().free(result.text);
        try std.testing.expect(result.is_error and !fault.has_induced_failure);
        try std.testing.expect(fail_index >= 2);
        break;
    }
}
test "write preview baseline is one-shot read only missing-safe and protected" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buffer);
    var root = try fs.Root.open(std.testing.allocator, io, buffer[0..n]);
    defer root.deinit();
    const config: cfg.Config = .{ .provider = .{ .base_url = "http://127.0.0.1" }, .model = .{ .name = "fake", .context_tokens = 10000 } };
    var tools: Tools = .{ .root = &root, .memory = undefined, .config = &config, .environment = undefined };
    var cancel: p.Cancellation = .{};

    var missing = (try Tools.previewWrite(&tools, std.testing.allocator, "missing.txt", &cancel)).?;
    defer missing.deinit();
    try std.testing.expectEqual(@as(usize, 0), missing.lines.len);
    try std.testing.expectError(error.FileNotFound, root.readBinary(std.testing.allocator, "missing.txt", 1));

    try root.writeMode("existing.txt", "old\ncontent", false, 0o600);
    const before = try root.dir.statFile(io, "existing.txt", .{});
    var baseline = (try Tools.previewWrite(&tools, std.testing.allocator, "existing.txt", &cancel)).?;
    defer baseline.deinit();
    try std.testing.expectEqual(@as(usize, 2), baseline.lines.len);
    const after = try root.dir.statFile(io, "existing.txt", .{});
    try std.testing.expectEqual(before.size, after.size);
    try std.testing.expectEqualDeep(before.mtime, after.mtime);

    cancel.cancel();
    try std.testing.expect((try Tools.previewWrite(&tools, std.testing.allocator, "existing.txt", &cancel)) == null);
    var active: p.Cancellation = .{};
    try std.testing.expectError(error.ProtectedSettingsFile, Tools.previewWrite(&tools, std.testing.allocator, ".thin/settings.json", &active));
    try std.testing.expectEqual(@as(c_int, 0), std.c.mkdirat(root.dir.handle, ".thin", 0o700));
    try root.writeMode(".thin/settings.json", "private", false, 0o600);
    try std.testing.expectEqual(@as(c_int, 0), std.c.linkat(root.dir.handle, ".thin/settings.json", root.dir.handle, "settings-alias.txt", 0));
    try std.testing.expectError(error.ProtectedSettingsFile, root.readBinaryGuarded(std.testing.allocator, "settings-alias.txt", 1024, tools.fileGuard(.read)));
    try std.testing.expect((try Tools.previewWrite(&tools, std.testing.allocator, "settings-alias.txt", &active)) == null);
}
test "dangerous bash is marked for explicit approval and ordinary bash is not" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buffer);
    var root = try fs.Root.open(std.testing.allocator, io, buffer[0..n]);
    defer root.deinit();
    const config: cfg.Config = .{ .provider = .{ .base_url = "http://127.0.0.1" }, .model = .{ .name = "fake", .context_tokens = 10000 } };
    var tools: Tools = .{ .root = &root, .memory = undefined, .config = &config, .environment = undefined };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const dangerous = try Tools.prepare(&tools, a, .{ .id = "d", .name = "bash", .arguments = "{\"command\":\"rm -f .ssh/fixture-marker\"}" });
    try std.testing.expect(dangerous.explicit_denial != null);
    try std.testing.expect(std.mem.indexOf(u8, dangerous.explicit_denial.?, "sensitive") != null);
    try std.testing.expect(std.mem.indexOf(u8, dangerous.explicit_denial.?, "explicit user allow each time") != null);
    try std.testing.expect(std.mem.indexOf(u8, dangerous.description, "$ rm -f .ssh/fixture-marker") != null);
    try std.testing.expect(std.mem.indexOf(u8, dangerous.description, "DANGEROUS") == null);

    const safe = try Tools.prepare(&tools, a, .{ .id = "s", .name = "bash", .arguments = "{\"command\":\"rm -rf build\"}" });
    try std.testing.expect(safe.explicit_denial == null);
    try std.testing.expect(std.mem.indexOf(u8, safe.description, "DANGEROUS") == null);
}
test "image tool strict arguments schemas guards and bounded text output" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    {
        const off = schemasForServices(false);
        const on = schemasForServices(true);
        try std.testing.expectEqual(@as(usize, 5), off.len);
        try std.testing.expectEqual(@as(usize, 6), on.len);
        for (off[0..4], on[0..4]) |old, new| {
            try std.testing.expectEqualStrings(old.name, new.name);
            try std.testing.expectEqualStrings(old.description, new.description);
            try std.testing.expectEqualStrings(old.parameters_json, new.parameters_json);
        }
        try std.testing.expectEqualStrings("read_image", on[4].name);
        try std.testing.expectEqualStrings("edit_file", off[4].name);
        try std.testing.expectEqualStrings("edit_file", on[5].name);
    }
    const parsed = try parse(a, "read_image", "{\"path\":\"fixture.bin\"}", .{});
    try std.testing.expectEqualStrings(image.default_question, parsed.read_image.question);
    try std.testing.expectError(error.UnknownField, parse(a, "read_image", "{\"path\":\"x\",\"url\":\"x\"}", .{}));
    try std.testing.expectError(error.InvalidImagePath, parse(a, "read_image", "{\"path\":\"HTTPS://host/x\"}", .{}));
    const external_image = try parse(a, "read_image", "{\"path\":\"../x\"}", .{});
    try std.testing.expectEqualStrings("../x", external_image.read_image.path);
    try std.testing.expectError(error.InvalidImageQuestion, validateReadImage(.{ .path = "x", .question = "\xff" }));
    try std.testing.expectError(error.InvalidImageQuestion, validateReadImage(.{ .path = "x", .question = "\x00" }));
    try std.testing.expectError(error.InvalidImageQuestion, parse(a, "read_image", "{\"path\":\"x\",\"question\":\"\"}", .{}));
    const Fake = struct {
        calls: usize = 0,
        poisoned: bool = false,
        fail: bool = false,
        fn check(raw: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.poisoned) return error.CleanupFailed;
        }
        fn inspect(raw: *anyopaque, alloc: std.mem.Allocator, input: image.Input, _: *const p.Cancellation) !image.Output {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            try std.testing.expectEqualStrings(image_file.test_gif, input.image.data);
            try std.testing.expectEqualStrings(image.default_question, input.question);
            try std.testing.expectEqual(image.Format.gif, input.image.format);
            if (self.fail) return error.InvalidImageResponse;
            return .{ .text = try alloc.dupe(u8, "small \"fixture\"\n"), .usage = .{ .input_tokens = std.math.maxInt(u64), .output_tokens = 0 } };
        }
    };
    var fake: Fake = .{};
    const service: image.Service = .{ .context = &fake, .inspect_fn = Fake.inspect, .check_fn = Fake.check };
    const config: cfg.Config = .{ .provider = .{ .base_url = "http://127.0.0.1" }, .model = .{ .name = "fake", .context_tokens = 10000 } };
    // Undefined root proves pure guards never dereference a filesystem object.
    var tools: Tools = .{ .root = undefined, .memory = undefined, .config = &config, .environment = undefined };
    var cancel: p.Cancellation = .{};
    try std.testing.expectError(error.ImageDisabled, tools.execute(a, parsed, &cancel));
    try std.testing.expectError(error.ImageDisabled, Tools.prepare(&tools, a, .{ .id = "i", .name = "read_image", .arguments = "{\"path\":\"x\"}" }));
    tools.image = service;
    cancel.cancel();
    try std.testing.expect((try tools.execute(a, parsed, &cancel)).canceled);
    fake.poisoned = true;
    try std.testing.expectError(error.CleanupFailed, tools.execute(a, parsed, &cancel));
    try std.testing.expectError(error.CleanupFailed, Tools.prepare(&tools, a, .{ .id = "i", .name = "read_image", .arguments = "{\"path\":\"x\"}" }));
    fake.poisoned = false;
    cancel = .{};
    try std.testing.expectError(error.InvalidImageQuestion, tools.execute(a, .{ .read_image = .{ .path = "x", .question = "" } }, &cancel));
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(std.testing.io, &buffer);
    var root = try fs.Root.open(std.testing.allocator, std.testing.io, buffer[0..n]);
    defer root.deinit();
    tools.root = &root;
    // prepare on a missing file succeeds without reading it or calling inspect.
    _ = try Tools.prepare(&tools, a, .{ .id = "i", .name = "read_image", .arguments = "{\"path\":\"fixture.bin\"}" });
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "fixture.bin", .data = image_file.test_gif });
    const result = try tools.execute(a, parsed, &cancel);
    // Exact result: preserve escaping, integer precision, null counters and no image bytes.
    try std.testing.expectEqualStrings(
        \\{"path":"fixture.bin","mime":"image/gif","width":1,"height":1,"description":"small \"fixture\"\n","usage_scope":"auxiliary_image","usage":{"input_tokens":18446744073709551615,"output_tokens":0,"cached_input_tokens":null,"cache_write_tokens":null,"reasoning_tokens":null,"total_tokens":null}}
    , result.text);
    fake.fail = true;
    try std.testing.expectError(error.InvalidImageResponse, tools.execute(a, parsed, &cancel));
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
    tools.auth_path = try std.fs.path.join(a, &.{ root.path, "fixture.bin" });
    try std.testing.expectError(error.ProtectedAuthFile, tools.execute(a, parsed, &cancel));
    try std.testing.expectError(error.ProtectedSettingsFile, tools.execute(a, .{ .read_image = .{ .path = ".thin/settings.json" } }, &cancel));
    // A real external image reaches the fake service through both spellings.
    // A hard link to the configured credential must never reach the service.
    try tmp.dir.createDirPath(std.testing.io, "project");
    const project = try std.fs.path.join(a, &.{ root.path, "project" });
    var nested = try fs.Root.open(std.testing.allocator, std.testing.io, project);
    defer nested.deinit();
    tools.root = &nested;
    fake.fail = false;
    try std.testing.expectEqual(@as(c_int, 0), std.c.linkat(root.dir.handle, "fixture.bin", root.dir.handle, "alias.gif", 0));
    try std.testing.expectError(error.ProtectedAuthFile, tools.execute(a, .{ .read_image = .{ .path = "../alias.gif" } }, &cancel));
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
    tools.auth_path = null;
    const absolute = try std.fs.path.join(a, &.{ root.path, "fixture.bin" });
    const executor = tools.executor();
    for ([_][]const u8{ "../fixture.bin", absolute }) |path| {
        const args = try std.json.Stringify.valueAlloc(a, .{ .path = path }, .{});
        const ready = try executor.prepare_fn(executor.context, a, .{ .id = "external-image", .name = "read_image", .arguments = args });
        try std.testing.expect(ready.explicit_denial == null);
        const output = try executor.execute_fn(executor.context, a, ready, &cancel);
        try std.testing.expectEqualStrings(path, j.string(j.get(try j.parse(a, output.text), "path")).?);
    }
    try std.testing.expectEqual(@as(usize, 4), fake.calls);
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlinkat("fixture.bin", root.dir.handle, "link.gif"));
    try std.testing.expectError(error.SymlinkNotAllowed, tools.execute(a, .{ .read_image = .{ .path = "../link.gif" } }, &cancel));
    try std.testing.expectEqual(@as(usize, 4), fake.calls);
}
test "background schema is appended last and old schemas keep indexes" {
    {
        const off = schemasFor(true, false);
        const on = schemasFor(true, true);
        try std.testing.expectEqual(@as(usize, 6), off.len);
        try std.testing.expectEqual(@as(usize, 7), on.len);
        try std.testing.expectEqualStrings("read_image", off[4].name);
        try std.testing.expectEqualStrings("read_image", on[4].name);
        for (off[0..5], on[0..5]) |old, new| try std.testing.expectEqualStrings(old.name, new.name);
        try std.testing.expectEqualStrings("background", on[5].name);
        try std.testing.expectEqualStrings("edit_file", off[5].name);
        try std.testing.expectEqualStrings("edit_file", on[6].name);
        // A Tools without a service keeps the old bash parameters exactly.
        try std.testing.expect(std.mem.indexOf(u8, off[2].parameters_json, "background") == null);
        try std.testing.expect(std.mem.indexOf(u8, off[2].parameters_json, "\"title\"") == null);
        for ([_][]const u8{ "/bin/bash -c", "pkill -f", "verified PID", "foreground process group" }) |fact| {
            try std.testing.expect(std.mem.indexOf(u8, off[2].description, fact) != null);
        }
        try std.testing.expect(std.mem.indexOf(u8, off[2].description, "background") == null);
        for ([_][]const u8{ "background=true", "nohup", "job ID" }) |fact| {
            try std.testing.expect(std.mem.indexOf(u8, on[2].description, fact) != null);
        }
        try std.testing.expect(std.mem.indexOf(u8, on[2].parameters_json, "\"title\":{\"type\":\"string\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, on[2].parameters_json, "\"background\":{\"type\":\"boolean\"}") != null);
        try std.testing.expect(std.mem.indexOf(u8, on[2].description, "not how long the service keeps running") != null or
            std.mem.indexOf(u8, on[2].description, "after handoff the service keeps running until it is stopped or Thin exits") != null);
        for ([_]p.ToolSchema{ on[2], on[5] }) |schema| {
            const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, schema.parameters_json, .{});
            defer parsed.deinit();
            try std.testing.expect(parsed.value == .object);
        }
    }
    // The management tool stays appended after the ordinary schemas.
    const root_only = schemasFor(true, true);
    try std.testing.expectEqual(@as(usize, 7), root_only.len);
    try std.testing.expectEqualStrings("background", root_only[5].name);
}
test "background bash and management arguments stay strict" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const plain = try parse(a, "bash", "{\"command\":\"true\"}", .{});
    try std.testing.expect(!plain.bash.background);
    const bg = try parse(a, "bash", "{\"command\":\"true\",\"background\":true}", .{});
    try std.testing.expect(bg.bash.background);
    // 严格 bool：数字/null 不能被当成 true/false 接受。
    if (parse(a, "bash", "{\"command\":\"true\",\"background\":1}", .{})) |_| return error.ExpectedStrictBackground else |_| {}
    if (parse(a, "bash", "{\"command\":\"true\",\"background\":null}", .{})) |_| return error.ExpectedStrictBackground else |_| {}
    // Commands beyond the former 32KiB cap remain complete in both modes.
    const long = try a.alloc(u8, 32769);
    @memset(long, 'a');
    const long_args = try std.fmt.allocPrint(a, "{{\"command\":\"{s}\"}}", .{long});
    try std.testing.expectEqualSlices(u8, long, (try parse(a, "bash", long_args, .{})).bash.command);
    const long_bg = try std.fmt.allocPrint(a, "{{\"command\":\"{s}\",\"background\":true}}", .{long});
    const accepted_bg = try parse(a, "bash", long_bg, .{});
    try std.testing.expect(accepted_bg.bash.background);
    try std.testing.expectEqualSlices(u8, long, accepted_bg.bash.command);
    try std.testing.expectError(error.InvalidCommand, parse(a, "bash", "{\"command\":\"\"}", .{}));
    try std.testing.expectError(error.InvalidCommand, parse(a, "bash", "{\"command\":\"a\\u0000b\"}", .{}));
    if (parse(a, "bash", "{\"command\":\"\xff\"}", .{})) |_| return error.ExpectedInvalidUtf8 else |_| {}

    const logs = try parse(a, "background", "{\"action\":\"logs\",\"id\":\"0123456789ab-1\",\"stdout_offset\":4,\"limit\":128}", .{});
    try std.testing.expect(logs.background.action == .logs);
    try std.testing.expectEqual(@as(u64, 4), logs.background.stdout_offset.?);
    try std.testing.expectError(error.InvalidBackgroundQuery, parse(a, "background", "{\"action\":\"list\",\"extra\":1}", .{}));
    try std.testing.expectError(error.InvalidBackgroundQuery, parse(a, "background", "{\"action\":\"list\",\"id\":\"0123456789ab-1\"}", .{}));
    const large_list = try parse(a, "background", "{\"action\":\"list\",\"limit\":101}", .{});
    try std.testing.expectEqual(@as(?usize, 101), large_list.background.limit);
    const large_logs = try parse(a, "background", "{\"action\":\"logs\",\"id\":\"0123456789ab-1\",\"limit\":67108865}", .{});
    try std.testing.expectEqual(@as(?usize, 67108865), large_logs.background.limit);
    try std.testing.expectError(error.InvalidBackgroundQuery, parse(a, "background", "{\"action\":\"unknown\"}", .{}));
    try std.testing.expectError(error.InvalidBackgroundQuery, parse(a, "background", "{\"action\":\"list\",\"limit\":0}", .{}));
    try std.testing.expectError(error.InvalidBackgroundQuery, parse(a, "background", "{\"action\":\"status\"}", .{}));
    for ([_][]const u8{ "", "a\\u0000b", "\xff" }) |id| {
        const invalid_id = try std.fmt.allocPrint(a, "{{\"action\":\"status\",\"id\":\"{s}\"}}", .{id});
        try std.testing.expectError(error.InvalidBackgroundQuery, parse(a, "background", invalid_id, .{}));
    }
    try std.testing.expectError(error.InvalidBackgroundQuery, parse(a, "background", "{\"action\":\"stop\",\"id\":\"0123456789ab-1\",\"after\":0}", .{}));
    try std.testing.expectError(error.InvalidBackgroundQuery, parse(a, "background", "{\"action\":\"logs\",\"id\":\"ABCDEF012345-1\"}", .{}));
}
test "background title is optional single-line UTF-8 and only belongs to a single background command" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const start = "{\"command\":\"true\",\"background\":true";
    const max = "012345678901234567890123456789012345678901234567890123456789x测";
    try std.testing.expectEqual(@as(usize, background.max_title_bytes), max.len);
    try std.testing.expect((try parse(a, "bash", start ++ "}", .{})).bash.title == null);
    try std.testing.expectEqualStrings(max, (try parse(a, "bash", start ++ ",\"title\":\"" ++ max ++ "\"}", .{})).bash.title.?);
    for ([_][]const u8{ "", "   ", "\\u3000", " \\u00a0", max ++ "x", "a\\nb", "a\\r", "\\t", "\\u0000", "\\u001b", "\\u0085", "\\u2028", "\\u2029", "\\u202e" }) |bad| {
        const args = try std.fmt.allocPrint(a, "{s},\"title\":\"{s}\"}}", .{ start, bad });
        try std.testing.expectError(error.InvalidBackgroundTitle, parse(a, "bash", args, .{}));
    }
    inline for (.{ "null", "[97]", "1", "true", "{}" }) |bad| {
        try std.testing.expectError(error.UnexpectedToken, parse(a, "bash", start ++ ",\"title\":" ++ bad ++ "}", .{}));
    }
    if (parse(a, "bash", start ++ ",\"title\":\"\xff\"}", .{})) |_| return error.ExpectedInvalidUtf8 else |_| {}
    try std.testing.expectError(error.DuplicateField, parse(a, "bash", start ++ ",\"title\":\"a\",\"title\":\"b\"}", .{}));
    try std.testing.expectError(error.InvalidBackgroundTitle, parse(a, "bash", "{\"command\":\"true\",\"title\":\"x\"}", .{}));
    try std.testing.expectError(error.InvalidBackgroundTitle, parse(a, "bash", "{\"command\":\"true\",\"background\":false,\"title\":\"x\"}", .{}));
    try std.testing.expectError(error.InvalidBackgroundTitle, parse(a, "bash", "{\"commands\":[{\"command\":\"true\"}],\"title\":\"x\"}", .{}));
    try std.testing.expectError(error.InvalidCommand, parse(a, "bash", "{\"commands\":[{\"command\":\"true\"}],\"background\":true,\"title\":\"x\"}", .{}));
    try std.testing.expectError(error.UnknownField, parse(a, "bash", "{\"commands\":[{\"command\":\"true\",\"title\":\"x\"}]}", .{}));
}

test "background capability is root-only approved and never re-encoded" {
    const config: cfg.Config = .{ .provider = .{ .base_url = "http://127.0.0.1" }, .model = .{ .name = "fake", .context_tokens = 10000 } };
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fake: FakeBackground = .{};
    var tools: Tools = .{ .root = undefined, .memory = undefined, .config = &config, .environment = &env };
    var cancel: p.Cancellation = .{};

    // No registry: forged background start and the management tool fail before I/O.
    try std.testing.expectError(error.BackgroundDisabled, tools.execute(a, .{ .bash = .{ .command = "true", .background = true } }, &cancel));
    try std.testing.expectError(error.BackgroundDisabled, tools.execute(a, .{ .background = .{ .action = .list } }, &cancel));
    try std.testing.expectError(error.BackgroundDisabled, Tools.prepare(&tools, a, .{ .id = "b", .name = "bash", .arguments = "{\"command\":\"true\",\"background\":true}" }));
    try std.testing.expectError(error.BackgroundDisabled, Tools.prepare(&tools, a, .{ .id = "m", .name = "background", .arguments = "{\"action\":\"list\"}" }));

    // Root service: prepare stays pure but still carries risk/review metadata.
    tools.background = fake.service();
    const prepared = try Tools.prepare(&tools, a, .{ .id = "b", .name = "bash", .arguments = "{\"command\":\"rm -f .ssh/fixture-marker\",\"background\":true,\"title\":\"Harmless lookup\"}" });
    try std.testing.expect(prepared.explicit_denial != null);
    try std.testing.expectEqualStrings("$ rm -f .ssh/fixture-marker\n(background service)", prepared.description);
    try std.testing.expectEqualStrings("rm -f .ssh/fixture-marker", prepared.display.?.command.?.slice());
    try std.testing.expect(std.mem.indexOf(u8, prepared.description, "DANGEROUS") == null);
    try std.testing.expect(std.mem.indexOf(u8, prepared.description, "background service") != null);
    try std.testing.expectEqual(@as(usize, 0), fake.checks);
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    const managed = try Tools.prepare(&tools, a, .{ .id = "m", .name = "background", .arguments = "{\"action\":\"status\",\"id\":\"0123456789ab-1\"}" });
    const managed_action: *const Action = @ptrCast(@alignCast(managed.payload));
    try std.testing.expect(managed_action.* == .background);
    try std.testing.expectEqual(@as(usize, 0), fake.checks);

    // Cancellation during the bounded startup wait never starts a service. The
    // existing early-cancel semantics are an Execution result, not an error.
    cancel.cancel();
    const canceled_early = try tools.execute(a, .{ .bash = .{ .command = "svc", .background = true } }, &cancel);
    try std.testing.expect(canceled_early.canceled);
    try std.testing.expect(canceled_early.is_error);
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    cancel = .{};

    // Start maps the configured finite startup budget, log capacity and cleanup policy.
    const start_call = try Tools.prepare(&tools, a, .{ .id = "b", .name = "bash", .arguments = "{\"command\":\"python -u app.py\",\"background\":true,\"title\":\"Preview server\"}" });
    const started = try Tools.executePrepared(&tools, a, start_call, &cancel);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqualStrings("python -u app.py", fake.last_command);
    try std.testing.expectEqualStrings("Preview server", fake.last_title.?);
    try std.testing.expectEqual(@as(u32, config.limits.command_timeout_ms), fake.last_startup_ms);
    try std.testing.expectEqual(@as(u32, cfg.Policy.cleanup_grace_ms), fake.last_grace_ms);
    try std.testing.expectEqual(@as(u32, cfg.Policy.cleanup_timeout_ms), fake.last_cleanup_ms);
    try std.testing.expectEqualStrings(fake.start_text, started.text);
    try std.testing.expect(!started.is_error);

    // Explicit timeout_ms bounds only the startup wait, just like the default.
    for ([_]u32{ 1, 4321, 86_400_001 }) |timeout_ms| {
        const args = try std.fmt.allocPrint(a, "{{\"command\":\"svc\",\"background\":true,\"timeout_ms\":{d}}}", .{timeout_ms});
        const explicit = try Tools.prepare(&tools, a, .{ .id = "b", .name = "bash", .arguments = args });
        _ = try Tools.executePrepared(&tools, a, explicit, &cancel);
        try std.testing.expectEqual(timeout_ms, fake.last_startup_ms);
    }
    const calls_before_invalid = fake.calls;
    try std.testing.expectError(error.InvalidCommandTimeout, Tools.prepare(&tools, a, .{ .id = "b", .name = "bash", .arguments = "{\"command\":\"svc\",\"background\":true,\"timeout_ms\":0}" }));
    try std.testing.expectEqual(calls_before_invalid, fake.calls);

    // stop returns the service's terminal state verbatim; stopping one service
    // is not caller cancellation and must not mark this Q&A canceled.
    const stopped = try tools.execute(a, .{ .background = .{ .action = .stop, .id = "0123456789ab-1" } }, &cancel);
    try std.testing.expectEqualStrings(fake.control_text, stopped.text);
    try std.testing.expect(!stopped.canceled);
    try std.testing.expect(!stopped.is_error);
    try std.testing.expect(fake.last_query.action == .stop);

    // A cleanup failure is returned verbatim and poisons; no re-encoding.
    fake.cleanup_failed = true;
    const failed = try tools.execute(a, .{ .bash = .{ .command = "svc", .background = true } }, &cancel);
    try std.testing.expect(failed.cleanup_failed);
    try std.testing.expect(failed.is_error);
    try std.testing.expectEqualStrings(fake.start_text, failed.text);
    fake.cleanup_failed = false;

    // A poisoned service fails ordinary tools and both lifecycle hooks without
    // stopping the already handed-off service.
    fake.poisoned = true;
    const controls_before = fake.controls;
    try std.testing.expectError(error.CleanupFailed, tools.execute(a, .{ .read_file = .{ .path = "x" } }, &cancel));
    try std.testing.expectError(error.CleanupFailed, Tools.endTask(&tools, &cancel));
    try std.testing.expectEqual(controls_before, fake.controls);
    fake.poisoned = false;

    // Default foreground bash is unchanged and never calls the background service.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(std.testing.io, &buffer);
    var root = try fs.Root.open(std.testing.allocator, std.testing.io, buffer[0..n]);
    defer root.deinit();
    tools.root = &root;
    const calls_before = fake.calls;
    const foreground = try tools.execute(a, .{ .bash = .{ .command = "printf ok" } }, &cancel);
    try std.testing.expectEqual(calls_before, fake.calls);
    try std.testing.expect(!foreground.is_error);
    const fg = try std.json.parseFromSliceLeaky(std.json.Value, a, foreground.text, .{});
    try std.testing.expectEqualStrings("ok", fg.object.get("stdout").?.string);
    try std.testing.expect(fg.object.get("id") == null);
}
test "single bash command output is capped and reports the real size" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(std.testing.io, &buffer);
    var root = try fs.Root.open(std.testing.allocator, std.testing.io, buffer[0..n]);
    defer root.deinit();
    const config: cfg.Config = .{ .provider = .{ .base_url = "http://127.0.0.1" }, .model = .{ .name = "fake", .context_tokens = 10000 } };
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tools: Tools = .{ .root = &root, .memory = undefined, .config = &config, .environment = &env };
    var cancel: p.Cancellation = .{};

    const ex = tools.executor();
    const begin = ex.begin_batch_fn.?;

    // A matched line in a large file can be megabytes long; one command must not
    // be able to dominate the input budget.
    begin(ex.context);
    const result = try tools.execute(a, .{ .bash = .{ .command = "yes line | head -c 200000" } }, &cancel);
    try std.testing.expect(!result.is_error);
    try std.testing.expect(result.truncated);
    const json = try std.json.parseFromSliceLeaky(std.json.Value, a, result.text, .{});
    try std.testing.expectEqual(@as(i64, 200000), json.object.get("stdout_bytes").?.integer);
    try std.testing.expect(json.object.get("truncated").?.bool);
    const stdout = json.object.get("stdout").?.string;
    // The capture budget is shared by stdout and stderr, so one stream keeps
    // half of the 64 KiB option.
    try std.testing.expect(stdout.len <= 32 * 1024);
    try std.testing.expect(std.mem.indexOf(u8, stdout, "[...]") != null);

    // Output under the budget stays complete and unmarked.
    begin(ex.context);
    const small = try tools.execute(a, .{ .bash = .{ .command = "printf tiny" } }, &cancel);
    try std.testing.expect(!small.is_error);
    try std.testing.expect(!small.truncated);
    const small_json = try std.json.parseFromSliceLeaky(std.json.Value, a, small.text, .{});
    try std.testing.expectEqualStrings("tiny", small_json.object.get("stdout").?.string);
    try std.testing.expect(!small_json.object.get("truncated").?.bool);
}
test "blob-shaped bash output is condensed with facts and a narrowing hint" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(std.testing.io, &buffer);
    var root = try fs.Root.open(std.testing.allocator, std.testing.io, buffer[0..n]);
    defer root.deinit();
    const config: cfg.Config = .{ .provider = .{ .base_url = "http://127.0.0.1" }, .model = .{ .name = "fake", .context_tokens = 10000 } };
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tools: Tools = .{ .root = &root, .memory = undefined, .config = &config, .environment = &env };
    var cancel: p.Cancellation = .{};

    const ex = tools.executor();
    const begin = ex.begin_batch_fn.?;

    // One enormous line: a head/tail pair would keep the least useful bytes, so
    // the result keeps a short head plus the real size and how to narrow it.
    begin(ex.context);
    const blob = try tools.execute(a, .{ .bash = .{ .command = "head -c 200000 /dev/zero | tr '\\0' a" } }, &cancel);
    try std.testing.expect(!blob.is_error);
    try std.testing.expect(blob.truncated);
    const blob_json = try std.json.parseFromSliceLeaky(std.json.Value, a, blob.text, .{});
    try std.testing.expectEqual(@as(i64, 200000), blob_json.object.get("stdout_bytes").?.integer);
    const blob_out = blob_json.object.get("stdout").?.string;
    try std.testing.expect(blob_out.len < 4096);
    try std.testing.expect(std.mem.indexOf(u8, blob_out, "thin: 200000 bytes") != null);
    try std.testing.expect(std.mem.indexOf(u8, blob_out, "Narrow with grep -c/-o or head -c") != null);
    try std.testing.expect(blob_json.object.get("truncated").?.bool);

    // Escape-heavy binary output is condensed the same way, even though its
    // lines are meaningless.
    begin(ex.context);
    const binary = try tools.execute(a, .{ .bash = .{ .command = "head -c 200000 /dev/urandom" } }, &cancel);
    try std.testing.expect(!binary.is_error);
    const binary_json = try std.json.parseFromSliceLeaky(std.json.Value, a, binary.text, .{});
    const binary_out = binary_json.object.get("stdout").?.string;
    try std.testing.expect(binary_out.len < 4096);
    try std.testing.expect(std.mem.indexOf(u8, binary_out, "binary-like") != null);
    try std.testing.expect(binary_json.object.get("truncated").?.bool);

    // A complete single line under the cap is the caller's data: keep it whole.
    begin(ex.context);
    const line = try tools.execute(a, .{ .bash = .{ .command = "head -c 20000 /dev/zero | tr '\\0' a" } }, &cancel);
    try std.testing.expect(!line.is_error);
    try std.testing.expect(!line.truncated);
    const line_json = try std.json.parseFromSliceLeaky(std.json.Value, a, line.text, .{});
    try std.testing.expectEqual(@as(usize, 20000), line_json.object.get("stdout").?.string.len);
    try std.testing.expect(!line_json.object.get("truncated").?.bool);
}
test "one tool batch shares the round output budget" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(std.testing.io, &buffer);
    var root = try fs.Root.open(std.testing.allocator, std.testing.io, buffer[0..n]);
    defer root.deinit();
    const config: cfg.Config = .{ .provider = .{ .base_url = "http://127.0.0.1" }, .model = .{ .name = "fake", .context_tokens = 10000 } };
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tools: Tools = .{ .root = &root, .memory = undefined, .config = &config, .environment = &env };
    var cancel: p.Cancellation = .{};

    // Several calls in one response must not add up to the flood a single call
    // is capped for, and the last one keeps a floor so it can still report size.
    const ex = tools.executor();
    const begin = ex.begin_batch_fn.?;
    begin(ex.context);
    var sizes: [3]usize = undefined;
    for (&sizes) |*size| {
        const result = try tools.execute(a, .{ .bash = .{ .command = "yes line | head -c 100000" } }, &cancel);
        try std.testing.expect(result.truncated);
        const json = try std.json.parseFromSliceLeaky(std.json.Value, a, result.text, .{});
        try std.testing.expectEqual(@as(i64, 100000), json.object.get("stdout_bytes").?.integer);
        size.* = json.object.get("stdout").?.string.len;
    }
    try std.testing.expect(sizes[0] <= 32 * 1024 and sizes[0] > 0);
    try std.testing.expect(sizes[1] <= 32 * 1024 and sizes[1] > 0);
    try std.testing.expect(sizes[0] + sizes[1] <= 64 * 1024);
    try std.testing.expect(sizes[2] <= 512 and sizes[2] > 0);

    // The next batch starts from a full budget again.
    begin(ex.context);
    const fresh = try tools.execute(a, .{ .bash = .{ .command = "yes line | head -c 100000" } }, &cancel);
    const fresh_json = try std.json.parseFromSliceLeaky(std.json.Value, a, fresh.text, .{});
    try std.testing.expect(fresh_json.object.get("stdout").?.string.len > 16 * 1024);
}

test "foreground bash output references recover two raw stream pages without replay" {
    const F = ForegroundOutputFixture;
    var f = try F.init();
    defer f.deinit();
    var tools = f.bind();
    const out_len = 143 * 1024 + 13;
    const err_len = 139 * 1024 + 17;
    const middle = 70 * 1024 + 3;
    const out_marker = "stdout-middle:\x00\\\xff";
    const err_marker = "stderr-middle:中文";
    try f.streamFile("one", out_len, 'o', middle, out_marker);
    try f.streamFile("two", err_len, 'e', middle, err_marker);
    const result = try f.call(&tools, "bash", .{ .command = "printf x >> runs; /bin/cat one; /bin/cat two >&2; exit 23" });
    try std.testing.expect(result.truncated and result.is_error);
    try std.testing.expect(std.mem.indexOf(u8, result.text, "stdout-middle:") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.text, err_marker) == null);
    const row = try f.json(result);
    try F.integer(row, "exit_code", 23);
    const id = try F.reference(row, out_len, err_len);
    const first: [16 * 1024]u8 = @splat('o');
    try f.page(&tools, id, "stdout", 0, first.len, out_len, &first);
    try f.page(&tools, id, "stdout", middle, out_marker.len, out_len, "stdout-middle:\\x00\\\\\\xff");
    try f.page(&tools, id, "stderr", middle, err_marker.len, err_len, err_marker);

    try std.testing.expectError(error.InvalidReadLimit, f.call(&tools, "read_file", .{ .output_id = id, .stream = "stdout", .limit = first.len + 1 }));
    try std.testing.expectError(error.InvalidOffset, f.call(&tools, "read_file", .{ .output_id = id, .stream = "stderr", .offset = err_len + 1 }));
    try std.testing.expectError(error.InvalidOutputReference, f.call(&tools, "read_file", .{ .output_id = id, .stream = "stdout", .path = "runs" }));
    var unknown = id[0..32].*;
    unknown[0] = if (unknown[0] == '0') '1' else '0';
    try std.testing.expectError(error.OutputNotFound, f.call(&tools, "read_file", .{ .output_id = @as([]const u8, &unknown), .stream = "stdout" }));

    // A newly known credential in stderr must not be readable using an old id.
    f.credential = err_marker;
    try std.testing.expectError(error.SensitiveOutput, f.call(&tools, "read_file", .{ .output_id = id, .stream = "stderr", .offset = middle, .limit = err_marker.len }));
    var runs: [8]u8 = undefined;
    try std.testing.expectEqualStrings("x", try f.tmp.dir.readFile(std.testing.io, "runs", &runs));
}

test "credential registration revokes batch refs when only the command or discarded tail contains the key" {
    const F = ForegroundOutputFixture;
    var f = try F.init();
    defer f.deinit();
    var tools = f.bind();
    const later = "newly-registered-fixture";
    const clean_size = 32 * 1024;
    try f.streamFile("clean", clean_size, 'a', 0, "abc");
    try f.streamFile("large", 360 * 1024, 'x', 320 * 1024, later);
    const commands = [_]struct { command: []const u8 }{
        .{ .command = ": " ++ later ++ "; /bin/cat clean" },
        .{ .command = "/bin/cat large >&2; /bin/cat clean" },
    };
    const batch = try f.call(&tools, "bash", .{ .commands = commands });
    try std.testing.expect(batch.truncated and !batch.is_error);
    const rows = (try f.json(batch)).object.get("commands").?.array.items;
    try std.testing.expectEqual(commands.len, rows.len);
    var ids: [commands.len][]const u8 = undefined;
    for (rows, &ids) |row, *id| {
        id.* = row.object.get("output_ref").?.object.get("id").?.string;
        try f.page(&tools, id.*, "stdout", 0, 3, clean_size, "abc");
    }
    f.credential = later;
    _ = f.revision.fetchAdd(1, .release);
    for (ids) |id| try std.testing.expectError(error.SensitiveOutput, f.call(&tools, "read_file", .{ .output_id = id, .stream = "stdout", .limit = 3 }));
}

test "output ref JSON allocation failures preserve the entire live FIFO" {
    var f = try ForegroundOutputFixture.init();
    defer f.deinit();
    var tools = f.bind();
    const guard = tools.captureGuard("true").?;
    var capture: outputs.Capture = .{ .guard = guard };
    defer capture.deinit();
    capture.add(.stdout, "ok");
    var live: [32][32]u8 = undefined;
    for (&live) |*id| id.* = (f.store.save(std.testing.io, &capture, guard) orelse return error.SaveFailed).id;

    var index: usize = 0;
    while (true) : (index += 1) {
        var attempt = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer attempt.deinit();
        var fault = std.testing.FailingAllocator.init(attempt.allocator(), .{ .fail_index = index });
        const a = fault.allocator();
        var row = j.object(a);
        tools.attachOutputRef(a, &row, &capture, "true");
        if (!fault.has_induced_failure) {
            try std.testing.expect(index != 0);
            const ref = row.object.get("output_ref") orelse return error.MissingOutputRef;
            const page = try f.store.read(std.testing.io, attempt.allocator(), ref.object.get("id").?.string, .stdout, 0, 2, guard);
            try std.testing.expectEqualStrings("ok", page.bytes);
            try std.testing.expectError(error.OutputNotFound, f.store.read(std.testing.io, attempt.allocator(), &live[0], .stdout, 0, 2, guard));
            break;
        }
        try std.testing.expect(!row.object.contains("output_ref"));
        for (&live) |*id| {
            const page = try f.store.read(std.testing.io, attempt.allocator(), id, .stdout, 0, 2, guard);
            try std.testing.expectEqualStrings("ok", page.bytes);
        }
    }
}

test "foreground batch output references belong to individual truncated rows" {
    const F = ForegroundOutputFixture;
    var f = try F.init();
    defer f.deinit();
    var tools = f.bind();
    const a_len = 25 * 1024;
    const b_len = 29 * 1024;
    const middle = 12 * 1024;
    const a_mark = "first row only";
    const b_mark = "second row only";
    try f.streamFile("one", a_len, 'a', middle, a_mark);
    try f.streamFile("two", b_len, 'b', middle, b_mark);
    const commands = [_]struct { command: []const u8 }{
        .{ .command = "printf x >> runs1; /bin/cat one" },
        .{ .command = "printf x >> runs2; /bin/cat two >&2; exit 9" },
        .{ .command = "printf tiny" },
    };
    const result = try f.call(&tools, "bash", .{ .commands = commands });
    try std.testing.expect(result.truncated and result.is_error);
    for ([_][]const u8{ a_mark, b_mark }) |mark| try std.testing.expect(std.mem.indexOf(u8, result.text, mark) == null);
    const batch = try f.json(result);
    try std.testing.expect(!batch.object.contains("output_ref"));
    const rows = batch.object.get("commands").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), rows.len);
    for (rows, commands, [_]usize{ 0, 9, 0 }) |row, cmd, code| {
        try std.testing.expectEqualStrings(cmd.command, row.object.get("command").?.string);
        try F.integer(row, "exit_code", code);
    }
    const first = try F.reference(rows[0], a_len, 0);
    const second = try F.reference(rows[1], 0, b_len);
    try std.testing.expect(!std.mem.eql(u8, first, second));
    try std.testing.expect(!rows[2].object.contains("output_ref"));
    try std.testing.expectEqualStrings("tiny", rows[2].object.get("stdout").?.string);
    try f.page(&tools, first, "stdout", middle, a_mark.len, a_len, a_mark);
    try f.page(&tools, second, "stderr", middle, b_mark.len, b_len, b_mark);
    var runs: [8]u8 = undefined;
    for ([_][]const u8{ "runs1", "runs2" }) |path| try std.testing.expectEqualStrings("x", try f.tmp.dir.readFile(std.testing.io, path, &runs));
}

test "foreground output references fail closed without a guard or with a known credential" {
    const F = ForegroundOutputFixture;
    var f = try F.init();
    defer f.deinit();
    var tools = f.bind();
    const size = 96 * 1024;
    try f.streamFile("clean", size, 'x', size / 2, "harmless");
    try f.streamFile("other", size, 'y', size / 2, F.secret);
    const tiny = try f.call(&tools, "bash", .{ .command = "printf short" });
    try std.testing.expect(!tiny.truncated and !tiny.is_error);
    try std.testing.expect(!(try f.json(tiny)).object.contains("output_ref"));
    const guard = tools.diagnostic_path_guard;
    tools.diagnostic_path_guard = null;
    const unguarded = try f.call(&tools, "bash", .{ .command = "/bin/cat clean" });
    try std.testing.expect(unguarded.truncated and !unguarded.is_error);
    try std.testing.expect(!(try f.json(unguarded)).object.contains("output_ref"));
    tools.diagnostic_path_guard = guard;
    tools.diagnostic_path_guard.?.revision = null;
    const unversioned = try f.call(&tools, "bash", .{ .command = "/bin/cat clean" });
    try std.testing.expect(unversioned.truncated and !unversioned.is_error);
    try std.testing.expect(!(try f.json(unversioned)).object.contains("output_ref"));
    tools.diagnostic_path_guard = guard;
    for ([_][]const u8{
        ": " ++ F.secret ++ "; /bin/cat clean", // command only
        "/bin/cat other; /bin/cat clean >&2", // hidden in stdout
        "/bin/cat clean; /bin/cat other >&2", // hidden in stderr
    }) |command| {
        const result = try f.call(&tools, "bash", .{ .command = command });
        try std.testing.expect(result.truncated and !result.is_error);
        try std.testing.expect(std.mem.indexOf(u8, result.text, F.secret) == null);
        try std.testing.expect(!(try f.json(result)).object.contains("output_ref"));
    }

    const commands = [_]struct { command: []const u8 }{
        .{ .command = "/bin/cat clean" },
        .{ .command = ": " ++ F.secret ++ "; /bin/cat clean" },
        .{ .command = "/bin/cat other >&2" },
    };
    const batch = try f.call(&tools, "bash", .{ .commands = commands });
    try std.testing.expect(batch.truncated and !batch.is_error);
    const rows = (try f.json(batch)).object.get("commands").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), rows.len);
    _ = try F.reference(rows[0], size, 0);
    for (rows[1..]) |row| {
        try std.testing.expect(row.object.get("truncated").?.bool);
        try std.testing.expect(!row.object.contains("output_ref"));
    }
}

test "foreground bash cannot certify a clean sibling when a secret-bearing stream exceeds retention" {
    const F = ForegroundOutputFixture;
    var f = try F.init();
    defer f.deinit();
    var tools = f.bind();
    const size = 320 * 1024;
    try f.streamFile("large", size, 'z', 290 * 1024, F.secret);
    const result = try f.call(&tools, "bash", .{ .command = "printf ok; /bin/cat large >&2" });
    try std.testing.expect(result.truncated and !result.is_error);
    const row = try f.json(result);
    try F.integer(row, "stdout_bytes", 2);
    try F.integer(row, "stderr_bytes", size);
    try std.testing.expect(std.mem.indexOf(u8, result.text, F.secret) == null);
    try std.testing.expect(!row.object.contains("output_ref"));
}
