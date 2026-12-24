test "approval denial is typed and never exposes the private rationale as an error" {
    const denied = r.Execution{ .text = "AccessDenied", .is_error = true, .denied = true };
    try std.testing.expectEqual(Outcome.denied, Completion.fromExecution(denied).outcome);
    try std.testing.expect((try failureReason(std.testing.allocator, .read, denied)) == null);
    try std.testing.expectEqual(Outcome.failed, Completion.fromExecution(.{ .text = denied.text, .is_error = true }).outcome);
}
test "steering skip requires the exact unstarted host result and produces no failure reason" {
    const body = "Skipped: superseded by steering before this call started; not executed.";
    const skipped: r.Execution = .{ .text = body, .is_error = true };
    try std.testing.expectEqual(.skipped, Completion.fromExecution(skipped).outcome);
    try std.testing.expect(try failureReason(std.testing.allocator, .write, skipped) == null);
    for ([_]r.Execution{
        .{ .text = body, .is_error = true, .truncated = true },
        .{ .text = body, .is_error = true, .duration_ms = 0 },
        .{ .text = body, .is_error = true, .cleanup_failed = true },
        .{ .text = body ++ " private", .is_error = true },
    }) |result| try std.testing.expectEqual(.failed, Completion.fromExecution(result).outcome);
    try std.testing.expectEqual(.success, Completion.fromExecution(.{ .text = body }).outcome);
    try std.testing.expectEqual(.canceled, Completion.fromExecution(.{ .text = body, .is_error = true, .canceled = true }).outcome);
    try std.testing.expectEqual(.denied, Completion.fromExecution(.{ .text = body, .is_error = true, .denied = true }).outcome);
}
test "tool diagnostics recover only complete interruptions with or without parent cancellation" {
    const before = "Not executed: execution ended before this call started.";
    const after = "Result unavailable after execution started: this call may have run. Existing side effects are not rolled back.";
    for ([_]bool{ false, true }) |canceled| {
        for ([_][]const u8{ before, after }, [_]Outcome{ .not_started, .unknown }) |body, expected| {
            const result: r.Execution = .{ .text = body, .is_error = true, .canceled = canceled };
            const completion = Completion.fromExecution(result);
            try std.testing.expectEqual(expected, completion.outcome);
            try std.testing.expect(completion.file_stats == null and completion.duration_ms == null);
            try std.testing.expect(try failureReason(std.testing.allocator, .write, result) == null);
        }
    }
    try std.testing.expectEqual(.not_started, Completion.fromExecution(.{ .text = "Canceled before execution", .is_error = true, .canceled = true, .duration_ms = 1 }).outcome);
    try std.testing.expectEqual(.canceled, Completion.fromExecution(.{ .text = "Canceled", .is_error = true, .canceled = true }).outcome);
    try std.testing.expectEqual(.denied, Completion.fromExecution(.{ .text = before, .is_error = true, .denied = true }).outcome);
    try std.testing.expectEqual(.success, Completion.fromExecution(.{ .text = after }).outcome);
    for ([_]r.Execution{
        .{ .text = after ++ " unrelated", .is_error = true },
        .{ .text = before, .is_error = true, .duration_ms = 0 },
        .{ .text = after, .is_error = true, .truncated = true },
        .{ .text = after, .is_error = true, .canceled = true, .cleanup_failed = true },
    }) |result| try std.testing.expectEqual(.failed, Completion.fromExecution(result).outcome);
}

test "tool diagnostics retain a large file call path only after validating all arguments" {
    const a = std.testing.allocator;
    const content = try a.alloc(u8, 70 * 1024);
    defer a.free(content);
    @memset(content, 'x');
    const wire = try std.mem.concat(a, u8, &.{ "{\"content\":\"", content, "\",\"path\":\"docs/\\u6587.md\"}" });
    defer a.free(wire);
    var buffer: [1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    const call = try Call.init(fixed.allocator(), "write_file", wire);
    defer call.deinit(fixed.allocator());
    try std.testing.expectEqualStrings("docs/文.md", call.detail.?);
    try std.testing.expect(!call.truncated);
    const incomplete = try Call.init(a, "write_file", wire[0 .. wire.len - 1]);
    defer incomplete.deinit(a);
    try std.testing.expect(incomplete.detail == null);
    const duplicate = try std.mem.concat(a, u8, &.{ wire[0 .. wire.len - 1], ",\"path\":\"other\"}" });
    defer a.free(duplicate);
    const invalid = try Call.init(a, "write_file", duplicate);
    defer invalid.deinit(a);
    try std.testing.expect(invalid.detail == null);
}

test "tool diagnostics never copy exception prose or output as a management error" {
    const a = std.testing.allocator;
    try std.testing.expectEqualStrings("invalid log offset", (try managementFailure(a, .background, .{ .is_error = true, .text = "{\"error\":\"invalid log offset\",\"id\":\"abc-1\"}" })).?);
    try std.testing.expectEqualStrings("startup timed out", (try managementFailure(a, .startup, .{ .is_error = true, .text = "{\"state\":\"failed\",\"reason\":\"startup timed out\",\"id\":\"ab-0\"}" })).?);
    try std.testing.expectEqualStrings("unsupported reasoning level", (try managementFailure(a, .subtask, .{ .is_error = true, .text = "{\"code\":\"UnsupportedReasoningEffort\",\"error\":\"private\",\"hint\":\"private\"}" })).?);
    for ([_][]const u8{
        "UnknownSubagentId\nprivate",
        "arbitrary_schema_error",
        "{\"error\":\"private\"}",
        "{\"error\":\"unknown background id\",\"id\":\"abc-1\",\"stdout\":\"private\"}",
        "{\"error\":\"unknown background id\",\"id\":\"bad id\"}",
        "{\"report\":\"private\",\"reason\":\"UnknownSubagentId\"}",
        "{\"code\":\"UnsupportedReasoningEffort\",\"error\":true,\"hint\":1}",
        "{\"state\":\"failed\",\"reason\":\"private\",\"id\":\"abc-1\"}",
    }) |body| {
        try std.testing.expect(try managementFailure(a, .background, .{ .is_error = true, .text = body }) == null);
        try std.testing.expect(try managementFailure(a, .subtask, .{ .is_error = true, .text = body }) == null);
        try std.testing.expect(try managementFailure(a, .startup, .{ .is_error = true, .text = body }) == null);
    }
}

test "file failure captions preserve bare typed errors without printing arbitrary bodies" {
    const a = std.testing.allocator;
    const missing = (try failureReason(a, .read, .{ .text = "FileNotFound", .is_error = true })).?;
    defer a.free(missing);
    try std.testing.expectEqualStrings("FileNotFound", missing);
    const denied = (try failureReason(a, .read, .{ .text = "AccessDenied", .is_error = true })).?;
    defer a.free(denied);
    try std.testing.expectEqualStrings("AccessDenied", denied);
    const unknown = (try failureReason(a, .read, .{ .text = "UnknownCode", .is_error = true })).?;
    defer a.free(unknown);
    try std.testing.expectEqualStrings("UnknownCode", unknown);
    const oversized: [1024]u8 = @splat('x');
    for ([_][]const u8{ "\x1b[2JUnknownCode\nprivate-body", "{\"path\":\"private args\"}", "{\"operation\":\"read\",\"error\":\"bad data\",\"path\":\"x\"}", "{\"operation\":\"other\",\"error\":\"ReadFailed\",\"path\":\"private\"}", "{\"operation\":\"read\",\"error\":\"ReadFailed\",\"path\":\"x\",\"content\":\"private\"}", "{\"operation\":0,\"error\":\"ReadFailed\",\"path\":\"x\"}", "{\"operation\":\"read\",\"error\":\"ReadFailed\",\"path\":[120]}", "{\"operation\":\"read\",\"error\":\"ReadFailed\",\"path\":\"x\",\"path\":\"y\"}", "{" ++ oversized }) |body| {
        const safe = (try failureReason(a, .read, .{ .text = body, .is_error = true })).?;
        defer a.free(safe);
        try std.testing.expectEqualStrings("file operation failed", safe);
    }
    try std.testing.expect((try failureReason(a, .read, .{ .text = "FileNotFound" })) == null);
    try std.testing.expect((try failureReason(a, .read, .{ .text = "FileNotFound", .is_error = true, .canceled = true })) == null);
}
test "ambiguous edit captions preserve legacy errors and validate bounded match locations" {
    const a = std.testing.allocator;
    const base = "{\"error\":\"AmbiguousEdit\",\"operation\":\"edit\",\"path\":\"a.md\"";
    const legacy = (try fileReason(a, base ++ "}")).?;
    defer a.free(legacy);
    try std.testing.expectEqualStrings("AmbiguousEdit: edit a.md", legacy);
    const capped_reason = (try fileReason(a, base ++ ",\"edit_index\":1,\"match_count\":42,\"match_lines\":[1,2,3,4,5,6,7,8]}")).?;
    defer a.free(capped_reason);
    try std.testing.expectEqualStrings("AmbiguousEdit: edit #1, 42 matches (lines 1, 2, 3, 4, 5, 6, 7, 8, …). Add more context. a.md", capped_reason);
    for ([_][]const u8{
        base ++ ",\"edit_index\":1}",
        base ++ ",\"edit_index\":0,\"match_count\":2,\"match_lines\":[1,2]}",
        base ++ ",\"edit_index\":1,\"match_count\":2,\"match_lines\":[2,1]}",
        base ++ ",\"edit_index\":1,\"match_count\":1,\"match_lines\":[1]}",
        base ++ ",\"edit_index\":1,\"match_count\":3,\"match_lines\":[1,2]}",
        "{\"error\":\"ReadFailed\",\"operation\":\"read\",\"path\":\"a.md\",\"edit_index\":1,\"match_count\":2,\"match_lines\":[1,2]}",
    }) |wire| {
        const reason = (try fileReason(a, wire)).?;
        defer a.free(reason);
        try std.testing.expectEqualStrings("file operation failed", reason);
    }
}
test "file failure captions bound and sanitize even a hostile saved envelope" {
    const a = std.testing.allocator;
    const suffix: [140][3]u8 = @splat("文".*);
    const raw_path = try std.mem.concat(a, u8, &.{ "foo\x1b\r\n\t\u{202e}", std.mem.asBytes(&suffix) });
    defer a.free(raw_path);
    const wire = try std.json.Stringify.valueAlloc(a, .{ .operation = "read", .@"error" = "ReadFailed", .path = raw_path }, .{});
    defer a.free(wire);
    for ([_]Kind{ .read, .edit, .write, .image }) |kind| {
        const reason = (try failureReason(a, kind, .{ .text = wire, .is_error = true })).?;
        defer a.free(reason);
        try std.testing.expect(std.mem.startsWith(u8, reason, "ReadFailed: read foo�  �"));
        try std.testing.expect(std.mem.endsWith(u8, reason, "…"));
        try std.testing.expect(std.unicode.utf8ValidateSlice(reason));
        try std.testing.expect(reason.len <= "ReadFailed: read ".len + file_diagnostic.max_path_bytes + "…".len);
    }
}
test "typed tool fields keep unknown targets safe and preserve clipping provenance" {
    const a = std.testing.allocator;
    const missing = try Call.fromFields(a, "write_file", .{});
    defer missing.deinit(a);
    try std.testing.expect(missing.kind == .write and missing.detail == null);
    const path = try Call.fromFields(a, "read_file", .{ .path = .{ .text = "中文\x1b[2J\nfile", .truncated = true } });
    defer path.deinit(a);
    try std.testing.expect(path.truncated and path.kind == .read);
    try std.testing.expect(std.mem.findScalar(u8, path.detail.?, '\x1b') == null);
    try std.testing.expect(std.mem.findScalar(u8, path.detail.?, '\n') == null);
    const command = try Call.fromFields(a, "bash", .{ .path = .{ .text = "wrong" }, .command = .{ .text = "echo hello" } });
    defer command.deinit(a);
    try std.testing.expectEqualStrings("echo hello", command.detail.?);
    const action = try Call.fromFields(a, "memory", .{ .action = .{ .text = "write" } });
    defer action.deinit(a);
    try std.testing.expectEqualStrings("write", action.detail.?);
    const topic = try Call.fromFields(a, "memory", .{ .action = .{ .text = "read" }, .topic = .{ .text = "core" } });
    defer topic.deinit(a);
    try std.testing.expectEqualStrings("read core.md", topic.detail.?);
    const suffixed = try Call.fromFields(a, "memory", .{ .action = .{ .text = "write" }, .topic = .{ .text = "core.md" } });
    defer suffixed.deinit(a);
    try std.testing.expectEqualStrings("write core.md", suffixed.detail.?);
    const cut = try Call.fromFields(a, "memory", .{ .action = .{ .text = "read" }, .topic = .{ .text = "cut", .truncated = true } });
    defer cut.deinit(a);
    try std.testing.expect(cut.truncated and std.mem.eql(u8, cut.detail.?, "read cut"));
    const invalid = try Call.fromFields(a, "memory", .{ .action = .{ .text = "write", .truncated = true }, .topic = .{ .text = "hidden" } });
    defer invalid.deinit(a);
    try std.testing.expect(invalid.detail == null);
}
test "image and unknown calls expose only their bounded display target" {
    const a = std.testing.allocator;
    try std.testing.expectEqual(Kind.image, Kind.fromName("read_image"));
    const image = try Call.init(a, "read_image", "{\"path\":\"shots/a.png\",\"question\":\"private question\"}");
    defer image.deinit(a);
    try std.testing.expectEqual(Kind.image, image.kind);
    try std.testing.expectEqualStrings("shots/a.png", image.detail.?);
    try std.testing.expect(image.name == null);
    const unknown = try Call.init(a, "frobnicate", "{\"command\":\"ls\",\"token\":\"secret\"}");
    defer unknown.deinit(a);
    try std.testing.expectEqual(Kind.other, unknown.kind);
    try std.testing.expectEqualStrings("frobnicate", unknown.name.?);
    try std.testing.expectEqualStrings("ls", unknown.detail.?);
    // Arbitrary argument values are never promoted to a caption.
    const bare = try Call.init(a, "frobnicate", "{\"token\":\"secret\"}");
    defer bare.deinit(a);
    try std.testing.expect(bare.detail == null);
    try std.testing.expectEqualStrings("frobnicate", bare.name.?);
    const typed = try Call.fromFields(a, "frobnicate", .{ .path = .{ .text = "x/y.png" } });
    defer typed.deinit(a);
    try std.testing.expectEqualStrings("frobnicate", typed.name.?);
    try std.testing.expectEqualStrings("x/y.png", typed.detail.?);
    const hostile = try Call.init(a, "bad\x1b[2J\nname", "");
    defer hostile.deinit(a);
    try std.testing.expect(std.mem.findScalar(u8, hostile.name.?, '\x1b') == null);
    try std.testing.expect(std.mem.findScalar(u8, hostile.name.?, '\n') == null);
}
test "edit call exposes only its path in canonical and typed fields" {
    const a = std.testing.allocator;
    const call = try Call.init(a, "edit_file", "{\"path\":\"source.zig\",\"edits\":[{\"old_text\":\"private-old\",\"new_text\":\"private-new\"}]}");
    defer call.deinit(a);
    try std.testing.expectEqual(Kind.edit, call.kind);
    try std.testing.expectEqualStrings("source.zig", call.detail.?);
    const typed = try Call.fromFields(a, "edit_file", .{ .path = .{ .text = "source.zig" } });
    defer typed.deinit(a);
    try std.testing.expectEqual(Kind.edit, typed.kind);
    try std.testing.expectEqualStrings("source.zig", typed.detail.?);
}
test "memory failures show only recognized codes and safe recovery hints" {
    const a = std.testing.allocator;
    for ([_]struct { []const u8, []const u8 }{
        .{ "ReadMemoryBeforeReplacing", "ReadMemoryBeforeReplacing · Topic exists. Run memory read and use its revision." },
        .{ "MemoryConflictReadAgain", "MemoryConflictReadAgain · Read again. Omit revision only for a new topic." },
        .{ "SensitiveMemoryMaterial", "SensitiveMemoryMaterial · Sensitive data blocked." },
        .{ "{\"error\":\"NoSpaceLeft\"}", "NoSpaceLeft" },
        .{ "AccessDenied", "AccessDenied" },
        .{ "PrivateNote", "memory operation failed" },
        .{ "BinaryFile\nprivate", "memory operation failed" },
        .{ "{\"error\":\"FileNotFound\",\"content\":\"private\"}", "memory operation failed" },
        .{ "{\"error\":\"private\"}", "memory operation failed" },
        .{ "{\"error\":[66,117,115,121]}", "memory operation failed" },
    }) |pair| {
        const label = (try failureReason(a, .memory, .{ .text = pair[0], .is_error = true })).?;
        defer a.free(label);
        try std.testing.expectEqualStrings(pair[1], label);
    }
    try std.testing.expect((try failureReason(a, .memory, .{ .text = "private" })) == null);
    try std.testing.expect((try failureReason(a, .memory, .{ .text = "Busy", .is_error = true, .canceled = true })) == null);
}

test "memory descriptions include known action and topic without bodies versions or styles" {
    const a = std.testing.allocator;
    for ([_][]const u8{ "read", "write", "delete" }) |action| {
        const args = try std.fmt.allocPrint(a, "{{\"action\":\"{s}\",\"topic\":\"core\",\"content\":\"private-body\",\"expected_version\":\"private-version\"}}", .{action});
        defer a.free(args);
        const call = try Call.init(a, "memory", args);
        defer call.deinit(a);
        const expected = try std.fmt.allocPrint(a, "{s} core.md", .{action});
        defer a.free(expected);
        try std.testing.expectEqualStrings(expected, call.detail.?);
        try std.testing.expect(!call.truncated);
    }
    const list = try Call.init(a, "memory", "{\"action\":\"list\"}");
    defer list.deinit(a);
    try std.testing.expectEqualStrings("list core/index", list.detail.?);
    const unsafe = try Call.init(a, "memory", "{\"action\":\"write\",\"topic\":\"topic\\u001b[2J\\nend\"}");
    defer unsafe.deinit(a);
    try std.testing.expect(std.mem.findScalar(u8, unsafe.detail.?, '\x1b') == null);
    try std.testing.expect(std.mem.findScalar(u8, unsafe.detail.?, '\n') == null);
    for ([_][]const u8{ "{\"action\":\"invented\"}", "{\"action\":\"read\",\"topic\":", "[]" }) |args| {
        const unknown = try Call.init(a, "memory", args);
        defer unknown.deinit(a);
        try std.testing.expect(unknown.detail == null);
    }
    const long_topic: [600]u8 = @splat('a');
    const long_args = try std.fmt.allocPrint(a, "{{\"action\":\"read\",\"topic\":\"{s}\"}}", .{long_topic[0..]});
    defer a.free(long_args);
    const long = try Call.init(a, "memory", long_args);
    defer long.deinit(a);
    try std.testing.expect(long.truncated and long.detail.?.len <= 512);
}
test "complete preview and canonical arguments use the same bounded caption policy" {
    const a = std.testing.allocator;
    const Case = struct { name: []const u8, json: []const u8, expected: ?[]const u8 };
    for ([_]Case{
        .{ .name = "memory", .json = "{\"action\":\"list\",\"topic\":\"ignored\",\"content\":\"private\"}", .expected = "list core/index" },
        .{ .name = "memory", .json = "{\"action\":\"write\",\"topic\":\"note\",\"content\":\"private\"}", .expected = "write note.md" },
        .{ .name = "unknown", .json = "{\"path\":\"ignored\",\"command\":\"one\\ntwo\"}", .expected = "one two" },
        .{ .name = "unknown", .json = "{\"path\":\"file\"}", .expected = "file" },
        .{ .name = "unknown", .json = "{\"content\":\"private\",\"topic\":\"private\"}", .expected = null },
        .{ .name = "bash", .json = "{\"path\":\"ignored\",\"command\":\"pwd\"}", .expected = "pwd" },
        .{ .name = "read_file", .json = "{\"path\":\"file\",\"command\":\"ignored\"}", .expected = "file" },
        .{ .name = "background", .json = "{\"command\":\"private\",\"path\":\"private\"}", .expected = null },
    }) |case| {
        var extractor: tool_preview.Extractor = .{};
        extractor.feed(case.json);
        try std.testing.expect(extractor.finish());
        const preview = try Call.fromFields(a, case.name, extractor.snapshot());
        defer preview.deinit(a);
        const canonical = try Call.init(a, case.name, case.json);
        defer canonical.deinit(a);
        for ([_]Call{ preview, canonical }) |call| {
            try std.testing.expectEqual(Kind.fromName(case.name), call.kind);
            if (call.kind == .other) try std.testing.expectEqualStrings(case.name, call.name.?) else try std.testing.expect(call.name == null);
            if (case.expected) |expected| try std.testing.expectEqualStrings(expected, call.detail.?) else try std.testing.expect(call.detail == null);
            try std.testing.expect(!call.truncated and call.batch == null);
        }
    }
}

test "caption projection preserves presence and provenance without promoting private fields" {
    const a = std.testing.allocator;
    for ([_][]const u8{ "null", "42", "{}" }) |non_string| {
        const args = try std.fmt.allocPrint(a, "{{\"command\":{s},\"path\":\"must-not-fall-back\"}}", .{non_string});
        defer a.free(args);
        const unknown = try Call.init(a, "unknown", args);
        defer unknown.deinit(a);
        try std.testing.expectEqualStrings("unknown", unknown.name.?);
        try std.testing.expect(unknown.detail == null);
    }
    const canonical = try Call.init(a, "memory", "{\"action\":\"read\",\"content\":\"private\"}");
    defer canonical.deinit(a);
    try std.testing.expectEqualStrings("read (topic unavailable)", canonical.detail.?);
    const preview = try Call.fromFields(a, "memory", .{ .action = .{ .text = "read" } });
    defer preview.deinit(a);
    try std.testing.expectEqualStrings("read", preview.detail.?);
    const partial = try Call.fromFields(a, "memory", .{ .action = .{ .text = "read", .truncated = true }, .topic = .{ .text = "private" } });
    defer partial.deinit(a);
    try std.testing.expect(partial.detail == null);
}

test "canonical and preview caption ownership survives allocation failures" {
    const Check = struct {
        fn run(a: std.mem.Allocator) !void {
            const unknown = try Call.fromFields(a, "custom", .{ .command = .{ .text = "pwd", .truncated = true } });
            defer unknown.deinit(a);
            try std.testing.expect(unknown.truncated);
            const memory = try Call.init(a, "memory", "{\"action\":\"read\",\"topic\":\"work\"}");
            defer memory.deinit(a);
            try std.testing.expectEqualStrings("read work.md", memory.detail.?);
        }
    };
    var backing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(backing.allocator(), Check.run, .{});
    try std.testing.expectEqual(backing.allocated_bytes, backing.freed_bytes);
}

test "bash batch captions count commands without exposing their bodies" {
    const a = std.testing.allocator;
    const two = try Call.init(a, "bash", "{\"commands\":[{\"command\":\"printf one\"},{\"command\":\"printf two\"}]}");
    defer two.deinit(a);
    try std.testing.expect(two.kind == .bash);
    try std.testing.expectEqualStrings("2 commands", two.detail.?);
    const one = try Call.init(a, "bash", "{\"commands\":[{\"command\":\"printf one\"}]}");
    defer one.deinit(a);
    try std.testing.expectEqualStrings("1 command", one.detail.?);
}

test "shared tools expose structured safe detail observations and bounded FIFO without styles" {
    const a = std.testing.allocator;
    var queue: Queue = .{};
    defer queue.deinit(a);
    try queue.capture(a, &.{
        .{ .tool_call = .{ .id = "one", .name = "bash", .arguments = "{\"command\":\"date\\n<hello>\\u001b[2J\"}" } },
        .{ .tool_call = .{ .id = "two", .name = "write_file", .arguments = "{\"path\":\"src/main.zig\",\"content\":\"not-display-content\"}" } },
    });
    const one = try queue.take("bash", a);
    defer one.deinit(a);
    try std.testing.expect(std.mem.startsWith(u8, one.detail.?, "date <hello>"));
    try std.testing.expect(std.mem.findScalar(u8, one.detail.?, '\x1b') == null);
    const two = try queue.take("write_file", a);
    defer two.deinit(a);
    try std.testing.expectEqualStrings("src/main.zig", two.detail.?);
    const complete = Completion.fromExecution(.{ .text = "hidden JSON", .file_stats = .{ .changes = .{ .modified = 3, .added = 5, .removed = 2 } } });
    try std.testing.expectEqual(@as(u64, 3), complete.file_stats.?.changes.?.modified);
    try std.testing.expect(Completion.fromExecution(.{ .text = "failed", .is_error = true, .file_stats = complete.file_stats }).file_stats == null);
    const unknown = try Call.init(a, "read_file", "{\"path\":\"partial");
    defer unknown.deinit(a);
    try std.testing.expect(unknown.detail == null);
    try std.testing.expectEqual(Kind.other, Kind.fromName("untrusted\x1b[2J"));
}

test "signal captions name common signals and keep unknown numbers exact" {
    var buf: [40]u8 = undefined;
    try std.testing.expectEqualStrings("SIGTERM (15)", signalText(&buf, 15));
    try std.testing.expectEqualStrings("signal 123", signalText(&buf, 123));
    try std.testing.expectEqualStrings("signal -9223372036854775808", signalText(&buf, std.math.minInt(i64)));
}
