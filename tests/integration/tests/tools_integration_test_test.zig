test "exact edit executes atomically on existing owned files" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buffer);
    var root = try fs.Root.open(a, io, buffer[0..n]);
    defer root.deinit();
    var store = mem.Store.init(&root);
    var environment = std.process.Environ.Map.init(a);
    defer environment.deinit();
    var edit_config = configuration;
    var tools = t.Tools{ .root = &root, .memory = &store, .config = &edit_config, .environment = &environment };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    var cancel: p.Cancellation = .{};
    try root.writeMode("edit.txt", "中文🙂\none\ntwo\n", false, 0o640);
    const executor = tools.executor();
    const prepared = try executor.prepare_fn(executor.context, temp, .{ .id = "e", .name = "edit_file", .arguments = "{\"path\":\"edit.txt\",\"edits\":[{\"old_text\":\"中文🙂\",\"new_text\":\"你好\"},{\"old_text\":\"two\",\"new_text\":\"二\"}]}" });
    const result = try executor.execute_fn(executor.context, temp, prepared, &cancel);
    try std.testing.expect(!result.is_error);
    try std.testing.expectEqualDeep(@import("../util/line_stats.zig").Changes{ .modified = 2 }, result.file_stats.?.changes.?);
    const read = try root.read(temp, "edit.txt", 0, 100);
    try std.testing.expectEqualStrings("你好\none\n二\n", read.data);
    const info = try tmp.dir.statFile(io, "edit.txt", .{});
    try std.testing.expectEqual(@as(u32, 0o640), info.permissions.toMode() & 0o777);
    const missing = try executor.prepare_fn(executor.context, temp, .{ .id = "m", .name = "edit_file", .arguments = "{\"path\":\"missing\",\"edits\":[{\"old_text\":\"x\",\"new_text\":\"y\"}]}" });
    try std.testing.expectError(error.FileNotFound, executor.execute_fn(executor.context, temp, missing, &cancel));
    const bad = try executor.prepare_fn(executor.context, temp, .{ .id = "bad", .name = "edit_file", .arguments = "{\"path\":\"edit.txt\",\"edits\":[{\"old_text\":\"one\",\"new_text\":\"changed\"},{\"old_text\":\"missing\",\"new_text\":\"x\"}]}" });
    try std.testing.expectError(error.EditNotFound, executor.execute_fn(executor.context, temp, bad, &cancel));
    try std.testing.expectEqualStrings("你好\none\n二\n", (try root.read(temp, "edit.txt", 0, 100)).data);
    // Cross the former 128-edit limit with unique, non-overlapping matches.
    const edits = try temp.alloc(@import("../tools/text_edit.zig").Edit, 129);
    var original: std.ArrayList(u8) = .empty;
    var expected: std.ArrayList(u8) = .empty;
    for (edits, 0..) |*item, i| {
        const before = try std.fmt.allocPrint(temp, "old-{d:0>3}\n", .{i});
        const after = try std.fmt.allocPrint(temp, "new-{d:0>3}\n", .{i});
        item.* = .{ .old_text = before, .new_text = after };
        try original.appendSlice(temp, before);
        try expected.appendSlice(temp, after);
    }
    try root.writeMode("many-edits.txt", original.items, false, 0o640);
    const many = try tools.execute(temp, .{ .edit_file = .{ .path = "many-edits.txt", .edits = edits } }, &cancel);
    try std.testing.expect(!many.is_error);
    try std.testing.expectEqualStrings(expected.items, (try root.read(temp, "many-edits.txt", 0, expected.items.len)).data);
    try std.testing.expectError(error.ProtectedSessionFile, executor.prepare_fn(executor.context, temp, .{ .id = "p", .name = "edit_file", .arguments = "{\"path\":\".thin/sessions/log\",\"edits\":[{\"old_text\":\"x\",\"new_text\":\"y\"}]}" }));
    cancel.cancel();
    try std.testing.expect((try executor.execute_fn(executor.context, temp, prepared, &cancel)).canceled);
    try std.testing.expectEqualStrings("你好\none\n二\n", (try root.read(temp, "edit.txt", 0, 100)).data);
}
test "file tools preserve content beyond former response quota" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(std.testing.io, &buffer);
    var root = try fs.Root.open(a, std.testing.io, buffer[0..n]);
    defer root.deinit();
    var store = mem.Store.init(&root);
    var environment = std.process.Environ.Map.init(a);
    defer environment.deinit();
    var tools = t.Tools{ .root = &root, .memory = &store, .config = &configuration, .environment = &environment };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    const content = try temp.alloc(u8, 8 * 1024 * 1024 + 1);
    @memset(content, 'x');
    var cancel: p.Cancellation = .{};
    const written = try tools.execute(temp, .{ .write_file = .{ .path = "large.txt", .content = content } }, &cancel);
    try std.testing.expect(!written.is_error);
    const read = try tools.execute(temp, .{ .read_file = .{ .path = "large.txt", .limit = content.len } }, &cancel);
    try std.testing.expect(!read.is_error and !read.truncated);
    try std.testing.expect(std.mem.indexOf(u8, read.text, content) != null);
}
test "file observations reflect actual returned ranges and pre-write snapshot changes" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buffer);
    var root = try fs.Root.open(a, io, buffer[0..n]);
    defer root.deinit();
    var store = mem.Store.init(&root);
    var environment = std.process.Environ.Map.init(a);
    defer environment.deinit();
    var tools = t.Tools{ .root = &root, .memory = &store, .config = &configuration, .environment = &environment };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    var cancel = p.Cancellation{};
    const Stats = @import("../util/line_stats.zig");
    const shared = "shared.txt";
    try root.write(shared, "keep one", false);
    const replace = t.Action{ .write_file = .{ .path = shared, .content = "replace", .overwrite = true } };
    try std.testing.expectError(error.ReadFileBeforeReplacing, tools.execute(temp, replace, &cancel));
    _ = try tools.execute(temp, .{ .read_file = .{ .path = shared } }, &cancel);
    try root.write(shared, "keep two", true);
    try std.testing.expectError(error.FileChanged, tools.execute(temp, replace, &cancel));
    const edit = t.Action{ .edit_file = .{ .path = shared, .edits = &.{.{ .old_text = "keep", .new_text = "preserve" }} } };
    try std.testing.expectError(error.FileChanged, tools.execute(temp, edit, &cancel));
    try std.testing.expectEqualStrings("keep two", (try root.read(temp, shared, 0, 100)).data);
    _ = try tools.execute(temp, .{ .read_file = .{ .path = shared } }, &cancel);
    _ = try tools.execute(temp, edit, &cancel);
    try std.testing.expectEqualStrings("preserve two", (try root.read(temp, shared, 0, 100)).data);
    try tmp.dir.deleteFile(io, shared);
    try std.testing.expectError(error.FileChanged, tools.execute(temp, replace, &cancel));

    const nested_path = "new-dir/child/file.txt";
    const nested = try tools.execute(temp, .{ .write_file = .{ .path = nested_path, .content = "created" } }, &cancel);
    try std.testing.expectEqualDeep(Stats.Changes{ .added = 1 }, nested.file_stats.?.changes.?);
    try std.testing.expectError(error.PathAlreadyExists, tools.execute(temp, .{ .write_file = .{ .path = nested_path, .content = "refused" } }, &cancel));
    try std.testing.expectEqualStrings("created", (try root.read(temp, nested_path, 0, 100)).data);
    const initial = "a\nb\nc\nd\ne\n";
    const create = try tools.execute(temp, .{ .write_file = .{ .path = "lines.txt", .content = initial } }, &cancel);
    try std.testing.expectEqualDeep(Stats.Changes{ .added = 5 }, create.file_stats.?.changes.?);
    const read = try tools.execute(temp, .{ .read_file = .{ .path = "lines.txt" } }, &cancel);
    try std.testing.expectEqual(@as(?u64, 5), read.file_stats.?.read);
    try std.testing.expect(!read.file_stats.?.partial);
    const range = try tools.execute(temp, .{ .read_file = .{ .path = "lines.txt", .offset = 1, .limit = 2 } }, &cancel);
    try std.testing.expectEqual(@as(?u64, 2), range.file_stats.?.read);
    try std.testing.expect(range.file_stats.?.partial); // "\nb": two returned line fragments.
    const update = try tools.execute(temp, .{ .write_file = .{ .path = "lines.txt", .content = "a\nB\nx\nc\ne\n", .overwrite = true } }, &cancel);
    try std.testing.expectEqualDeep(Stats.Changes{ .modified = 1, .added = 1, .removed = 1 }, update.file_stats.?.changes.?);
    const same = try tools.execute(temp, .{ .write_file = .{ .path = "lines.txt", .content = "a\nB\nx\nc\ne\n", .overwrite = true } }, &cancel);
    try std.testing.expectEqualDeep(Stats.Changes{}, same.file_stats.?.changes.?);
    try std.testing.expectError(error.PathAlreadyExists, tools.execute(temp, .{ .write_file = .{ .path = "lines.txt", .content = "not committed" } }, &cancel));
    cancel.cancel();
    const canceled = try tools.execute(temp, .{ .write_file = .{ .path = "lines.txt", .content = "not committed", .overwrite = true } }, &cancel);
    try std.testing.expect(canceled.canceled and canceled.file_stats == null);
    const contents = try root.read(temp, "lines.txt", 0, 100);
    try std.testing.expectEqualStrings("a\nB\nx\nc\ne\n", contents.data);

    // Observation OOM is non-authoritative and occurs before the actual commit.
    for ([_]usize{ 1, 4 }) |fail_index| {
        try root.write("lines.txt", "a\nB\nx\nc\ne\n", true);
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_index });
        // parent(0), snapshot(1), before/after lines(2/3), LCS table(4).
        root.allocator = failing.allocator();
        defer root.allocator = a;
        const unavailable = try root.writeObserved("lines.txt", "new\n", true, false);
        root.allocator = a;
        try std.testing.expect(unavailable == null);
        const committed = try root.read(temp, "lines.txt", 0, 100);
        try std.testing.expectEqualStrings("new\n", committed.data);
    }
}
test "manual memory tool writes keep quoted historical frames literal across list read and retrieval" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    var root = try fs.Root.open(a, io, buf[0..n]);
    defer root.deinit();
    var store = mem.Store.init(&root);
    var tools = t.Tools{ .root = &root, .memory = &store, .config = &configuration, .environment = undefined };
    var repository = @import("../tools/knowledge_store.zig").Repository.init(&store);
    var cancel: p.Cancellation = .{};
    const long: [600]u8 = @splat('x');
    const source: [64]u8 = @splat('a');
    inline for (.{ "1", "2", "3" }) |v| {
        const key = "project-quote" ++ v;
        const title = "project: quote" ++ v ++ " " ++ long;
        const body = title ++ "\n<!-- thin-knowledge-v" ++ v ++ " -->\n" ++
            "{\"schema\":" ++ v ++ ",\"source\":\"" ++ source ++ "\",\"created_ms\":1,\"category\":\"project\",\"topic\":\"quote" ++ v ++ "\",\"content\":\"searchable\"" ++
            (if (v[0] == '3') "" else ",\"generation\":1,\"expires_at_ms\":null") ++
            (if (v[0] == '1') ",\"source_id\":1,\"source_kind\":\"user\",\"quote\":\"searchable\"" else "") ++ "}\n";
        const result = try tools.execute(a, .{ .memory = .{ .action = .write, .topic = key, .content = body } }, &cancel);
        try std.testing.expect(!result.is_error);
        const read = try tools.execute(a, .{ .memory = .{ .action = .read, .topic = key } }, &cancel);
        try std.testing.expectEqualStrings(body, j.string(j.get(try j.parse(a, read.text), "content")).?);
        const list = try tools.execute(a, .{ .memory = .{ .action = .list } }, &cancel);
        const snapshot = j.string(j.get(try j.parse(a, list.text), "current_snapshot")).?;
        try std.testing.expect(std.mem.indexOf(u8, snapshot, key ++ ".md: " ++ title[0..mem.max_title_bytes] ++ "\n") != null);
        try std.testing.expectEqualStrings("[Untrusted current local reference: " ++ key ++ "]\n" ++ body ++ "\n", try repository.retrieve(a, "quote" ++ v));
    }
    const core = "notes\n<!-- thin-knowledge-v1 -->\n{example}\n<!-- thin-knowledge-v2 -->\n<!-- thin-knowledge-v3 -->\n";
    _ = try tools.execute(a, .{ .memory = .{ .action = .write, .topic = "core", .content = core } }, &cancel);
    try std.testing.expectEqualStrings(core, try repository.readContent(a, "core"));
    try std.testing.expectEqualStrings("[Untrusted current local reference: core]\n" ++ core ++ "\n", try repository.retrieve(a, "absent"));
    try std.testing.expect(std.mem.startsWith(u8, (try store.snapshot(a)), core));
}

test "file tools protect reserved namespaces and prepare external writes without side effects" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buffer);
    var root = try fs.Root.open(a, io, buffer[0..n]);
    defer root.deinit();
    var store = mem.Store.init(&root);
    var environment = std.process.Environ.Map.init(a);
    defer environment.deinit();
    var tools = t.Tools{ .root = &root, .memory = &store, .config = &configuration, .environment = &environment };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    const executor = tools.executor();

    var cancel = p.Cancellation{};
    const memory_path = try std.fs.path.join(temp, &.{ root.path, ".thin/memory/core.md" });
    // Both entrypoints protect Memory aliases; direct calls cannot bypass CAS.
    for ([_][]const u8{ ".thin", ".thin/memory/core.md", ".thin//./memory/a.md", memory_path }) |path| {
        const args = try std.fmt.allocPrint(temp, "{{\"path\":\"{s}\",\"content\":\"x\"}}", .{path});
        try std.testing.expectError(error.UseMemoryTool, executor.prepare_fn(executor.context, temp, .{ .id = "c", .name = "write_file", .arguments = args }));
        try std.testing.expectError(error.UseMemoryTool, tools.execute(temp, .{ .write_file = .{ .path = path, .content = "x" } }, &cancel));
    }

    // 新旧会话目录允许只读；prepare 不创建文件，写入在两个入口仍受保护。
    const session_path = try std.fs.path.join(temp, &.{ root.path, ".thin/sessions/session.jsonl" });
    const legacy_path = try std.fs.path.join(temp, &.{ root.path, ".thin/logs/session.jsonl" });
    for ([_][]const u8{ ".thin/sessions/session.jsonl", "./.thin//./sessions/session.jsonl", session_path, ".thin/logs/session.jsonl", "./.thin//./logs/session.jsonl", legacy_path }) |path| {
        const args = try std.fmt.allocPrint(temp, "{{\"path\":\"{s}\"}}", .{path});
        const read = try executor.prepare_fn(executor.context, temp, .{ .id = "session", .name = "read_file", .arguments = args });
        try std.testing.expect(read.explicit_denial == null);
        const write_args = try std.fmt.allocPrint(temp, "{{\"path\":\"{s}\",\"content\":\"x\"}}", .{path});
        try std.testing.expectError(error.ProtectedSessionFile, executor.prepare_fn(executor.context, temp, .{ .id = "session", .name = "write_file", .arguments = write_args }));
        try std.testing.expectError(error.FileNotFound, tools.execute(temp, .{ .read_file = .{ .path = path } }, &cancel));
        try std.testing.expectError(error.ProtectedSessionFile, tools.execute(temp, .{ .write_file = .{ .path = path, .content = "x" } }, &cancel));
    }

    const outside = try executor.prepare_fn(executor.context, temp, .{
        .id = "c",
        .name = "write_file",
        .arguments = "{\"path\":\"../sibling/output.txt\",\"content\":\"x\"}",
    });
    try std.testing.expect(outside.explicit_denial == null);
    try std.testing.expectEqualStrings("../sibling/output.txt", outside.edited_path.?);

    const action = try executor.prepare_fn(executor.context, temp, .{
        .id = "c",
        .name = "memory",
        .arguments = "{\"action\":\"write\",\"topic\":\"core\",\"content\":\"project fact\"}",
    });
    try std.testing.expect(action.explicit_denial == null);
    try std.testing.expect(std.mem.find(u8, action.description, "project fact") != null);

    // 审批之前不得创建 .thin 目录。
    try std.testing.expectError(error.FileNotFound, fs.openDirectory(root.dir.handle, ".thin"));
}
test "session and log reads retain file safety and credential guards without permitting mutations" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buffer);
    var root = try fs.Root.open(a, io, buffer[0..n]);
    defer root.deinit();
    var store = mem.Store.init(&root);
    var tools = t.Tools{ .root = &root, .memory = &store, .config = &configuration, .environment = undefined };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    const executor = tools.executor();
    var cancel = p.Cancellation{};

    // Only synthetic temporary files: a text .session exercises permission, not resume decoding.
    try tmp.dir.createDirPath(io, ".thin/sessions");
    try tmp.dir.createDirPath(io, ".thin/logs");
    const content = "{\"text\":\"中文\"}\n";
    for ([_][]const u8{ ".thin/sessions/fake.session", ".thin/sessions/fake.jsonl", ".thin/logs/fake.jsonl" }) |canonical| {
        try root.write(canonical, content, false);
        const absolute = try std.fs.path.join(temp, &.{ root.path, canonical });
        const alias = try std.fmt.allocPrint(temp, "./.thin//./{s}", .{canonical[6..]});
        for ([_][]const u8{ canonical, alias, absolute }) |path| {
            const args = try std.fmt.allocPrint(temp, "{{\"path\":\"{s}\"}}", .{path});
            const prepared = try executor.prepare_fn(executor.context, temp, .{ .id = "read", .name = "read_file", .arguments = args });
            try std.testing.expect(prepared.explicit_denial == null);
            const read = try executor.execute_fn(executor.context, temp, prepared, &cancel);
            const value = try j.parse(temp, read.text);
            try std.testing.expectEqualStrings(content, j.string(j.get(value, "content")).?);
            try std.testing.expectEqual(@as(?u64, content.len), j.uint(j.get(value, "bytes_read")));
            try std.testing.expect(!read.truncated);
            const direct = try tools.execute(temp, .{ .read_file = .{ .path = path } }, &cancel);
            try std.testing.expectEqualStrings(read.text, direct.text);
            for ([_]bool{ false, true }) |overwrite| {
                const write_args = try std.fmt.allocPrint(temp, "{{\"path\":\"{s}\",\"content\":\"not written\",\"overwrite\":{s}}}", .{ path, if (overwrite) "true" else "false" });
                try std.testing.expectError(error.ProtectedSessionFile, executor.prepare_fn(executor.context, temp, .{ .id = "write", .name = "write_file", .arguments = write_args }));
                try std.testing.expectError(error.ProtectedSessionFile, tools.execute(temp, .{ .write_file = .{ .path = path, .content = "not written", .overwrite = overwrite } }, &cancel));
            }
            // No file-delete tool exists. The only structured delete is Memory,
            // whose topic validation must not permit targeting session/log paths.
            const delete_args = try std.fmt.allocPrint(temp, "{{\"action\":\"delete\",\"topic\":\"{s}\"}}", .{path});
            try std.testing.expectError(error.InvalidMemoryTopic, executor.prepare_fn(executor.context, temp, .{ .id = "delete", .name = "memory", .arguments = delete_args }));
            try std.testing.expectError(error.InvalidTopic, tools.execute(temp, .{ .memory = .{ .action = .delete, .topic = path } }, &cancel));
            try std.testing.expectError(error.UnknownTool, executor.prepare_fn(executor.context, temp, .{ .id = "delete", .name = "delete_file", .arguments = args }));
        }
        const unchanged = try root.read(temp, canonical, 0, 128);
        try std.testing.expectEqualStrings(content, unchanged.data);
    }
    for ([_][]const u8{ ".thin/sessions", "./.thin//./logs" }) |path| {
        try std.testing.expectError(error.ProtectedSessionFile, tools.execute(temp, .{ .write_file = .{ .path = path, .content = "not written", .overwrite = true } }, &cancel));
    }

    const partial = try tools.execute(temp, .{ .read_file = .{ .path = ".thin/logs/fake.jsonl", .offset = 10, .limit = 3 } }, &cancel);
    const partial_value = try j.parse(temp, partial.text);
    try std.testing.expectEqualStrings("中", j.string(j.get(partial_value, "content")).?);
    try std.testing.expectEqual(@as(?u64, 9), j.uint(j.get(partial_value, "offset")));
    try std.testing.expectEqual(@as(?u64, 12), j.uint(j.get(partial_value, "next_offset")));
    try std.testing.expect(partial.truncated and partial.file_stats.?.partial);
    _ = try executor.prepare_fn(executor.context, temp, .{ .id = "large", .name = "read_file", .arguments = "{\"path\":\".thin/logs/fake.jsonl\",\"limit\":99999999}" });

    // Binary resume frames are NOT converted to text or exempted from validation.
    try tmp.dir.writeFile(io, .{ .sub_path = ".thin/sessions/binary.session", .data = "frame\x00bytes" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".thin/sessions/invalid.session", .data = "\xff" });
    try std.testing.expectError(error.BinaryFile, tools.execute(temp, .{ .read_file = .{ .path = ".thin/sessions/binary.session" } }, &cancel));
    try std.testing.expectError(error.InvalidUtf8, tools.execute(temp, .{ .read_file = .{ .path = ".thin/sessions/invalid.session" } }, &cancel));
    try std.testing.expectError(error.NotRegularFile, tools.execute(temp, .{ .read_file = .{ .path = ".thin/sessions" } }, &cancel));
    try std.testing.expectError(error.ProtectedSettingsFile, tools.execute(temp, .{ .read_file = .{ .path = ".thin/sessions/../settings.json" } }, &cancel));
    const escape = try executor.prepare_fn(executor.context, temp, .{ .id = "escape", .name = "read_file", .arguments = "{\"path\":\".thin/sessions/../settings.json\"}" });
    try std.testing.expectError(error.ProtectedSettingsFile, executor.execute_fn(executor.context, temp, escape, &cancel));
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlinkat("fake.jsonl", root.dir.handle, ".thin/logs/link.jsonl"));
    try std.testing.expectError(error.SymlinkNotAllowed, tools.execute(temp, .{ .read_file = .{ .path = ".thin/logs/link.jsonl" } }, &cancel));
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlinkat("sessions", root.dir.handle, ".thin/linked"));
    try std.testing.expectError(error.NotDir, tools.execute(temp, .{ .read_file = .{ .path = ".thin/linked/fake.session" } }, &cancel));

    // Same auth_path guard for canonical config/credentials and even a protected
    // file located in the newly readable namespace; the read allowance is not an early return.
    for ([_][]const u8{ ".thin/config.json", "credentials.json", ".thin/sessions/private.jsonl" }) |canonical| {
        try root.write(canonical, "fake-key-not-returned", false);
        tools.auth_path = try std.fs.path.join(temp, &.{ root.path, canonical });
        const alias = try std.fmt.allocPrint(temp, "./{s}", .{canonical});
        for ([_][]const u8{ canonical, alias, tools.auth_path.? }) |path| {
            const args = try std.fmt.allocPrint(temp, "{{\"path\":\"{s}\"}}", .{path});
            const prepared = try executor.prepare_fn(executor.context, temp, .{ .id = "key", .name = "read_file", .arguments = args });
            try std.testing.expectError(error.ProtectedAuthFile, executor.execute_fn(executor.context, temp, prepared, &cancel));
            try std.testing.expectError(error.ProtectedAuthFile, tools.execute(temp, .{ .read_file = .{ .path = path } }, &cancel));
            const denied: anyerror = if (std.mem.startsWith(u8, canonical, ".thin/sessions/")) error.ProtectedSessionFile else error.ProtectedAuthFile;
            const write_args = try std.fmt.allocPrint(temp, "{{\"path\":\"{s}\",\"content\":\"not written\",\"overwrite\":true}}", .{path});
            try std.testing.expectError(denied, executor.prepare_fn(executor.context, temp, .{ .id = "key", .name = "write_file", .arguments = write_args }));
            try std.testing.expectError(denied, tools.execute(temp, .{ .write_file = .{ .path = path, .content = "not written", .overwrite = true } }, &cancel));
        }
    }
}
test "external file tools share absolute and parent paths without weakening credential and link guards" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "project");
    try tmp.dir.createDirPath(io, "project2");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.txt", .data = "a中文z\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "project2/other.txt", .data = "sibling\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "auth.json", .data = "owned-fake-credential" });
    try tmp.dir.writeFile(io, .{ .sub_path = "binary.txt", .data = "bad\x00bytes" });
    try tmp.dir.writeFile(io, .{ .sub_path = "invalid.txt", .data = "\xff" });
    var buffer: [4096]u8 = undefined;
    const home = buffer[0..try tmp.dir.realPath(io, &buffer)];
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    const project = try std.fs.path.join(temp, &.{ home, "project" });
    var root = try fs.Root.open(a, io, project);
    defer root.deinit();
    var store = mem.Store.init(&root);
    var tools = t.Tools{ .root = &root, .memory = &store, .config = &configuration, .environment = undefined, .auth_path = try std.fs.path.join(temp, &.{ home, "auth.json" }) };
    const executor = tools.executor();
    var cancel: p.Cancellation = .{};
    const outside = try std.fs.path.join(temp, &.{ home, "outside.txt" });
    const sibling = try std.fs.path.join(temp, &.{ home, "project2/other.txt" });
    for ([_][]const u8{ outside, "../outside.txt", "./../outside.txt" }) |path| {
        const args = try std.json.Stringify.valueAlloc(temp, .{ .path = path, .offset = 2, .limit = 3 }, .{});
        const prepared = try executor.prepare_fn(executor.context, temp, .{ .id = "external", .name = "read_file", .arguments = args });
        try std.testing.expect(prepared.explicit_denial == null);
        const result = try executor.execute_fn(executor.context, temp, prepared, &cancel);
        const value = try j.parse(temp, result.text);
        try std.testing.expectEqualStrings("中", j.string(j.get(value, "content")).?);
        try std.testing.expectEqual(@as(?u64, 1), j.uint(j.get(value, "offset")));
        try std.testing.expectEqual(@as(?u64, 4), j.uint(j.get(value, "next_offset")));
        try std.testing.expect(result.truncated and result.file_stats.?.partial);
        const direct = try tools.execute(temp, .{ .read_file = .{ .path = path, .offset = 2, .limit = 3 } }, &cancel);
        try std.testing.expectEqualStrings(result.text, direct.text);

        const write_args = try std.json.Stringify.valueAlloc(temp, .{ .path = path, .content = "external file", .overwrite = true }, .{});
        const write = try executor.prepare_fn(executor.context, temp, .{ .id = "write", .name = "write_file", .arguments = write_args });
        try std.testing.expect(write.explicit_denial == null);
        const written = try executor.execute_fn(executor.context, temp, write, &cancel);
        try std.testing.expect(!written.is_error);
        const edits = [_]@import("../tools/text_edit.zig").Edit{.{ .old_text = "external", .new_text = "edited" }};
        const edit_args = try std.json.Stringify.valueAlloc(temp, .{ .path = path, .edits = edits }, .{});
        const edit = try executor.prepare_fn(executor.context, temp, .{ .id = "edit", .name = "edit_file", .arguments = edit_args });
        try std.testing.expect(edit.explicit_denial == null);
        const edited = try executor.execute_fn(executor.context, temp, edit, &cancel);
        try std.testing.expect(!edited.is_error);
        const reread = try tools.execute(temp, .{ .read_file = .{ .path = outside } }, &cancel);
        try std.testing.expectEqualStrings("edited file", j.string(j.get(try j.parse(temp, reread.text), "content")).?);
        try tmp.dir.writeFile(io, .{ .sub_path = "outside.txt", .data = "a中文z\n" });
    }
    const other = try tools.execute(temp, .{ .read_file = .{ .path = sibling } }, &cancel);
    try std.testing.expectEqualStrings("sibling\n", j.string(j.get(try j.parse(temp, other.text), "content")).?);
    for ([_][]const u8{ tools.auth_path.?, "../auth.json", "../project/../auth.json" }) |path| {
        const args = try std.json.Stringify.valueAlloc(temp, .{ .path = path }, .{});
        const prepared = try executor.prepare_fn(executor.context, temp, .{ .id = "auth", .name = "read_file", .arguments = args });
        try std.testing.expectError(error.ProtectedAuthFile, executor.execute_fn(executor.context, temp, prepared, &cancel));
        try std.testing.expectError(error.ProtectedAuthFile, tools.execute(temp, .{ .read_file = .{ .path = path } }, &cancel));
    }
    try std.testing.expectError(error.InvalidReadLimit, tools.execute(temp, .{ .read_file = .{ .path = outside, .limit = 0 } }, &cancel));
    try std.testing.expectError(error.BinaryFile, tools.execute(temp, .{ .read_file = .{ .path = "../binary.txt" } }, &cancel));
    try std.testing.expectError(error.InvalidUtf8, tools.execute(temp, .{ .read_file = .{ .path = "../invalid.txt" } }, &cancel));
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlinkat("outside.txt", tmp.dir.handle, "alias.txt"));
    try std.testing.expectError(error.SymlinkNotAllowed, tools.execute(temp, .{ .read_file = .{ .path = "../alias.txt" } }, &cancel));
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlinkat("project2", tmp.dir.handle, "linked-dir"));
    try std.testing.expectError(error.NotDir, tools.execute(temp, .{ .read_file = .{ .path = "../linked-dir/other.txt" } }, &cancel));
    try std.testing.expectError(error.NotRegularFile, tools.execute(temp, .{ .read_file = .{ .path = "../project" } }, &cancel));
    const edits = [_]@import("../tools/text_edit.zig").Edit{.{ .old_text = "a中文z", .new_text = "forbidden" }};
    for ([_][]const u8{ "../alias.txt", "../linked-dir/../outside.txt" }, [_]anyerror{ error.SymlinkNotAllowed, error.NotDir }) |path, denied| {
        try std.testing.expectError(denied, tools.execute(temp, .{ .write_file = .{ .path = path, .content = "forbidden", .overwrite = true } }, &cancel));
        try std.testing.expectError(denied, tools.execute(temp, .{ .edit_file = .{ .path = path, .edits = &edits } }, &cancel));
    }
    const unchanged = try tools.execute(temp, .{ .read_file = .{ .path = outside } }, &cancel);
    try std.testing.expectEqualStrings("a中文z\n", j.string(j.get(try j.parse(temp, unchanged.text), "content")).?);
    try std.testing.expectError(error.FileNotFound, fs.openDirectory(root.dir.handle, ".thin"));
    // Relaxing external reads must not retarget existing absolute project paths
    // when the launch directory is renamed and its old name is recreated.
    try root.write("anchor.txt", "original inode", false);
    try tmp.dir.rename("project", tmp.dir, "renamed", io);
    try tmp.dir.createDirPath(io, "project");
    try tmp.dir.writeFile(io, .{ .sub_path = "project/anchor.txt", .data = "replacement inode" });
    const anchored_path = try std.fs.path.join(temp, &.{ project, "anchor.txt" });
    const anchored = try tools.execute(temp, .{ .read_file = .{ .path = anchored_path } }, &cancel);
    try std.testing.expectEqualStrings("original inode", j.string(j.get(try j.parse(temp, anchored.text), "content")).?);
    _ = try tools.execute(temp, .{ .write_file = .{ .path = anchored_path, .content = "updated", .overwrite = true } }, &cancel);
    try std.testing.expectEqualStrings("updated", (try root.read(temp, "anchor.txt", 0, 100)).data);
    const replacement = try tools.execute(temp, .{ .read_file = .{ .path = "../project/anchor.txt" } }, &cancel);
    try std.testing.expectEqualStrings("replacement inode", j.string(j.get(try j.parse(temp, replacement.text), "content")).?);
}
test "migrated text read guards prepare and execute" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "project/.thin");
    try tmp.dir.createDirPath(io, "stage");
    try tmp.dir.writeFile(io, .{ .sub_path = "auth.json", .data = "public sibling" });
    try tmp.dir.writeFile(io, .{ .sub_path = "stage/auth.json", .data = "synthetic private auth" });
    try tmp.dir.writeFile(io, .{ .sub_path = "project/.thin/settings.json", .data = "synthetic settings" });
    var buffer: [4096]u8 = undefined;
    const home = buffer[0..try tmp.dir.realPath(io, &buffer)];
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    var root = try fs.Root.open(a, io, try std.fs.path.join(temp, &.{ home, "project" }));
    defer root.deinit();
    var store = mem.Store.init(&root);
    var tools = t.Tools{ .root = &root, .memory = &store, .config = &configuration, .environment = undefined, .auth_path = try std.fs.path.join(temp, &.{ home, "stage/auth.json" }) };
    const executor = tools.executor();
    var cancel: p.Cancellation = .{};
    // Before migration this points at public data. A preparation is not a lease
    // on that pathname, nor authority to read a different file after migration.
    const pending = try executor.prepare_fn(executor.context, temp, .{ .id = "before-move", .name = "read_file", .arguments = "{\"path\":\"../auth.json\"}" });
    const pending_write = try executor.prepare_fn(executor.context, temp, .{ .id = "before-move", .name = "write_file", .arguments = "{\"path\":\"../auth.json\",\"content\":\"forbidden\",\"overwrite\":true}" });
    try tmp.dir.rename("project", tmp.dir, "stage/project", io);
    try std.testing.expectError(error.ProtectedAuthFile, executor.execute_fn(executor.context, temp, pending_write, &cancel));
    // A new absolute spelling after a rename must not bypass protected
    // directories, even if a write would create their first child.
    for ([_][]const u8{ "memory", "mem", "sessions", "logs" }, [_]anyerror{ error.UseMemoryTool, error.UseMemoryTool, error.ProtectedSessionFile, error.ProtectedSessionFile }) |name, denied| {
        const target = try std.fs.path.join(temp, &.{ home, "stage/project/.thin", name, "new/file" });
        try std.testing.expectError(denied, tools.execute(temp, .{ .write_file = .{ .path = target, .content = "forbidden" } }, &cancel));
        try std.testing.expectError(error.FileNotFound, root.dir.statFile(io, try std.fs.path.join(temp, &.{ ".thin", name }), .{}));
    }
    try std.testing.expectError(error.ProtectedAuthFile, executor.execute_fn(executor.context, temp, pending, &cancel));
    for ([_][]const u8{ "../auth.json", "./../auth.json", tools.auth_path.? }) |path| {
        const args = try std.json.Stringify.valueAlloc(temp, .{ .path = path }, .{});
        const prepared = try executor.prepare_fn(executor.context, temp, .{ .id = "migrated-auth", .name = "read_file", .arguments = args });
        try std.testing.expectError(error.ProtectedAuthFile, executor.execute_fn(executor.context, temp, prepared, &cancel));
        try std.testing.expectError(error.ProtectedAuthFile, tools.execute(temp, .{ .read_file = .{ .path = path } }, &cancel));
    }
    const moved_settings = try std.fs.path.join(temp, &.{ home, "stage/project/.thin/settings.json" });
    for ([_][]const u8{ ".thin/settings.json", "../project/.thin/settings.json", moved_settings }) |path| {
        const args = try std.json.Stringify.valueAlloc(temp, .{ .path = path }, .{});
        const prepared = try executor.prepare_fn(executor.context, temp, .{ .id = "migrated-settings", .name = "read_file", .arguments = args });
        try std.testing.expectError(error.ProtectedSettingsFile, executor.execute_fn(executor.context, temp, prepared, &cancel));
        try std.testing.expectError(error.ProtectedSettingsFile, tools.execute(temp, .{ .read_file = .{ .path = path } }, &cancel));
    }
    // Descriptor identity denies hardlink aliases without reading protected contents.
    try std.testing.expectEqual(@as(c_int, 0), std.c.linkat(tmp.dir.handle, "stage/auth.json", root.dir.handle, "auth-alias.txt", 0));
    try std.testing.expectEqual(@as(c_int, 0), std.c.linkat(root.dir.handle, ".thin/settings.json", root.dir.handle, "settings-alias.txt", 0));
    for ([_][]const u8{ "auth-alias.txt", "settings-alias.txt" }, [_]anyerror{ error.ProtectedAuthFile, error.ProtectedSettingsFile }) |path, expected| {
        const args = try std.json.Stringify.valueAlloc(temp, .{ .path = path }, .{});
        const prepared = try executor.prepare_fn(executor.context, temp, .{ .id = "identity", .name = "read_file", .arguments = args });
        try std.testing.expectError(expected, executor.execute_fn(executor.context, temp, prepared, &cancel));
        try std.testing.expectError(expected, tools.execute(temp, .{ .read_file = .{ .path = path } }, &cancel));
        try std.testing.expectError(expected, tools.execute(temp, .{ .write_file = .{ .path = path, .content = "forbidden", .overwrite = true } }, &cancel));
        try std.testing.expectError(expected, tools.execute(temp, .{ .edit_file = .{ .path = path, .edits = &.{.{ .old_text = "synthetic", .new_text = "forbidden" }} } }, &cancel));
    }
}
test "missing batch reads defer and recheck protection" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    var root = try fs.Root.open(a, io, buffer[0..try tmp.dir.realPath(io, &buffer)]);
    defer root.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    var store = mem.Store.init(&root);
    var tools = t.Tools{ .root = &root, .memory = &store, .config = &configuration, .environment = undefined };
    const executor = tools.executor();
    var cancel: p.Cancellation = .{};
    const pending = try executor.prepare_fn(executor.context, temp, .{ .id = "missing-parent", .name = "read_file", .arguments = "{\"path\":\"new/output.txt\"}" });
    try tmp.dir.createDirPath(io, "new");
    _ = try tools.execute(temp, .{ .write_file = .{ .path = "new/output.txt", .content = "created by prior batch call" } }, &cancel);
    const result = try executor.execute_fn(executor.context, temp, pending, &cancel);
    try std.testing.expectEqualStrings("created by prior batch call", j.string(j.get(try j.parse(temp, result.text), "content")).?);
    const missing_leaf = try executor.prepare_fn(executor.context, temp, .{ .id = "missing-leaf", .name = "read_file", .arguments = "{\"path\":\"new/later.txt\"}" });
    try root.write("new/later.txt", "later", false);
    _ = try executor.execute_fn(executor.context, temp, missing_leaf, &cancel);
    // A prepared ordinary path is replaced by an alias to newly configured
    // fake auth. Execution must not rely on the earlier preparation check.
    const ordinary = try executor.prepare_fn(executor.context, temp, .{ .id = "replaced-leaf", .name = "read_file", .arguments = "{\"path\":\"new/output.txt\"}" });
    try root.write("fake-auth.json", "synthetic auth", false);
    tools.auth_path = try std.fs.path.join(temp, &.{ root.path, "fake-auth.json" });
    try std.testing.expectEqual(@as(c_int, 0), std.c.unlinkat(root.dir.handle, "new/output.txt", 0));
    try std.testing.expectEqual(@as(c_int, 0), std.c.linkat(root.dir.handle, "fake-auth.json", root.dir.handle, "new/output.txt", 0));
    try std.testing.expectError(error.ProtectedAuthFile, executor.execute_fn(executor.context, temp, ordinary, &cancel));
}
test "absolute read aliases anchor without folding symlink parents" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "project/.thin");
    try tmp.dir.createDirPath(io, "project/sub");
    var buffer: [4096]u8 = undefined;
    const home = buffer[0..try tmp.dir.realPath(io, &buffer)];
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    const project = try std.fs.path.join(temp, &.{ home, "project" });
    var root = try fs.Root.open(a, io, project);
    defer root.deinit();
    try root.write("anchor.txt", "original inode", false);
    try tmp.dir.rename("project", tmp.dir, "retired", io);
    try tmp.dir.createDirPath(io, "project");
    try tmp.dir.writeFile(io, .{ .sub_path = "project/anchor.txt", .data = "replacement inode" });
    var store = mem.Store.init(&root);
    var tools = t.Tools{ .root = &root, .memory = &store, .config = &configuration, .environment = undefined };
    const executor = tools.executor();
    var cancel: p.Cancellation = .{};
    for ([_][]const u8{ "/project/anchor.txt", "/./project/anchor.txt", "//project//./anchor.txt" }) |suffix| {
        const path = try std.fmt.allocPrint(temp, "{s}{s}", .{ home, suffix });
        const args = try std.json.Stringify.valueAlloc(temp, .{ .path = path }, .{});
        const prepared = try executor.prepare_fn(executor.context, temp, .{ .id = "launch-alias", .name = "read_file", .arguments = args });
        const result = try executor.execute_fn(executor.context, temp, prepared, &cancel);
        try std.testing.expectEqualStrings("original inode", j.string(j.get(try j.parse(temp, result.text), "content")).?);
        const direct = try tools.execute(temp, .{ .read_file = .{ .path = path } }, &cancel);
        try std.testing.expectEqualStrings(result.text, direct.text);
    }
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlinkat("sub", root.dir.handle, "link"));
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlinkat("project", tmp.dir.handle, "outer-link"));
    for ([_][]const u8{
        "link/../anchor.txt",
        try std.fmt.allocPrint(temp, "{s}/./project/link/../anchor.txt", .{home}),
        try std.fmt.allocPrint(temp, "{s}/outer-link/../project/anchor.txt", .{home}),
    }) |path| {
        const args = try std.json.Stringify.valueAlloc(temp, .{ .path = path }, .{});
        const prepared = try executor.prepare_fn(executor.context, temp, .{ .id = "link-parent", .name = "read_file", .arguments = args });
        try std.testing.expectError(error.NotDir, executor.execute_fn(executor.context, temp, prepared, &cancel));
        try std.testing.expectError(error.NotDir, tools.execute(temp, .{ .read_file = .{ .path = path } }, &cancel));
    }
    // Settings remain protected even when the final file does not exist yet.
    const settings_alias = try std.fmt.allocPrint(temp, "{s}//./project/.thin/settings.json", .{home});
    const settings_args = try std.json.Stringify.valueAlloc(temp, .{ .path = settings_alias }, .{});
    const settings_prepared = try executor.prepare_fn(executor.context, temp, .{ .id = "settings-alias", .name = "read_file", .arguments = settings_args });
    try std.testing.expectError(error.ProtectedSettingsFile, executor.execute_fn(executor.context, temp, settings_prepared, &cancel));
    try std.testing.expectError(error.ProtectedSettingsFile, tools.execute(temp, .{ .read_file = .{ .path = settings_alias } }, &cancel));
}
test "actual file and command tool results preserve UTF8 and exact continuation offsets" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buffer);
    var root = try fs.Root.open(a, io, buffer[0..n]);
    defer root.deinit();
    var store = mem.Store.init(&root);
    var environment = std.process.Environ.Map.init(a);
    defer environment.deinit();

    // 固定 PATH，使命令结果不受宿主环境影响。
    try environment.put("PATH", "/usr/bin:/bin");
    var tools = t.Tools{ .root = &root, .memory = &store, .config = &configuration, .environment = &environment };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();

    var cancel = p.Cancellation{};

    // 文件内容为 a(1 字节) 中(3 字节) 文(3 字节) z(1 字节)；offset=1、limit=4 恰好读出「中」，next_offset 指向下一个字符起点。
    try root.write("text", "a中文z", false);
    const read = try tools.execute(temp, .{ .read_file = .{ .path = "text", .offset = 1, .limit = 4 } }, &cancel);
    const value = try j.parse(temp, read.text);
    try std.testing.expectEqualStrings("中", j.string(j.get(value, "content")).?);
    try std.testing.expectEqual(@as(?u64, 3), j.uint(j.get(value, "bytes_read")));
    try std.testing.expectEqual(@as(?u64, 4), j.uint(j.get(value, "next_offset")));

    // Every interior byte of a four-byte character gives the same true range.
    try root.write("wide", "a😀中z", false);
    for (2..5) |inside| {
        const aligned = try tools.execute(temp, .{ .read_file = .{ .path = "wide", .offset = inside, .limit = 4 } }, &cancel);
        const aligned_value = try j.parse(temp, aligned.text);
        try std.testing.expectEqualStrings("😀", j.string(j.get(aligned_value, "content")).?);
        try std.testing.expectEqual(@as(?u64, 1), j.uint(j.get(aligned_value, "offset")));
        try std.testing.expectEqual(@as(?u64, 4), j.uint(j.get(aligned_value, "bytes_read")));
        const next = j.uint(j.get(aligned_value, "next_offset")).?;
        try std.testing.expectEqual(@as(u64, 5), next);
        try std.testing.expect(aligned.truncated and aligned.file_stats.?.partial);
        const tail = try tools.execute(temp, .{ .read_file = .{ .path = "wide", .offset = next, .limit = 4 } }, &cancel);
        const tail_value = try j.parse(temp, tail.text);
        try std.testing.expectEqualStrings("中z", j.string(j.get(tail_value, "content")).?);
        try std.testing.expectEqual(@as(?u64, 9), j.uint(j.get(tail_value, "next_offset")));
        try std.testing.expect(!tail.truncated);
    }
    // Reporting [partial] must also use the actual range, not the input offset.
    try root.write("first", "中😀a", false);
    const full = try tools.execute(temp, .{ .read_file = .{ .path = "first", .offset = 1, .limit = 64 } }, &cancel);
    const full_value = try j.parse(temp, full.text);
    try std.testing.expectEqualStrings("中😀a", j.string(j.get(full_value, "content")).?);
    try std.testing.expectEqual(@as(?u64, 0), j.uint(j.get(full_value, "offset")));
    try std.testing.expectEqual(@as(?u64, 8), j.uint(j.get(full_value, "next_offset")));
    try std.testing.expect(!full.truncated and !full.file_stats.?.partial);

    // Test author explicitly approves this fixed, harmless local command.
    const command = try tools.execute(temp, .{ .bash = .{ .command = "printf '你好\\n'" } }, &cancel);
    try std.testing.expect(!command.is_error and !command.cleanup_failed);
    const result = try j.parse(temp, command.text);
    try std.testing.expectEqualStrings("你好\n", j.string(j.get(result, "stdout")).?);
    try std.testing.expectEqual(@as(?u64, 0), j.uint(j.get(result, "exit_code")));
}
test "mutating file and Memory tool allocation failures precede commits" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const Operation = enum { file_create, memory_create, memory_update, memory_delete };
    for ([_]Operation{ .file_create, .memory_create, .memory_update, .memory_delete }) |operation| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path: [4096]u8 = undefined;
        const n = try tmp.dir.realPath(io, &path);
        var root = try fs.Root.open(a, io, path[0..n]);
        defer root.deinit();
        var store = mem.Store.init(&root);
        var env = std.process.Environ.Map.init(a);
        defer env.deinit();
        var tools = t.Tools{ .root = &root, .memory = &store, .config = &configuration, .environment = &env };
        var setup = std.heap.ArenaAllocator.init(a);
        defer setup.deinit();
        const original: ?mem.Entry = if (operation == .memory_update or operation == .memory_delete)
            try store.create(setup.allocator(), "core", "old")
        else
            null;
        const revision = mem.revision(if (original) |entry| entry.content else "");
        const action: t.Action = switch (operation) {
            .file_create => .{ .write_file = .{ .path = "created.txt", .content = "new" } },
            .memory_create => .{ .memory = .{ .action = .write, .topic = "core", .content = "new" } },
            .memory_update => .{ .memory = .{ .action = .write, .topic = "core", .content = "new", .revision = &revision } },
            .memory_delete => .{ .memory = .{ .action = .delete, .topic = "core", .revision = &revision } },
        };
        var reached_success = false;
        for (0..256) |fail_index| {
            var attempt = std.heap.ArenaAllocator.init(a);
            defer attempt.deinit();
            var failing = std.testing.FailingAllocator.init(attempt.allocator(), .{ .fail_index = fail_index });
            var cancel = p.Cancellation{};
            const result = tools.execute(failing.allocator(), action, &cancel) catch |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                // 独立分配器读取实际状态，不能让失败注入遮住已经发生的提交。
                var check = std.heap.ArenaAllocator.init(a);
                defer check.deinit();
                switch (operation) {
                    .file_create => try std.testing.expectError(error.FileNotFound, root.read(check.allocator(), "created.txt", 0, 64)),
                    .memory_create => try std.testing.expectError(error.FileNotFound, store.read(check.allocator(), "core")),
                    .memory_update, .memory_delete => {
                        const current = try store.read(check.allocator(), "core");
                        try std.testing.expectEqualStrings("old", current.content);
                    },
                }
                continue;
            };
            try std.testing.expect(!result.is_error);
            const value = try j.parse(attempt.allocator(), result.text);
            if (operation == .file_create) {
                const current = try root.read(attempt.allocator(), "created.txt", 0, 64);
                try std.testing.expectEqualStrings("new", current.data);
                try std.testing.expectEqual(@as(?u64, 3), j.uint(j.get(value, "written_bytes")));
            } else if (operation == .memory_delete) {
                try std.testing.expectEqualStrings("core.md", j.string(j.get(value, "topic")).?);
                try std.testing.expectEqualStrings("deleted", j.string(j.get(value, "operation")).?);
                try std.testing.expectError(error.FileNotFound, store.read(attempt.allocator(), "core"));
            } else {
                const current = try store.read(attempt.allocator(), "core");
                try std.testing.expectEqualStrings("new", current.content);
                try std.testing.expectEqualStrings("core.md", j.string(j.get(value, "topic")).?);
                try std.testing.expectEqualStrings("written", j.string(j.get(value, "operation")).?);
            }
            reached_success = true;
            break;
        }
        try std.testing.expect(reached_success);
    }
}
test "tools classify high-risk commands without side effects and use ordinary command timeouts" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buffer);
    var root = try fs.Root.open(a, io, buffer[0..n]);
    defer root.deinit();
    var config = configuration;
    config.limits.command_timeout_ms = 500;
    var store = mem.Store.init(&root);
    var environment = std.process.Environ.Map.init(a);
    defer environment.deinit();
    var tools = t.Tools{ .root = &root, .memory = &store, .config = &config, .environment = &environment };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const executor = tools.executor();
    const write = try executor.prepare_fn(executor.context, alloc, .{
        .id = "memory",
        .name = "memory",
        .arguments = "{\"action\":\"write\",\"topic\":\"style\",\"content\":\"Prefer concise reports.\"}",
    });
    const action: *const t.Action = @ptrCast(@alignCast(write.payload));
    try std.testing.expectEqualStrings("style", action.memory.topic.?);
    try std.testing.expect(write.explicit_denial == null);
    try std.testing.expectError(error.FileNotFound, store.read(alloc, "style"));
    const list = try executor.prepare_fn(executor.context, alloc, .{ .id = "list", .name = "memory", .arguments = "{\"action\":\"list\"}" });
    try std.testing.expect(@as(*const t.Action, @ptrCast(@alignCast(list.payload))).memory.action == .list);
    for ([_]struct { args: []const u8, label: ?[]const u8 }{
        .{ .args = "{\"command\":\"printf hello\"}", .label = null },
        .{ .args = "{\"command\":\"rm -rf example\"}", .label = null },
        .{ .args = "{\"command\":\"find example -delete\"}", .label = null },
        .{ .args = "{\"command\":\"git clean -f -- build/generated\"}", .label = null },
        .{ .args = "{\"command\":\"rm -f .ssh/fixture-marker\"}", .label = "delete of a sensitive path" },
        .{ .args = "{\"command\":\"mkfs /dev/example\"}", .label = "filesystem format" },
    }) |case| {
        const prepared = try executor.prepare_fn(executor.context, alloc, .{
            .id = "risk",
            .name = "bash",
            .arguments = case.args,
        });
        const bash_action: *const t.Action = @ptrCast(@alignCast(prepared.payload));
        try std.testing.expect(bash_action.* == .bash);
        if (case.label) |label| {
            try std.testing.expect(std.mem.startsWith(u8, prepared.description, "$ "));
            try std.testing.expect(std.mem.indexOf(u8, prepared.description, "DANGEROUS") == null);
            try std.testing.expect(std.mem.indexOf(u8, prepared.explicit_denial.?, label) != null);
        } else {
            try std.testing.expect(prepared.explicit_denial == null);
        }
    }
    // Preparing a command with a visible side effect must not create the file.
    const marker = try executor.prepare_fn(executor.context, alloc, .{
        .id = "marker",
        .name = "bash",
        .arguments = "{\"command\":\"printf touched > prepare-only-marker\",\"timeout_ms\":5000}",
    });
    try std.testing.expectEqualStrings("printf touched > prepare-only-marker", @as(*const t.Action, @ptrCast(@alignCast(marker.payload))).bash.command);
    try std.testing.expect(marker.explicit_denial == null);
    try std.testing.expectError(error.FileNotFound, root.read(alloc, "prepare-only-marker", 0, 64));

    // 默认 500ms：命令阻塞 30s，必然超时，不依赖调度快慢。
    // 显式 60s：0.7s 命令正常完成；若参数被忽略，500ms 默认值仍会杀掉它，
    // 因此端到端语义不变，但不再赌 5 秒余量。
    for ([_]struct { command: []const u8, arguments: []const u8, timed_out: bool }{
        .{ .command = "printf started; /bin/sleep 30; printf ready", .arguments = "{\"command\":\"printf started; /bin/sleep 30; printf ready\"}", .timed_out = true },
        .{ .command = "printf started; /bin/sleep 0.7; printf ready", .arguments = "{\"command\":\"printf started; /bin/sleep 0.7; printf ready\",\"timeout_ms\":60000}", .timed_out = false },
    }) |case| {
        const prepared = try executor.prepare_fn(executor.context, alloc, .{
            .id = "command",
            .name = "bash",
            .arguments = case.arguments,
        });
        try std.testing.expectEqualStrings(case.command, @as(*const t.Action, @ptrCast(@alignCast(prepared.payload))).bash.command);
        try std.testing.expect(prepared.explicit_denial == null);
        // 每个用例使用独立 token，避免前一个用例的取消状态影响下一个。
        var cancel: p.Cancellation = .{};
        const result = try executor.execute_fn(executor.context, alloc, prepared, &cancel);
        const value = j.parse(alloc, result.text) catch |err| {
            // cleanup_failed 等失败路径返回纯文本而非 JSON；打印原文再失败。
            std.debug.print("bash tool result is not JSON (case timed_out={}): {s}\n", .{ case.timed_out, result.text });
            return err;
        };
        if (case.timed_out != j.get(value, "timed_out").?.bool)
            std.debug.print("bash timeout case failed: expected_timed_out={} text={s}\n", .{ case.timed_out, result.text });
        try std.testing.expectEqual(case.timed_out, j.get(value, "timed_out").?.bool);
        try std.testing.expect(!result.canceled and !result.cleanup_failed);
        try std.testing.expectEqual(case.timed_out, result.is_error);
        try std.testing.expectEqualStrings(if (case.timed_out) "started" else "startedready", j.string(j.get(value, "stdout")).?);
        try std.testing.expectEqual(false, j.get(value, "canceled").?.bool);
        if (!case.timed_out) try std.testing.expectEqual(@as(?u64, 0), j.uint(j.get(value, "exit_code")));
    }
    try std.testing.expectError(error.FileNotFound, root.read(alloc, "prepare-only-marker", 0, 64));
}

test "memory tools search and maintain one topic with version conflicts and no lost concurrent edits" {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(testing.io, &buf);
    var root = try fs.Root.open(a, testing.io, buf[0..n]);
    defer root.deinit();
    var store = mem.Store.init(&root);
    var other = mem.Store.init(&root);
    var tools = t.Tools{ .root = &root, .memory = &store, .config = &configuration, .environment = undefined };
    var cancel = p.Cancellation{};
    const Exec = struct {
        fn run(tool: *t.Tools, temp: std.mem.Allocator, token: *p.Cancellation, args: []const u8) ![]const u8 {
            const call = try t.parse(temp, "memory", args, configuration.limits);
            return (try tool.execute(temp, call, token)).text;
        }
    };
    _ = try Exec.run(&tools, a, &cancel,
        \\{"action":"write","topic":"project-build","content":"alpha"}
    );
    const read = try j.parse(a, try Exec.run(&tools, a, &cancel,
        \\{"action":"read","topic":"project-build.md"}
    ));
    const rev = j.string(j.get(read, "revision")).?;
    try testing.expectEqual(@as(usize, 32), rev.len);
    _ = try other.replace(a, "project-build", "alpha\nother");
    try testing.expectError(error.MemoryConflictReadAgain, Exec.run(&tools, a, &cancel,
        \\{"action":"write","topic":"project-build","content":"stale"}
    ));
    try testing.expectError(error.MemoryConflictReadAgain, tools.execute(a, .{ .memory = .{ .action = .delete, .topic = "project-build", .revision = rev } }, &cancel));
    _ = try Exec.run(&tools, a, &cancel,
        \\{"action":"read","topic":"project-build"}
    );
    _ = try Exec.run(&tools, a, &cancel,
        \\{"action":"append","topic":"project-build","content":"beta"}
    );
    _ = try Exec.run(&tools, a, &cancel,
        \\{"action":"merge","topic":"project-build","content":"beta\ngamma\ngamma"}
    );
    _ = try Exec.run(&tools, a, &cancel,
        \\{"action":"update","topic":"project-build","old_text":"alpha","content":"latest","applies_when":"local","verified_by":"unit"}
    );
    try testing.expectEqualStrings("latest\nApplies when: local\nVerified by: unit\nother\nbeta\ngamma", (try store.readVisible(a, "project-build")).content);
    try testing.expectError(error.AmbiguousMemoryUpdate, Exec.run(&tools, a, &cancel,
        \\{"action":"update","topic":"project-build","old_text":"a","content":"new"}
    ));
    const results = try Exec.run(&tools, a, &cancel,
        \\{"action":"search","query":"gamma","limit":1}
    );
    try testing.expect(std.mem.find(u8, results, "project-build.md") != null);
    const stats = try Exec.run(&tools, a, &cancel,
        \\{"action":"stats"}
    );
    try testing.expectEqual(@as(?u64, 1), j.uint(j.get(try j.parse(a, stats), "active")));
    try testing.expectError(error.InvalidMemoryArguments, Exec.run(&tools, a, &cancel,
        \\{"action":"search","query":"test","topic":"core"}
    ));
    try testing.expectError(error.ReadMemoryBeforeReplacing, Exec.run(&tools, a, &cancel,
        \\{"action":"delete","topic":"project-build"}
    ));
}
