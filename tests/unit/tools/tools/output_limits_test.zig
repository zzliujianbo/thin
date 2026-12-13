test "one tool batch shares the round output budget" {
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
