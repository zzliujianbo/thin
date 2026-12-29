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
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    const config: cfg.Config = .{ .provider = .{ .base_url = "http://127.0.0.1" }, .model = .{ .name = "fake", .context_tokens = 10000 } };
    var tools: Tools = .{ .root = &sandbox.root, .memory = undefined, .config = &config, .environment = undefined };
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
test "reading a page keeps the full digest only for the same version" {
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    const config: cfg.Config = .{ .provider = .{ .base_url = "http://127.0.0.1" }, .model = .{ .name = "fake", .context_tokens = 10000 } };
    var tools: Tools = .{ .root = &sandbox.root, .memory = undefined, .config = &config, .environment = undefined };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cancel: p.Cancellation = .{};
    const key = try FileVersions.keyFor(a, &sandbox.root, "page");
    try sandbox.root.write("page", "before", false);
    _ = try tools.execute(a, .{ .read_file = .{ .path = "page" } }, &cancel);
    const full = tools.versions.find(key).?.version.?.digest.?;
    const page = Action{ .read_file = .{ .path = "./page", .offset = 1, .limit = 2 } };
    _ = try tools.execute(a, page, &cancel);
    try std.testing.expectEqual(full, tools.versions.find(key).?.version.?.digest.?);
    try sandbox.root.write("page", "revised", true);
    _ = try tools.execute(a, page, &cancel);
    try std.testing.expect(tools.versions.find(key).?.version.?.digest == null);
}

test "prepare reports the one file a write or edit will change" {
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    const config: cfg.Config = .{ .provider = .{ .base_url = "http://127.0.0.1" }, .model = .{ .name = "fake", .context_tokens = 10000 } };
    var tools: Tools = .{ .root = &sandbox.root, .memory = undefined, .config = &config, .environment = undefined };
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
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    const config: cfg.Config = .{ .provider = .{ .base_url = "http://127.0.0.1" }, .model = .{ .name = "fake", .context_tokens = 10000 } };
    var tools: Tools = .{ .root = &sandbox.root, .memory = undefined, .config = &config, .environment = undefined };
    try std.testing.expectEqual(@as(c_int, 0), std.c.mkdirat(sandbox.root.dir.handle, ".thin", 0o700));
    try sandbox.root.writeMode(".thin/settings.json", "private", false, 0o600);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const absolute = try std.fs.path.join(a, &.{ sandbox.root.path, ".thin/./settings.json" });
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
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    const config: cfg.Config = .{ .provider = .{ .base_url = "http://127.0.0.1" }, .model = .{ .name = "fake", .context_tokens = 10000 } };
    var tools: Tools = .{ .root = &sandbox.root, .memory = undefined, .config = &config, .environment = undefined };
    var cancel: p.Cancellation = .{};

    var missing = (try Tools.previewWrite(&tools, std.testing.allocator, "missing.txt", &cancel)).?;
    defer missing.deinit();
    try std.testing.expectEqual(@as(usize, 0), missing.lines.len);
    try std.testing.expectError(error.FileNotFound, sandbox.root.readBinary(std.testing.allocator, "missing.txt", 1));

    try sandbox.root.writeMode("existing.txt", "old\ncontent", false, 0o600);
    const before = try sandbox.root.dir.statFile(io, "existing.txt", .{});
    var baseline = (try Tools.previewWrite(&tools, std.testing.allocator, "existing.txt", &cancel)).?;
    defer baseline.deinit();
    try std.testing.expectEqual(@as(usize, 2), baseline.lines.len);
    const after = try sandbox.root.dir.statFile(io, "existing.txt", .{});
    try std.testing.expectEqual(before.size, after.size);
    try std.testing.expectEqualDeep(before.mtime, after.mtime);

    cancel.cancel();
    try std.testing.expect((try Tools.previewWrite(&tools, std.testing.allocator, "existing.txt", &cancel)) == null);
    var active: p.Cancellation = .{};
    try std.testing.expectError(error.ProtectedSettingsFile, Tools.previewWrite(&tools, std.testing.allocator, ".thin/settings.json", &active));
    try std.testing.expectEqual(@as(c_int, 0), std.c.mkdirat(sandbox.root.dir.handle, ".thin", 0o700));
    try sandbox.root.writeMode(".thin/settings.json", "private", false, 0o600);
    try std.testing.expectEqual(@as(c_int, 0), std.c.linkat(sandbox.root.dir.handle, ".thin/settings.json", sandbox.root.dir.handle, "settings-alias.txt", 0));
    try std.testing.expectError(error.ProtectedSettingsFile, sandbox.root.readBinaryGuarded(std.testing.allocator, "settings-alias.txt", 1024, tools.fileGuard(.read)));
    try std.testing.expect((try Tools.previewWrite(&tools, std.testing.allocator, "settings-alias.txt", &active)) == null);
}
test "dangerous bash is marked for explicit approval and ordinary bash is not" {
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    const config: cfg.Config = .{ .provider = .{ .base_url = "http://127.0.0.1" }, .model = .{ .name = "fake", .context_tokens = 10000 } };
    var tools: Tools = .{ .root = &sandbox.root, .memory = undefined, .config = &config, .environment = undefined };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const dangerous = try Tools.prepare(&tools, a, .{ .id = "d", .name = "bash", .arguments = "{\"command\":\"rm -f .ssh/fixture-marker\"}" });
    try std.testing.expect(dangerous.explicit_denial != null);
    try std.testing.expect(std.mem.indexOf(u8, dangerous.explicit_denial.?, "sensitive") != null);
    try std.testing.expect(std.mem.indexOf(u8, dangerous.explicit_denial.?, "explicit user allow each time") != null);
    try std.testing.expect(std.mem.indexOf(u8, dangerous.description, "$ rm -f .ssh/fixture-marker") != null);
    try std.testing.expect(std.mem.indexOf(u8, dangerous.description, "DANGEROUS") == null);

    const padding: [600]u8 = @splat('x');
    const script = "  printf '%s' \"$BASH_EXECUTION_STRING\" > .ssh/fixture\n\t# " ++ &padding ++ "中文" ++ "\n";
    const args = try std.json.Stringify.valueAlloc(a, .{ .command = script }, .{});
    const prepared = try Tools.prepare(&tools, a, .{ .id = "approval", .name = "bash", .arguments = args });
    try std.testing.expect(prepared.explicit_denial != null);
    try std.testing.expectEqualStrings("$ " ++ script, prepared.description);
    try std.testing.expectEqualStrings(script, prepared.command.?);

    const safe = try Tools.prepare(&tools, a, .{ .id = "s", .name = "bash", .arguments = "{\"command\":\"rm -rf build\"}" });
    try std.testing.expect(safe.explicit_denial == null);
    try std.testing.expect(std.mem.indexOf(u8, safe.description, "DANGEROUS") == null);
}

fn appliedPreview(before: []const u8, edit: EditFile, guard: ?DiagnosticPathGuard) !?observations.Edit {
    const applied = try text_edit.applyObserved(std.testing.allocator, before, edit.edits, null);
    defer std.testing.allocator.free(applied.bytes);
    return editPreview(edit, applied, guard);
}

test "tool activity preview uses a changed pair and rejects unsafe material" {
    const t = std.testing;
    var ctx: u8 = 0;
    const guard: DiagnosticPathGuard = .{ .context = &ctx, .contains_fn = struct {
        fn contains(_: *anyopaque, value: []const u8) bool {
            return std.mem.find(u8, value, "opaque-value") != null;
        }
    }.contains };
    var edit: EditFile = .{ .path = "src/main.zig", .edits = &.{.{
        .old_text = "common\nconst col = bytes.len;\nend\n",
        .new_text = "common\nconst col = width(bytes);\nend\n",
    }} };
    const before = edit.edits[0].old_text;
    try t.expect(try appliedPreview(before, edit, null) == null);
    const pair = (try appliedPreview(before, edit, guard)).?;
    try t.expectEqualStrings("const col = bytes.len;", pair.before.slice());
    try t.expectEqualStrings("const col = width(bytes);", pair.after.slice());
    edit.path = ".env.local";
    try t.expect(try appliedPreview(before, edit, guard) == null);
    edit.path = "src/main.zig";
    const oversized: [161]u8 = @splat('a');
    for ([_][]const u8{ "opaque-value", "password = x", "\x1b[2J", &oversized, "sk-test", "Authorization: x", "https://name:pass@example", "0123456789abcdef0123456789abcdef" }) |bad| {
        const edits = [_]text_edit.Edit{.{ .old_text = "ok", .new_text = bad }};
        try t.expect(try appliedPreview("ok", .{ .path = edit.path, .edits = &edits }, guard) == null);
    }
    // The credential label can be outside the submitted fragment.
    edit.edits = &.{.{ .old_text = "apple", .new_text = "pear" }};
    try t.expect(try appliedPreview("password = apple", edit, guard) == null);
    try t.expect(try appliedPreview("apple@example", edit, guard) == null);
    edit.edits = &.{
        .{ .old_text = "last", .new_text = "later" },
        .{ .old_text = "first", .new_text = "earlier" },
    };
    const ordered = (try appliedPreview("first\nlast", edit, guard)).?;
    try t.expectEqualStrings("first", ordered.before.slice());
    try t.expectEqualStrings("earlier", ordered.after.slice());
    const appended = observations.Edit.firstChange("a", "a\nb").?;
    try t.expectEqualStrings("", appended.before.slice());
    try t.expectEqualStrings("b", appended.after.slice());
    const inserted = observations.Edit.firstChange("a\nb\n", "a\n中文\nb\n").?;
    try t.expectEqualStrings("", inserted.before.slice());
    try t.expectEqualStrings("中文", inserted.after.slice());
    const deleted = observations.Edit.firstChange("a\nb\nc", "a\nc").?;
    try t.expectEqualStrings("b", deleted.before.slice());
    try t.expectEqualStrings("", deleted.after.slice());
}

test "tool activity search counts only direct line-oriented results" {
    const t = std.testing;
    try t.expectEqual(@as(?u64, 2), observations.searchLines("rg -n 'hello world' src", "a\nb\n"));
    try t.expectEqual(@as(?u64, 1), observations.searchLines("/usr/bin/grep -rin foo .", "last"));
    for ([_][]const u8{ "rg -c foo", "rg '-c' foo", "grep foo *", "rg --files", "grep -A3 x", "rg x | head", "grep foo; echo", "cat file", "rg -l a", "rg -o a" }) |cmd| {
        try t.expect(observations.searchLines(cmd, "something") == null);
    }
}
