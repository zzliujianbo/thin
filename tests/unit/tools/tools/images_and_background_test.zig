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
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    tools.root = &sandbox.root;
    // prepare on a missing file succeeds without reading it or calling inspect.
    _ = try Tools.prepare(&tools, a, .{ .id = "i", .name = "read_image", .arguments = "{\"path\":\"fixture.bin\"}" });
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try sandbox.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "fixture.bin", .data = image_file.test_gif });
    const result = try tools.execute(a, parsed, &cancel);
    // Exact result: preserve escaping, integer precision, null counters and no image bytes.
    try std.testing.expectEqualStrings(
        \\{"path":"fixture.bin","mime":"image/gif","width":1,"height":1,"description":"small \"fixture\"\n","usage_scope":"auxiliary_image","usage":{"input_tokens":18446744073709551615,"output_tokens":0,"cached_input_tokens":null,"cache_write_tokens":null,"reasoning_tokens":null,"total_tokens":null}}
    , result.text);
    fake.fail = true;
    try std.testing.expectError(error.InvalidImageResponse, tools.execute(a, parsed, &cancel));
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
    tools.auth_path = try std.fs.path.join(a, &.{ sandbox.root.path, "fixture.bin" });
    try std.testing.expectError(error.ProtectedAuthFile, tools.execute(a, parsed, &cancel));
    try std.testing.expectError(error.ProtectedSettingsFile, tools.execute(a, .{ .read_image = .{ .path = ".thin/settings.json" } }, &cancel));
    // A real external image reaches the fake service through both spellings.
    // A hard link to the configured credential must never reach the service.
    try sandbox.tmp.dir.createDirPath(std.testing.io, "project");
    const project = try std.fs.path.join(a, &.{ sandbox.root.path, "project" });
    var nested = try fs.Root.open(std.testing.allocator, std.testing.io, project);
    defer nested.deinit();
    tools.root = &nested;
    fake.fail = false;
    try std.testing.expectEqual(@as(c_int, 0), std.c.linkat(sandbox.root.dir.handle, "fixture.bin", sandbox.root.dir.handle, "alias.gif", 0));
    try std.testing.expectError(error.ProtectedAuthFile, tools.execute(a, .{ .read_image = .{ .path = "../alias.gif" } }, &cancel));
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
    tools.auth_path = null;
    const absolute = try std.fs.path.join(a, &.{ sandbox.root.path, "fixture.bin" });
    const executor = tools.executor();
    for ([_][]const u8{ "../fixture.bin", absolute }) |path| {
        const args = try std.json.Stringify.valueAlloc(a, .{ .path = path }, .{});
        const ready = try executor.prepare_fn(executor.context, a, .{ .id = "external-image", .name = "read_image", .arguments = args });
        try std.testing.expect(ready.explicit_denial == null);
        const output = try executor.execute_fn(executor.context, a, ready, &cancel);
        try std.testing.expectEqualStrings(path, j.string(j.get(try j.parse(a, output.text), "path")).?);
    }
    try std.testing.expectEqual(@as(usize, 4), fake.calls);
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlinkat("fixture.bin", sandbox.root.dir.handle, "link.gif"));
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
    try std.testing.expect(!canceled_early.command_started);
    try std.testing.expect(canceled_early.is_error);
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    cancel = .{};

    // Start maps the configured finite startup budget, log capacity and cleanup policy.
    const start_call = try Tools.prepare(&tools, a, .{ .id = "b", .name = "bash", .arguments = "{\"command\":\"python -u app.py\",\"background\":true,\"title\":\"Preview server\"}" });
    const started = try Tools.executePrepared(&tools, a, start_call, &cancel);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expect(started.command_started);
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
    try std.testing.expect(!failed.command_started);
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
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    tools.root = &sandbox.root;
    const calls_before = fake.calls;
    const foreground = try tools.execute(a, .{ .bash = .{ .command = "printf ok" } }, &cancel);
    try std.testing.expectEqual(calls_before, fake.calls);
    try std.testing.expect(!foreground.is_error);
    try std.testing.expect(foreground.command_started);
    const fg = try std.json.parseFromSliceLeaky(std.json.Value, a, foreground.text, .{});
    try std.testing.expectEqualStrings("ok", fg.object.get("stdout").?.string);
    try std.testing.expect(fg.object.get("id") == null);
}
test "single bash command output is capped and reports the real size" {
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
