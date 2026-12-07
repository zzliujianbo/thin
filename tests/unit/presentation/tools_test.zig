test "approval denial is typed and never exposes the private rationale as an error" {
    const denied = r.Execution{ .text = "AccessDenied", .is_error = true, .denied = true };
    try std.testing.expectEqual(Outcome.denied, Completion.fromExecution(denied).outcome);
    try std.testing.expect((try failureReason(std.testing.allocator, .read, denied)) == null);
    try std.testing.expectEqual(Outcome.failed, Completion.fromExecution(.{ .text = denied.text, .is_error = true }).outcome);
}
test "read failure captions show the raw error text with hostile bytes sanitized" {
    const a = std.testing.allocator;
    const missing = (try failureReason(a, .read, .{ .text = "FileNotFound", .is_error = true })).?;
    defer a.free(missing);
    try std.testing.expectEqualStrings("FileNotFound", missing);
    const denied = (try failureReason(a, .read, .{ .text = "AccessDenied", .is_error = true })).?;
    defer a.free(denied);
    try std.testing.expectEqualStrings("AccessDenied", denied);
    // The mapper is gone, so an unknown code stays as-is; only control bytes and
    // the line break are sanitized, never replaced by a generic caption.
    const unknown = (try failureReason(a, .read, .{ .text = "\x1b[2JUnknownCode\nprivate-body", .is_error = true })).?;
    defer a.free(unknown);
    try std.testing.expectEqualStrings("\u{fffd}[2JUnknownCode", unknown);
    try std.testing.expect((try failureReason(a, .read, .{ .text = "FileNotFound" })) == null);
    try std.testing.expect((try failureReason(a, .read, .{ .text = "FileNotFound", .is_error = true, .canceled = true })) == null);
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
