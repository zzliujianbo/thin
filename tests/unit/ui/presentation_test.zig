test "bold prompt preserves every color and resets before the editor at every width" {
    const a = std.testing.allocator;
    for ([_][]const u8{ "", "模型-name" }) |model| for ([_]usize{ 1, 7, 12, 80 }) |columns| for ([_]bool{ false, true }) |busy| for ([_]bool{ false, true }) |command| {
        const motion: PromptActivity = .{ .busy = busy, .command = command, .now_ms = 120, .phase = 7, .reasoning_effort = .high };
        const rendered = try prompt(a, model, .{ .tokens = 25, .limit = 100 }, columns, motion);
        defer rendered.deinit(a);
        const layout = try promptLayout(a, model, .{ .tokens = 25, .limit = 100 }, columns, motion);
        defer layout.deinit(a);
        try expectPromptStyle(layout.styled, rendered.styled);
        try std.testing.expectEqualStrings(layout.plain, rendered.plain);
        var at: usize = 0;
        var glyph: usize = 0;
        var bold = false;
        while (at < rendered.styled.len) {
            if (rendered.styled[at] == '\x1b') {
                const end = std.mem.findScalarPos(u8, rendered.styled, at, 'm') orelse return error.TestUnexpectedResult;
                const parameters = rendered.styled[at + 2 .. end];
                if (std.mem.eql(u8, parameters, "0")) bold = false;
                if (std.mem.eql(u8, parameters, "1")) bold = true;
                at = end + 1;
            } else {
                try std.testing.expectEqual(glyph + 1 < rendered.plain.len, bold);
                try std.testing.expectEqual(rendered.plain[glyph], rendered.styled[at]);
                glyph += 1;
                at += 1;
            }
        }
        try std.testing.expectEqual(rendered.plain.len, glyph);
        try std.testing.expect(!bold);
    };
}
test "unselected model prompt shows no preset ID or percentage" {
    for ([_]usize{ 1, 12, 80 }) |columns| {
        const rendered = try prompt(std.testing.allocator, "", .{ .tokens = 0, .limit = 1000000 }, columns, .{});
        defer rendered.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("> ", rendered.plain);
        try expectPromptStyle(theme.prompt_marker ++ ">" ++ theme.reset ++ " ", rendered.styled);
    }
}
test "unselected synchronizing prompt is not a ready marker" {
    const rendered = try prompt(std.testing.allocator, "", null, 80, .{ .busy = true });
    defer rendered.deinit(std.testing.allocator);
    try std.testing.expect(!std.mem.eql(u8, "> ", rendered.plain));
    try std.testing.expectEqual(@as(usize, 2), text.width(rendered.plain));
}
test "normal preview captions show names until reliable typed fields arrive" {
    const a = std.testing.allocator;
    const early = try fromToolView(a, "write_file", .{});
    defer early.deinit(a);
    const header = try commandText(a, early, statusGlyph(.pending));
    defer a.free(header);
    try std.testing.expectEqualStrings("· write_file", header);
    const target = try fromToolView(a, "write_file", .{ .path = .{ .text = "src/中文.zig" } });
    defer target.deinit(a);
    try std.testing.expectEqualStrings("src/中文.zig", target.label);
    try std.testing.expect(target.write_marks == null);
    const hostile = try fromToolView(a, "unknown\x1b[2J\nname", .{});
    defer hostile.deinit(a);
    try std.testing.expectEqualStrings("unknown\u{fffd}[2J name", hostile.name.?);
    try std.testing.expectEqualStrings("", hostile.label);
    const body = try commandText(a, target, statusGlyph(.pending));
    defer a.free(body);
    const line = try commandLine(a, body, &.{.{ .start = 0, .end = body.len, .outcome = .pending, .label_start = commandPrefixLen(target, statusGlyph(.pending)) }}, 80, null, null);
    defer a.free(line);
    try std.testing.expect(std.mem.find(u8, line, theme.reset ++ theme.muted ++ "·" ++ theme.tool_name ++ " write_file " ++ theme.muted ++ "src/中文.zig") != null);
    try std.testing.expect(std.mem.find(u8, line, "⠋") == null);
    try std.testing.expect(std.mem.find(u8, line, "0ms") == null);
}
test "stream display prefix captions preserve even targets that spell the tool name" {
    const a = std.testing.allocator;
    const preview = @import("../core/tool_preview.zig");
    for ([_][]const u8{ "bash", "read_file", "write_file" }) |name| {
        const key = if (std.mem.eql(u8, name, "bash")) "command" else "path";
        const prefix = try std.fmt.allocPrint(a, "{{\"secret\":\"private\",\"{s}\":\"{s}", .{ key, name });
        defer a.free(prefix);
        var extractor: preview.Extractor = .{};
        extractor.feed(prefix);
        for ([_][]const u8{ "", "  x" }) |suffix| {
            extractor.feed(suffix);
            const value = try fromToolView(a, name, extractor.displaySnapshot());
            defer value.deinit(a);
            const body = try commandText(a, value, statusGlyph(.pending));
            defer a.free(body);
            const expected = try std.fmt.allocPrint(a, "· {s} {s}{s}", .{ name, name, suffix });
            defer a.free(expected);
            try std.testing.expectEqualStrings(expected, body);
            try std.testing.expectEqualStrings(value.label, body[commandPrefixLen(value, statusGlyph(.pending))..]);
        }
    }
}
test "image and unknown tools keep their own row name and a bounded target" {
    const a = std.testing.allocator;
    const image_call = try shared.tools.Call.init(a, "read_image", "{\"path\":\"shots/wide.png\",\"question\":\"private question\"}");
    defer image_call.deinit(a);
    const image = try fromCall(a, image_call);
    defer image.deinit(a);
    try std.testing.expect(image.name == null);
    try std.testing.expectEqualStrings("shots/wide.png", image.label);
    const image_body = try commandText(a, image, statusGlyph(.success));
    defer a.free(image_body);
    try std.testing.expectEqualStrings("✓ read_image shots/wide.png", image_body);

    const unknown_call = try shared.tools.Call.init(a, "frobnicate", "{\"command\":\"ls -la\",\"token\":\"secret\"}");
    defer unknown_call.deinit(a);
    const unknown = try fromCall(a, unknown_call);
    defer unknown.deinit(a);
    try std.testing.expectEqualStrings("frobnicate", unknown.name.?);
    try std.testing.expectEqualStrings("ls -la", unknown.label);
    const unknown_body = try commandText(a, unknown, statusGlyph(.failed));
    defer a.free(unknown_body);
    try std.testing.expectEqualStrings("✗ frobnicate ls -la", unknown_body);
    try std.testing.expect(std.mem.indexOf(u8, unknown_body, "secret") == null);

    // A call whose arguments carry no shared target keeps only its own name.
    const bare_call = try shared.tools.Call.init(a, "frobnicate", "{\"token\":\"secret\"}");
    defer bare_call.deinit(a);
    const bare = try fromCall(a, bare_call);
    defer bare.deinit(a);
    const bare_body = try commandText(a, bare, statusGlyph(.success));
    defer a.free(bare_body);
    try std.testing.expectEqualStrings("✓ frobnicate", bare_body);

    // A saved result whose call name is missing keeps the generic row name.
    const nameless_call = try shared.tools.Call.init(a, "", "");
    defer nameless_call.deinit(a);
    const nameless = try fromCall(a, nameless_call);
    defer nameless.deinit(a);
    const nameless_body = try commandText(a, nameless, statusGlyph(.success));
    defer a.free(nameless_body);
    try std.testing.expectEqualStrings("✓ tool", nameless_body);
}
test "failed command text keeps the reason separate from the caption" {
    const a = std.testing.allocator;
    const captioned = try fromToolView(a, "read_file", .{ .path = .{ .text = "tests/unit/app/session_host_test.zig" } });
    defer captioned.deinit(a);
    var failed = captioned;
    failed.failure_reason = "FileNotFound: file not found";
    const body = try commandText(a, failed, statusGlyph(.failed));
    defer a.free(body);
    try std.testing.expect(std.mem.startsWith(u8, body, "✗ read_file "));
    try std.testing.expect(std.mem.indexOf(u8, body, " ✗") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "FileNotFound") == null);
    failed.failure_reason = null;
    const silent = try commandText(a, failed, statusGlyph(.failed));
    defer a.free(silent);
    try std.testing.expectEqualStrings(body, silent);
}
test "an optional test label never truncates the exit code on resize" {
    const t = std.testing;
    for ([_]usize{ 12, 20, 44 }) |width| {
        const line = try failureReasonLine(t.allocator, "exit 127", width, "测试命令失败");
        defer t.allocator.free(line);
        const plain = try visibleRow(t.allocator, line);
        defer t.allocator.free(plain);
        try t.expectEqualStrings(if (width == 44) "  ↳ 测试命令失败 · exit 127" else "  ↳ exit 127", plain);
    }
}

test "failure detail is one safe cluster-fitted row even below the branch width" {
    const a = std.testing.allocator;
    const reason = "失效🛰️: timed out";
    for (0..32) |width| {
        const line = try failureReasonLine(a, reason, width, null);
        defer a.free(line);
        const plain = try visibleRow(a, line);
        defer a.free(plain);
        try std.testing.expect(std.unicode.utf8ValidateSlice(plain));
        try std.testing.expect(text.width(plain) <= width);
        if (width == 1) try std.testing.expectEqualStrings(".", plain);
        if (width == 31) try std.testing.expectEqualStrings("  ↳ 失效🛰️: timed out", plain);
    }
}
fn expectFailureReason(a: std.mem.Allocator, kind: shared.tools.Kind, result: @import("../core/runtime.zig").Execution, expected: []const u8) !void {
    const reason = try shared.tools.failureReason(a, kind, result);
    defer if (reason) |value| a.free(value);
    try std.testing.expectEqualStrings(expected, reason orelse "");
}
test "every failed tool owns a bounded reason and never a raw body" {
    const a = std.testing.allocator;
    try expectFailureReason(a, .write, .{ .text = "AccessDenied", .is_error = true }, "AccessDenied");
    // read 行只显示运行时给出的原始错误名，不再追加英文注释。
    try expectFailureReason(a, .read, .{ .text = "FileNotFound", .is_error = true }, "FileNotFound");
    // bash results are our own envelope: only structured failure facts surface.
    try expectFailureReason(a, .bash, .{ .text = "{\"exit_code\":7,\"stderr\":\"boom\"}", .is_error = true }, "exit 7: boom");
    try expectFailureReason(a, .bash, .{ .text = "{\"exit_code\":2,\"stderr\":\"sed: can't read missing.zig\\nmore\"}", .is_error = true }, "exit 2: sed: can't read missing.zig ... more");
    try expectFailureReason(a, .bash, .{ .text = "{\"timed_out\":true}", .is_error = true }, "timed out");
    try expectFailureReason(a, .bash, .{ .text = "{\"signal\":9}", .is_error = true }, "Command stopped · SIGKILL (9)");
    try expectFailureReason(a, .bash, .{ .text = "Command cleanup could not be confirmed. A child may remain alive.", .is_error = true }, "command failed");
    try expectFailureReason(a, .bash, .{ .text = "{\"operation\":\"bash_prepare\",\"error\":\"HighRiskBatch\"}", .is_error = true }, "Preparing command: HighRiskBatch");
    try expectFailureReason(a, .bash, .{ .text = "{\"operation\":\"bash_execute\",\"error\":\"PipeReadFailed\"}", .is_error = true }, "Running command: PipeReadFailed");
    try expectFailureReason(a, .bash, .{ .text = "{\"operation\":\"bash_execute\",\"error\":\"text from stdout\"}", .is_error = true }, "command failed");
    // stdout is only a labelled fallback when stderr has no printable line.
    try expectFailureReason(a, .bash, .{ .text = "{\"stdout\":\"secret\",\"stderr\":\"\",\"exit_code\":1}", .is_error = true }, "exit 1 (stderr empty); stdout: secret");
    try expectFailureReason(a, .bash, .{ .text = "{\"stderr\":\"has-error\",\"stdout\":\"normal-output\",\"exit_code\":1}", .is_error = true }, "exit 1: has-error");
    try expectFailureReason(a, .bash, .{ .text = "{\"exit_code\":137,\"stderr\":\"\"}", .is_error = true }, "exit 137 (stderr empty)");
    // A capture larger than the old JSON string cap still exposes the exit code.
    {
        const big = try a.alloc(u8, 1024 * 1024 + 32);
        defer a.free(big);
        @memset(big, 'x');
        const envelope = try std.fmt.allocPrint(a, "{{\"stdout\":\"{s}\",\"stderr\":\"\",\"exit_code\":1}}", .{big});
        defer a.free(envelope);
        const reason = (try shared.tools.failureReason(a, .bash, .{ .text = envelope, .is_error = true })).?;
        defer a.free(reason);
        try std.testing.expect(std.mem.startsWith(u8, reason, "exit 1 (stderr empty); stdout: xxx"));
    }
    // Other tools expose the sanitized first line only.
    try expectFailureReason(a, .other, .{ .text = "Boom: line one\nline two", .is_error = true }, "Boom: line one");
    try expectFailureReason(a, .other, .{ .text = "{\"error\":\"invalid log offset\",\"id\":\"job-1\"}", .is_error = true }, "invalid log offset");
    try expectFailureReason(a, .other, .{ .text = "  \n\t", .is_error = true }, "");
    try expectFailureReason(a, .write, .{ .text = "AccessDenied", .is_error = true, .canceled = true }, "");
    try expectFailureReason(a, .write, .{ .text = "AccessDenied" }, "");
}
test "bash rows show the tool name then the command and keep the slot" {
    const a = std.testing.allocator;
    const early = try fromToolView(a, "bash", .{});
    defer early.deinit(a);
    const empty_body = try commandText(a, early, statusGlyph(.pending));
    defer a.free(empty_body);
    try std.testing.expectEqualStrings("· bash", empty_body);
    const ready = try fromToolView(a, "bash", .{ .command = .{ .text = "printf owned" } });
    defer ready.deinit(a);
    const canonical = try caption(a, "bash", "{\"command\":\"printf owned\"}");
    defer canonical.deinit(a);
    try std.testing.expectEqualStrings(ready.label, canonical.label);
    inline for (std.enums.values(Outcome)) |outcome| {
        const body = try commandText(a, ready, statusGlyph(outcome));
        defer a.free(body);
        const expected = switch (outcome) {
            .pending => "· bash printf owned",
            .success => "✓ bash printf owned",
            .failed => "✗ bash printf owned",
            .canceled => "– bash printf owned",
            .denied => "! bash printf owned",
            .skipped, .not_started => "- bash printf owned",
            .unknown => "? bash printf owned",
        };
        try std.testing.expectEqualStrings(expected, body);
        try std.testing.expect(std.mem.find(u8, body, "> bash ") == null);
    }
    const done = try completed(a, canonical, null);
    defer done.deinit(a);
    try std.testing.expectEqualStrings("printf owned", done.label);
    // The executable named bash is command text, never confused with the name.
    const actual_bash = try caption(a, "bash", "{\"command\":\"bash run.sh\"}");
    defer actual_bash.deinit(a);
    const actual_body = try commandText(a, actual_bash, statusGlyph(.pending));
    defer a.free(actual_body);
    try std.testing.expectEqualStrings("· bash bash run.sh", actual_body);
}
test "command captions are bounded single line UTF8 with literal three dots" {
    const a = std.testing.allocator;
    const cmd = try caption(a, "bash", "{\"command\":\"date\\nwhoami\\tmore\"}");
    defer cmd.deinit(a);
    try std.testing.expectEqualStrings("date whoami more", cmd.label);
    const long = try singleLine(a, "abcdefghi", 7);
    defer a.free(long);
    try std.testing.expectEqualStrings("abcd...", long);
    const hostile = try singleLine(a, "你你你\x1b[2J\ntrailing", 7);
    defer a.free(hostile);
    try std.testing.expect(std.unicode.utf8ValidateSlice(hostile));
    try std.testing.expect(text.width(hostile) <= 7);
    try std.testing.expect(std.mem.findScalar(u8, hostile, '\x1b') == null);
    try std.testing.expect(std.mem.findScalar(u8, hostile, '\n') == null);
    try std.testing.expect(std.mem.endsWith(u8, hostile, "..."));
    const incomplete = try caption(a, "bash", "{\"command\":\"partial");
    defer incomplete.deinit(a);
    try std.testing.expectEqualStrings("(command unavailable)", incomplete.label);
}
test "project prompt has default input colors and real spinner not loading text" {
    const a = std.testing.allocator;
    const idle = try prompt(a, "deepseek-flash", null, 79, .{});
    defer idle.deinit(a);
    try std.testing.expectEqualStrings("deepseek-flash@?:--%> ", idle.plain);
    try expectPromptStyle(theme.reset ++ "deepseek-flash" ++ theme.reset ++ "@?" ++ theme.progress_unknown ++ ":--%" ++ theme.reset ++ theme.prompt_marker ++ ">" ++ theme.reset ++ " ", idle.styled);
    const active = try prompt(a, "deepseek-flash", null, 79, .{ .busy = true, .streaming = true, .now_ms = 80, .phase = 2 });
    defer active.deinit(a);
    try std.testing.expectEqualStrings("deepseek-flash@?:--% ⠙ ", active.plain);
    try expectPromptSuffix(active.styled, "@?" ++ theme.progress_unknown ++ ":--% " ++ theme.reset ++ theme.command_pulse[1] ++ "⠙" ++ theme.reset ++ " ");
    try std.testing.expect(std.mem.find(u8, active.styled, "loading") == null);
    const narrow = try prompt(a, "long model name", null, 6, .{});
    defer narrow.deinit(a);
    try std.testing.expectEqualStrings("> ", narrow.plain);
    const hostile = try prompt(a, "你\x1b[2J\nname", null, 30, .{ .busy = true });
    defer hostile.deinit(a);
    try std.testing.expect(text.width(hostile.plain) < 30);
    try std.testing.expect(std.mem.find(u8, hostile.styled, "\x1b[2J") == null);
}
test "file captions expose safe paths and measured counts with unknown not guessed" {
    const a = std.testing.allocator;
    const read = try caption(a, "read_file", "{\"path\":\"src/main.zig\",\"offset\":100}");
    defer read.deinit(a);
    const done = try completed(a, read, .{ .read = 12, .partial = true });
    defer done.deinit(a);
    try std.testing.expectEqualStrings("src/main.zig  12 lines [partial]", done.label);
    const write = try caption(a, "write_file", "{\"path\":\"a.zig\",\"content\":\"secret-body-not-a-caption\"}");
    defer write.deinit(a);
    const changed = try completed(a, write, .{ .changes = .{ .modified = 3, .added = 5, .removed = 2 } });
    defer changed.deinit(a);
    try std.testing.expectEqualStrings("a.zig  ~3 +5 -2 lines", changed.label);
    const unknown = try completed(a, write, null);
    defer unknown.deinit(a);
    try std.testing.expectEqualStrings("a.zig  changes ?", unknown.label);
    const edit = try caption(a, "edit_file", "{\"path\":\"a.zig\",\"edits\":[{\"old_text\":\"secret-before\",\"new_text\":\"secret-after\"}]}");
    defer edit.deinit(a);
    try std.testing.expectEqual(activity.Tool.edit, edit.kind);
    try std.testing.expectEqualStrings("a.zig", edit.label);
    const edit_done = try completed(a, edit, .{ .changes = .{ .modified = 1, .added = 2, .removed = 3 } });
    defer edit_done.deinit(a);
    try std.testing.expectEqual(activity.Tool.edit, edit_done.kind);
    try std.testing.expectEqualStrings("a.zig  ~1 +2 -3 lines", edit_done.label);
    const edit_text = try commandText(a, edit_done, statusGlyph(.success));
    defer a.free(edit_text);
    try std.testing.expect(std.mem.startsWith(u8, edit_text, "✓ edit_file "));
    try std.testing.expect(std.mem.indexOf(u8, edit_text, "secret-") == null);
    const bad = try caption(a, "write_file", "{\"path\":\"unfinished");
    defer bad.deinit(a);
    try std.testing.expectEqualStrings("(file unavailable)", bad.label);
}
test "waiting write preview only animates its marker and name" {
    const a = std.testing.allocator;
    const value: Caption = .{ .kind = .write, .label = "preview.zig" };
    const known = try provisionalWrite(a, value, .{ .added = 12, .deleted = 3 });
    defer known.deinit(a);
    try std.testing.expectEqualStrings("preview.zig  +12 -3 preview", known.label);
    const body = try commandText(a, known, statusGlyph(.pending));
    defer a.free(body);
    const span: CommandSpan = .{ .start = 0, .end = body.len, .outcome = .pending, .write_marks = known.write_marks.?.shifted(commandPrefixLen(known, statusGlyph(.pending))), .generating = true, .label_start = commandPrefixLen(known, statusGlyph(.pending)) };
    const first = try commandLine(a, body, &.{span}, 80, null, .{ .now_ms = 0 });
    defer a.free(first);
    const second = try commandLine(a, body, &.{span}, 80, null, .{ .now_ms = 900 });
    defer a.free(second);
    // An execution clock alone cannot animate a provisional write.
    try std.testing.expectEqualStrings(first, second);
    try std.testing.expect(std.mem.startsWith(u8, first, theme.reset ++ theme.muted ++ "·" ++ theme.tool_name ++ " write_file " ++ theme.muted ++ "preview.zig"));
    for (theme.flow_band) |tone| try std.testing.expect(std.mem.indexOf(u8, first, tone) == null);
    try std.testing.expect(std.mem.indexOf(u8, first, theme.diff_added ++ "+12") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, theme.diff_removed ++ "-3") != null);
    var waiting = span;
    waiting.waiting_ms = 900;
    const pulse = try commandLine(a, body, &.{waiting}, 80, null, null);
    defer a.free(pulse);
    try std.testing.expect(std.mem.startsWith(u8, pulse, theme.reset ++ (comptime theme.neutralPulse(900, 0)) ++ "·" ++ theme.tool_name));
    try std.testing.expect(std.mem.find(u8, pulse, theme.preview_band[0]) != null);
    const file = theme.muted ++ "preview.zig";
    try std.testing.expectEqualStrings(first[std.mem.find(u8, first, file).?..], pulse[std.mem.find(u8, pulse, file).?..]);
    try std.testing.expectEqual(text.width(body), @import("markdown_writer.zig").displayWidth(pulse));
    const unknown = try provisionalWrite(a, value, .{});
    defer unknown.deinit(a);
    try std.testing.expectEqualStrings("preview.zig  +? -? preview", unknown.label);
}
test "write count colors use numeric metadata not patterns in a hostile path" {
    const a = std.testing.allocator;
    const value: Caption = .{ .kind = .write, .label = "path +99 -88 中文" };
    const done = try completed(a, value, .{ .changes = .{ .modified = 4, .added = 12, .removed = 34 } });
    defer done.deinit(a);
    const body = try commandText(a, done, statusGlyph(.success));
    defer a.free(body);
    const span: CommandSpan = .{ .start = 0, .end = body.len, .outcome = .success, .write_marks = done.write_marks.?.shifted(commandPrefixLen(done, statusGlyph(.success))), .label_start = commandPrefixLen(done, statusGlyph(.success)) };
    const line = try commandLine(a, body, &.{span}, 200, null, null);
    defer a.free(line);
    try std.testing.expect(std.mem.startsWith(u8, line, theme.reset ++ theme.muted ++ "✓" ++ theme.muted ++ " write_file " ++ theme.muted ++ "path +99 -88 中文  ~4 "));
    try std.testing.expect(std.mem.indexOf(u8, line, theme.diff_added ++ "+12" ++ theme.muted) != null);
    try std.testing.expect(std.mem.indexOf(u8, line, theme.diff_removed ++ "-34" ++ theme.muted) != null);
    for ([_]usize{ 1, 4, 20, 45, 55 }) |columns| {
        const clipped = try commandLine(a, body, &.{span}, columns, null, null);
        defer a.free(clipped);
        try std.testing.expect(@import("markdown_writer.zig").displayWidth(clipped) <= commandColumns(columns));
        try std.testing.expect(std.unicode.utf8ValidateSlice(clipped));
        try std.testing.expect(std.mem.indexOf(u8, clipped, theme.diff_added ++ "...") == null);
        try std.testing.expect(std.mem.indexOf(u8, clipped, theme.diff_removed ++ "...") == null);
    }
    const unknown = try completed(a, value, null);
    defer unknown.deinit(a);
    try std.testing.expect(unknown.write_marks == null);
}
test "context percentage distinguishes unknown, reported, estimated and capped occupancy" {
    const a = std.testing.allocator;
    const gray = "\x1b[38;2;204;208;210m";
    const sand = "\x1b[38;2;215;175;135m";
    const rose = "\x1b[38;2;215;135;135m";
    const cases = [_]struct { snapshot: ?shared.ContextSnapshot, color: []const u8, field: []const u8 }{
        .{ .snapshot = null, .color = theme.progress_unknown, .field = ":--%" },
        .{ .snapshot = .{ .tokens = 800, .limit = 1000, .known = false }, .color = theme.progress_unknown, .field = ":--%" },
        .{ .snapshot = .{ .tokens = 1, .estimated = 1, .limit = 0 }, .color = theme.progress_unknown, .field = ":--%" },
        .{ .snapshot = .{ .tokens = 0, .limit = 1000 }, .color = gray, .field = ":0%" },
        .{ .snapshot = .{ .tokens = 950, .limit = 1000, .estimated = 94 }, .color = gray, .field = ":9%" },
        .{ .snapshot = .{ .tokens = 949, .limit = 10000 }, .color = gray, .field = ":9%" },
        .{ .snapshot = .{ .tokens = 95, .limit = 1000 }, .color = gray, .field = ":10%" },
        .{ .snapshot = .{ .tokens = 10000, .estimated = 9945, .limit = 10000 }, .color = rose, .field = ":99%" },
        .{ .snapshot = .{ .tokens = 450, .limit = 1000 }, .color = "\x1b[38;2;210;192;173m", .field = ":45%" },
        .{ .snapshot = .{ .tokens = 500, .limit = 1000 }, .color = sand, .field = ":50%" },
        .{ .snapshot = .{ .tokens = 750, .limit = 1000 }, .color = "\x1b[38;2;215;155;135m", .field = ":75%" },
        .{ .snapshot = .{ .tokens = 0, .known = false, .estimated = 800, .limit = 1000 }, .color = rose, .field = ":80%" },
        .{ .snapshot = .{ .tokens = 1000, .limit = 1000 }, .color = rose, .field = ":100%" },
        .{ .snapshot = .{ .tokens = std.math.maxInt(u64), .limit = 1 }, .color = rose, .field = ":100%" },
    };
    for (cases) |case| {
        const value = try prompt(a, "model", case.snapshot, 80, .{ .project_dir = "/p/abcdefghij" });
        defer value.deinit(a);
        const expected = try std.mem.concat(a, u8, &.{ theme.reset, "model", theme.reset, "@abcdefghij", case.color, case.field, theme.reset, theme.prompt_marker ++ ">" ++ theme.reset ++ " " });
        defer a.free(expected);
        try expectPromptStyle(expected, value.styled);
        const plain = try std.mem.concat(a, u8, &.{ "model@abcdefghij", case.field, "> " });
        defer a.free(plain);
        try std.testing.expectEqualStrings(plain, value.plain);
        try std.testing.expectEqual(plain.len, text.width(value.plain));
    }
}
test "neutral project preserves graphemes beside the compact context percentage" {
    try text.initLocale();
    const a = std.testing.allocator;
    const cases = [_]struct { basename: []const u8, cells: usize, percent: u64, color: []const u8 }{
        .{ .basename = "newokcast", .cells = 9, .percent = 5, .color = "\x1b[38;2;55;64;68m" },
        .{ .basename = "界e\u{301}x", .cells = 4, .percent = 50, .color = "\x1b[38;2;133;86;34m" },
        .{ .basename = "界e\u{301}", .cells = 3, .percent = 100, .color = "\x1b[38;2;155;55;54m" },
    };
    for (cases) |case| {
        const value = try prompt(a, "m", .{ .tokens = case.percent, .limit = 100 }, 79, .{ .project_dir = case.basename, .color_mode = .light });
        defer value.deinit(a);
        const expected = try std.fmt.allocPrint(a, theme.reset ++ "m" ++ theme.reset ++ "@{s}{s}:{d}%" ++ theme.reset ++ theme.prompt_marker ++ ">" ++ theme.reset ++ " ", .{ case.basename, case.color, case.percent });
        defer a.free(expected);
        try expectPromptStyle(expected, value.styled);
        const plain = try std.fmt.allocPrint(a, "m@{s}:{d}%> ", .{ case.basename, case.percent });
        defer a.free(plain);
        try std.testing.expectEqualStrings(plain, value.plain);
        try std.testing.expectEqual(case.cells + plain.len - case.basename.len, @import("markdown_writer.zig").displayWidth(value.styled));
    }
}
test "compact prompt shows safe project basename and leaves input room on narrow terminals" {
    const a = std.testing.allocator;
    const context: shared.ContextSnapshot = .{ .tokens = 676, .limit = 1000, .estimated = 676 };
    const value = try prompt(a, "fixture-model", context, 79, .{ .project_dir = "/private/project/" });
    defer value.deinit(a);
    try std.testing.expectEqualStrings("fixture-model@project:68%> ", value.plain);
    // Only the context field gets the occupancy color.
    const block = theme.reset ++ "@project\x1b[38;2;215;175;135m:68%";
    try expectPromptSuffix(value.styled, block ++ theme.reset ++ theme.prompt_marker ++ ">" ++ theme.reset ++ " ");
    const busy = try prompt(a, "fixture-model", context, 79, .{ .project_dir = "/private/project/", .busy = true, .streaming = true, .now_ms = 80 });
    defer busy.deinit(a);
    try std.testing.expectEqualStrings("fixture-model@project:68% ⠙ ", busy.plain);
    try expectPromptSuffix(busy.styled, block ++ " " ++ theme.reset ++ theme.command_pulse[1] ++ "⠙" ++ theme.reset ++ " ");
    const command = try prompt(a, "m", context, 79, .{ .project_dir = "/project", .command = true });
    defer command.deinit(a);
    try std.testing.expectEqualStrings("m@project:68% ! ", command.plain);
    try expectPromptSuffix(command.styled, block ++ " " ++ theme.reset ++ theme.prompt_marker ++ "!" ++ theme.reset ++ " ");
    // Narrow prompts always keep just the marker and default editor separator.
    for (0..7) |cols| {
        for ([_]PromptActivity{ .{}, .{ .busy = true }, .{ .command = true }, .{ .busy = true, .command = true } }, [_][]const u8{ ">", "⠙", "!", "⠙" }, [_][]const u8{ theme.prompt_marker, theme.command_pulse[1], theme.prompt_marker, theme.command_pulse[1] }) |initial, marker, color| {
            var motion = initial;
            motion.now_ms = 80;
            const short = try prompt(a, "model", context, cols, motion);
            defer short.deinit(a);
            const plain = try std.mem.concat(a, u8, &.{ marker, " " });
            defer a.free(plain);
            const styled = try std.mem.concat(a, u8, &.{ color, marker, theme.reset, " " });
            defer a.free(styled);
            try std.testing.expectEqualStrings(plain, short.plain);
            try std.testing.expectEqual(@as(usize, 2), text.width(short.plain));
            try expectPromptStyle(styled, short.styled);
        }
    }
    // Five cells suffice for m@/, its marker and the editor space.
    for ([_]PromptActivity{ .{}, .{ .busy = true }, .{ .command = true } }, [_][]const u8{ "> ", "⠋ ", "! " }) |initial, marker| {
        var motion = initial;
        motion.project_dir = "/";
        const reduced = try prompt(a, "m", null, 6, motion); // Budget four.
        defer reduced.deinit(a);
        try std.testing.expectEqualStrings(marker, reduced.plain);
        const full = try prompt(a, "m", null, 7, motion); // Budget five.
        defer full.deinit(a);
        const expected = try std.mem.concat(a, u8, &.{ "m@/", marker });
        defer a.free(expected);
        try std.testing.expectEqualStrings(expected, full.plain);
        try std.testing.expectEqual(@as(usize, 5), text.width(full.plain));
    }
    // At the threshold keep ten cells for each name plus the input reserve.
    for ([_]usize{ 30, 42, 43, 79 }, [_][]const u8{ "libra...", "library-w...", "library...", "library-worktree" }) |columns, basename| {
        const resized = try prompt(a, "m", null, columns, .{ .project_dir = "/private/library-worktree" });
        defer resized.deinit(a);
        const field: []const u8 = if (columns >= 43) ":--%" else "";
        const color: []const u8 = if (columns >= 43) theme.progress_unknown else "";
        const styled = try std.mem.concat(a, u8, &.{ theme.reset, "m", theme.reset, "@", basename, color, field, theme.reset, theme.prompt_marker ++ ">" ++ theme.reset ++ " " });
        defer a.free(styled);
        try expectPromptStyle(styled, resized.styled);
        const plain = try std.fmt.allocPrint(a, "m@{s}{s}> ", .{ basename, field });
        defer a.free(plain);
        try std.testing.expectEqualStrings(plain, resized.plain);
    }
    const clipped_model = try prompt(a, "fixture-model", null, 15, .{ .project_dir = "p" });
    defer clipped_model.deinit(a);
    try std.testing.expectEqualStrings("fix...@p> ", clipped_model.plain);
    for (0..80) |columns| {
        const small = try prompt(a, "very-long-model-name", context, columns, .{ .project_dir = "/private/坏\x1b[2J\nname", .busy = true, .streaming = true });
        defer small.deinit(a);
        try std.testing.expect(text.width(small.plain) <= @max(2, columns -| @min(24, columns / 3)));
        try std.testing.expectEqual(text.width(small.plain), @import("markdown_writer.zig").displayWidth(small.styled));
        try std.testing.expect(std.mem.find(u8, small.styled, "private") == null and std.mem.find(u8, small.styled, "\x1b[2J") == null and std.mem.findScalar(u8, small.styled, '\n') == null);
    }
}
test "exit balance reports only known bound amounts or quota windows" {
    const formatter = @import("usage.zig");
    const tone = @import("theme.zig");
    const begin = "\x1b[K\r\n\x1b[K" ++ tone.muted;
    const end = tone.reset ++ "\r\n\x1b[K\r\n\x1b[K";
    const q = @import("../core/quota.zig");
    var buf: [128]u8 = undefined;
    const zero = try q.Amount.parse("0.00");
    const usd = try q.Amount.parse("-1.250");
    for ([_]q.View{ .{}, .{ .provider = .openrouter, .status = .unsupported }, .{ .provider = .deepseek, .status = .ready, .available = false }, .{ .provider = .deepseek, .status = .loading, .usd = usd }, .{ .provider = .opencode_go, .status = .ready, .usd = usd } }) |unknown|
        try std.testing.expectEqualStrings(begin ++ "Balance: unavailable" ++ end, formatter.exitLine(&buf, unknown));
    try std.testing.expectEqualStrings(begin ++ "Balance: CNY 0.00, USD -1.250 (stale)" ++ end, formatter.exitLine(&buf, .{ .provider = .deepseek, .status = .unavailable, .stale = true, .cny = zero, .usd = usd }));
    try std.testing.expectEqualStrings(begin ++ "Balance: not available with an OpenAI API key" ++ end, formatter.exitLine(&buf, .{ .provider = .openai, .status = .unsupported }));
    try std.testing.expectEqualStrings(begin ++ "Balance: USD 0.00" ++ end, formatter.exitLine(&buf, .{ .provider = .openai, .status = .ready, .usd = zero }));
    try std.testing.expectEqualStrings("Quota: primary 0% remaining, secondary 73% remaining, monthly 100% remaining (stale)\r\n", formatter.exitLine(&buf, .{ .provider = .opencode_go, .status = .ready, .stale = true, .primary = .{ .used_percent = 100 }, .secondary = .{ .used_percent = 27 }, .monthly = .{ .used_percent = 0 } }));
}
test "usage geometry distinguishes absence of an SSH update from repeated or zero columns" {
    const a = std.testing.allocator;
    for ([_]u32{ 0, 1, 2 }, [_]usize{ 181, 181, 0 }, [_][]const u8{ "0\nLast change columns: none", "1\nLast change columns: 181", "2\nLast change columns: 0" }) |changes, reported, expected| {
        const panel = try @import("usage.zig").details(a, .{}, .{}, 0, null, .{
            .embedded_ssh = true,
            .reported = .{ .columns = reported, .rows = 39 },
            .layout = .{ .columns = 181, .rows = 39 },
            .events = .{ .initial = 181, .changes = changes },
        });
        defer a.free(panel);
        try std.testing.expect(std.mem.find(u8, panel, "Initial SSH columns: 181\nWindow changes: ") != null);
        try std.testing.expect(std.mem.endsWith(u8, panel, expected));
    }
}

test "waiting batch header keeps its width and has no execution time" {
    const a = std.testing.allocator;
    const batch: shared.tools.Batch = .{ .rows = &.{} };
    for ([_]usize{ 1, 3, 80 }) |columns| {
        const title = try batchTitle(a, batch, .pending, columns, .{ .waiting_ms = 900 });
        defer a.free(title);
        try std.testing.expect(std.mem.startsWith(u8, title, (comptime theme.neutralPulse(900, 0)) ++ "·"));
        try std.testing.expectEqual(@min(columns, text.width("· batch_bash")), @import("markdown_writer.zig").displayWidth(title));
        if (columns == 80) try std.testing.expect(std.mem.find(u8, title, theme.preview_band[0]) != null);
    }
}

test "batch bash group styles child facts and freezes the measured parent time" {
    const a = std.testing.allocator;
    var rows = [_]@import("../presentation/batch.zig").Row{
        .{ .phase = .succeeded, .command = "first", .duration_ms = 800, .exit_code = 0 },
        .{ .phase = .failed, .command = "second", .duration_ms = 700, .exit_code = 23 },
    };
    const batch: shared.tools.Batch = .{ .rows = &rows };
    rows[1].phase = .running;
    const live_title = try batchTitle(a, batch, .pending, 80, .{ .duration_ms = 480, .clock = .{ .now_ms = 480 } });
    defer a.free(live_title);
    const live_child = try batchChild(a, rows[1], 1, 80, .{ .now_ms = 480 });
    defer a.free(live_child);
    const outline = (comptime theme.runningDot(.dark, 480).tone) ++ "◦ ";
    try std.testing.expect(std.mem.startsWith(u8, live_title, outline));
    try std.testing.expect(std.mem.find(u8, live_child, outline) != null);
    const snapshot = try batchChild(a, rows[1], 1, 80, null);
    defer a.free(snapshot);
    try std.testing.expect(std.mem.find(u8, snapshot, theme.running ++ "• " ++ theme.muted ++ "second") != null);
    const long = try batchTitle(a, batch, .pending, 80, .{ .duration_ms = 65_000, .clock = .{ .now_ms = 66_000 } });
    defer a.free(long);
    try std.testing.expectEqual(80, @import("markdown_writer.zig").displayWidth(long));
    try std.testing.expect(std.mem.endsWith(u8, long, "1/2 finished  1m05s" ++ theme.reset));
    rows[1].phase = .failed;
    const mixed_title = try batchTitle(a, batch, .failed, 80, .{ .duration_ms = 900 });
    defer a.free(mixed_title);
    try std.testing.expect(std.mem.startsWith(u8, mixed_title, theme.warning ++ "! " ++ theme.warning ++ "batch_bash"));
    try std.testing.expect(std.mem.find(u8, mixed_title, "  partial failure") != null);
    try std.testing.expectEqual(80, @import("markdown_writer.zig").displayWidth(mixed_title));
    try std.testing.expect(std.mem.endsWith(u8, mixed_title, theme.duration ++ "  2/2 finished  900ms" ++ theme.reset));
    for ([_]Outcome{ .pending, .denied, .canceled }) |outcome| {
        const title = try batchTitle(a, batch, outcome, 80, .{});
        defer a.free(title);
        try std.testing.expect(std.mem.startsWith(u8, title, switch (outcome) {
            .pending => theme.muted ++ "· ",
            .canceled => theme.muted ++ "– ",
            .denied => theme.warning ++ "! ",
            else => unreachable,
        }));
        try std.testing.expect(std.mem.find(u8, title, "partial failure") == null);
        if (outcome != .pending) try std.testing.expect(std.mem.find(u8, title, "finished") == null);
    }
    const first = try batchChild(a, rows[0], 0, 80, null);
    defer a.free(first);
    try std.testing.expect(std.mem.find(u8, first, "↳ 1. " ++ theme.success ++ "✓ " ++ theme.muted ++ "first") != null);
    try std.testing.expect(std.mem.find(u8, first, "exit 0") == null);
    const second = try batchChild(a, rows[1], 1, 80, null);
    defer a.free(second);
    try std.testing.expect(std.mem.find(u8, second, "↳ 2. " ++ theme.failure ++ "✗ " ++ theme.failure ++ "second") != null);
    try std.testing.expect(std.mem.find(u8, second, theme.failure ++ " exit 23" ++ theme.duration ++ " 700ms") != null);
    rows[0].phase = .timed_out;
    const all_failed = try batchTitle(a, batch, .failed, 80, .{});
    defer a.free(all_failed);
    try std.testing.expect(std.mem.startsWith(u8, all_failed, theme.failure ++ "✗ "));
    try std.testing.expect(std.mem.find(u8, all_failed, theme.failure ++ "  failed") != null);
    for (&rows) |*row| row.phase = .succeeded;
    const ok = try batchTitle(a, batch, .success, 80, .{ .duration_ms = 118000 });
    defer a.free(ok);
    try std.testing.expect(std.mem.startsWith(u8, ok, theme.muted ++ "✓ " ++ theme.muted ++ "batch_bash"));
    const narrow = try batchTitle(a, batch, .success, 1, .{ .duration_ms = 118000 });
    defer a.free(narrow);
    try std.testing.expectEqualStrings(theme.muted ++ "✓" ++ theme.muted ++ theme.muted ++ theme.duration ++ theme.reset, narrow);
}

test "batch bash group accepts only complete canonical prepare rejections and a valid 1-based slot" {
    const batch = @import("../presentation/batch.zig");
    const a = std.testing.allocator;
    const fields = "\"operation\":\"bash_prepare\",\"error\":\"HighRiskBatch\"";
    const shape = "{" ++ fields ++ ",\"risk\":\"sensitive_write\",\"blocked_index\":";
    const legacy = "{" ++ fields ++ "}";
    try std.testing.expect((try batch.parsePrepareRejection(a, legacy, 2)).? == .legacy);
    const blocked = (try batch.parsePrepareRejection(a, shape ++ "2}", 2)).?.blocked;
    try std.testing.expect(blocked.blocked_index == 2 and blocked.risk == .sensitive_write);
    for ([_][]const u8{
        shape ++ "0}",
        shape ++ "-1}",
        shape ++ "3}",
        shape ++ "\"2\"}",
        shape ++ "2.0}",
        shape ++ "2e0}",
        shape ++ "2",
        shape ++ "2} {}",
        shape ++ "2,\"blocked_index\":1}",
        shape ++ "2,\"stdout\":\"data\"}",
        "{" ++ fields ++ ",\"risk\":\"sensitive_write\"}",
        "{" ++ fields ++ ",\"blocked_index\":2}",
        "{" ++ fields ++ ",\"blocked_index\":2,\"risk\":\"unrecognized\"}",
        "{" ++ fields ++ ",\"blocked_index\":2,\"risk\":null}",
        "{\"stdout\":" ++ legacy ++ "}",
        "[" ++ legacy ++ "]",
        legacy ++ " trailing prose",
        "bash_prepare HighRiskBatch",
        "{\"operation\":\"bash\",\"error\":\"HighRiskBatch\"}",
        "{\"operation\":\"bash_prepare\",\"error\":\"OtherError\"}",
    }) |bad| try std.testing.expect(try batch.parsePrepareRejection(a, bad, 2) == null);
}

test "batch bash group safety rejection does not erase measured progress or infer missing results" {
    const a = std.testing.allocator;
    var group = try shared.tools.Batch.init(a, 3);
    defer group.deinit(a);
    try group.update(a, .{ .id = 1, .index = 0, .total = 3, .command = "first", .phase = .running, .started_ms = 12 });
    try group.update(a, .{ .id = 1, .index = 2, .total = 3, .command = "third", .phase = .failed, .exit_code = 23, .duration_ms = 10 });
    try group.settleResult(a, .{ .is_error = true, .text =
        \\{"operation":"bash_prepare","error":"HighRiskBatch","blocked_index":2,"risk":"sensitive_write"}
    });
    const copy = try group.clone(a);
    defer copy.deinit(a);
    try std.testing.expect(copy.rejection.?.blocked.blocked_index == 2);
    try std.testing.expect(!copy.rows[0].not_started and copy.rows[0].phase == null and copy.rows[0].started_ms == 12);
    try std.testing.expect(copy.rows[1].not_started and copy.rows[1].started_ms == null and copy.rows[1].exit_code == null);
    try std.testing.expect(!copy.rows[2].not_started and copy.rows[2].phase == .failed and copy.rows[2].exit_code == 23 and copy.rows[2].duration_ms == 10);
    const missing = try batchChild(a, copy.rows[0], 0, 80, null);
    defer a.free(missing);
    try std.testing.expect(std.mem.find(u8, missing, " unreported") != null);
}

test "batch bash group narrow child keeps whole state exit and signal before time" {
    const Row = @import("../presentation/batch.zig").Row;
    const cases = [_]struct { columns: usize, row: Row, expected: []const u8 }{
        .{ .columns = 22, .row = .{ .phase = .failed, .exit_code = 23, .signal = 15 }, .expected = "  ↳ 1. ✗ ab... exit 23" },
        .{ .columns = 22, .row = .{ .phase = .timed_out, .exit_code = 23 }, .expected = "  ↳ 1. ✗ ... timed out" },
        .{ .columns = 80, .row = .{ .phase = .failed, .signal = 15 }, .expected = "  ↳ 1. ✗ abcdefghijklmno SIGTERM (15) 700ms" },
        .{ .columns = 21, .row = .{ .phase = .cleanup_failed, .signal = 15 }, .expected = "  ↳ 1. ✗ .. signal 15" },
        .{ .columns = 17, .row = .{ .phase = .failed, .exit_code = 23 }, .expected = "  ↳ 1. ✗  exit 23" },
        .{ .columns = 16, .row = .{ .phase = .failed, .exit_code = 23 }, .expected = "  ↳ 1. ✗ . 700ms" },
    };
    for (cases) |case| {
        var row = case.row;
        row.command = "abcdefghijklmno";
        row.duration_ms = 700;
        const line = try batchChild(std.testing.allocator, row, 0, case.columns, null);
        defer std.testing.allocator.free(line);
        const plain = try visibleRow(std.testing.allocator, line);
        defer std.testing.allocator.free(plain);
        try std.testing.expectEqualStrings(case.expected, plain);
    }
}

test "batch bash group child allocating writer reports OutOfMemory without leaking" {
    const Check = struct {
        fn render(a: std.mem.Allocator, running: bool) !void {
            var command: [160]u8 = undefined;
            @memset(&command, 'x');
            const line = try batchChild(a, .{ .command = &command, .phase = if (running) .running else .failed, .started_ms = 40, .exit_code = if (running) null else 23 }, 1, 160, .{ .now_ms = 280, .flow_elapsed_ms = 40 });
            defer a.free(line);
            const expected = if (running) theme.duration ++ " 240ms" ++ theme.reset else theme.failure ++ " exit 23" ++ theme.reset;
            try std.testing.expect(std.mem.endsWith(u8, line, expected));
        }
    };
    var backing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    for ([_]bool{ false, true }) |running| try std.testing.checkAllAllocationFailures(backing.allocator(), Check.render, .{running});
    try std.testing.expectEqual(backing.allocated_bytes, backing.freed_bytes);
}

test "usage geometry preserves different reported and active widths" {
    const a = std.testing.allocator;
    const panel = try @import("usage.zig").details(a, .{}, .{}, 0, null, .{
        .embedded_ssh = true,
        .reported = .{ .columns = 187, .rows = 39 },
        .layout = .{ .columns = 181, .rows = 39 },
    });
    defer a.free(panel);
    try std.testing.expect(std.mem.endsWith(u8, panel, "Terminal: embedded SSH\nReported columns: 187\nLayout columns: 181\nEditor/tool columns: 180"));
}

test "usage details retain account countdown, stale state and known zero balance" {
    const a = std.testing.allocator;
    const formatter = @import("usage.zig");
    const q = @import("../core/quota.zig");
    const now: i64 = 5000;
    const view: q.View = .{ .provider = .opencode_go, .status = .unavailable, .stale = true, .secondary = .{ .used_percent = 100, .reset_unix = now + 84 * 3600 } };
    for ([_]i64{ now, now + 76 * 3600, now + 84 * 3600 }, [_][]const u8{ "(3d12h)", "(8h)", "(elapsed)" }) |at, countdown| {
        const detail = try formatter.details(a, .{}, view, at, null, null);
        defer a.free(detail);
        try std.testing.expect(std.mem.find(u8, detail, "Status: unavailable (stale)") != null);
        try std.testing.expect(std.mem.find(u8, detail, countdown) != null);
    }
    var balance: q.View = .{ .provider = .deepseek, .status = .ready, .available = false, .cny = try q.Amount.parse("0.00") };
    const zero = try formatter.details(a, .{}, balance, now, null, null);
    defer a.free(zero);
    try std.testing.expect(std.mem.find(u8, zero, "Sufficient balance: no\nBalance (CNY): 0.00") != null);
    balance.cny = null;
    const missing = try formatter.details(a, .{}, balance, now, null, null);
    defer a.free(missing);
    try std.testing.expect(std.mem.find(u8, missing, "Balance (CNY)") == null);
}
test "model keeps effort and TPS waves while context percentage stays static" {
    const a = std.testing.allocator;
    const efforts = [_]shared.ReasoningEffort{ .unspecified, .unknown, .off, .minimal, .low, .medium, .high, .xhigh };
    for ([_]shared.activity.RateBand{ .slow, .standard, .fast, .unknown }) |band| {
        const palette = theme.modelPalette(band);
        for ([_]usize{ 0, 2, 11, std.math.maxInt(usize) }) |phase| {
            for ([_]u64{ 0, 80, 120 }) |now| {
                // Only the model flows; occupancy keeps its static color.
                var expected: std.Io.Writer.Allocating = .init(a);
                defer expected.deinit();
                for ("model", 0..) |byte, ordinal| {
                    try expected.writer.print("{s}{c}", .{ palette[(phase % palette.len + ordinal) % palette.len], byte });
                }
                try expected.writer.print("{s}@?\x1b[38;2;204;208;210m:2% {s}{s}{s}{s} ", .{ theme.reset, theme.reset, theme.command_pulse[(now / 80) % theme.command_pulse.len], activity.spinner(now), theme.reset });
                for (efforts) |effort| {
                    const value = try prompt(a, "model", .{ .tokens = 22807, .limit = 1000000, .estimated = 22807 }, 79, .{ .busy = true, .streaming = true, .now_ms = now, .phase = phase, .rate_band = band, .reasoning_effort = effort });
                    defer value.deinit(a);
                    try expectPromptStyle(expected.written(), value.styled);
                    const plain = try std.fmt.allocPrint(a, "model@?:2% {s} ", .{activity.spinner(now)});
                    defer a.free(plain);
                    try std.testing.expectEqualStrings(plain, value.plain);
                    try std.testing.expect(std.mem.find(u8, value.plain, "ctx") == null and std.mem.find(u8, value.plain, "/") == null);
                }
            }
        }
    }
    for (efforts) |effort| {
        const color = theme.effortColor(effort);
        const idle = try prompt(a, "model", .{ .tokens = 1, .limit = 1000, .estimated = 1 }, 79, .{ .reasoning_effort = effort });
        defer idle.deinit(a);
        const expected = try std.fmt.allocPrint(a, "{s}model{s}@?\x1b[38;2;204;208;210m:0%{s}" ++ theme.prompt_marker ++ ">" ++ theme.reset ++ " ", .{ color, theme.reset, theme.reset });
        defer a.free(expected);
        try expectPromptStyle(expected, idle.styled);
        try std.testing.expectEqualStrings("model@?:0%> ", idle.plain);
        const percent = try prompt(a, "", null, 79, .{ .reasoning_effort = effort });
        defer percent.deinit(a);
        try std.testing.expectEqualStrings("> ", percent.plain);
        try expectPromptStyle(theme.prompt_marker ++ ">" ++ theme.reset ++ " ", percent.styled);
        for (0..7) |columns| {
            for ([_]bool{ false, true }) |busy| {
                const narrow = try prompt(a, "model", null, columns, .{ .busy = busy, .now_ms = 80, .reasoning_effort = effort });
                defer narrow.deinit(a);
                try std.testing.expectEqualStrings(if (busy) "⠙ " else "> ", narrow.plain);
                try expectPromptStyle(if (busy) theme.command_pulse[1] ++ "⠙" ++ theme.reset ++ " " else theme.prompt_marker ++ ">" ++ theme.reset ++ " ", narrow.styled);
            }
        }
    }
}
test "running tool dot alternates independently of the composer spinner" {
    try text.initLocale();
    const a = std.testing.allocator;
    const output = @import("markdown_writer.zig");
    const value: Caption = .{ .kind = .bash, .label = "target" };
    for ([_]u64{ 0, 79, 80, 119, 120, 239, 360, 480, 840, 960, std.math.maxInt(u64) }) |now| {
        const color = theme.command_pulse[(now / 80) % theme.command_pulse.len];
        const icon = activity.spinner(now);
        const ending = try std.fmt.allocPrint(a, "{s}{s}{s} ", .{ color, icon, theme.reset });
        defer a.free(ending);
        const body = try commandText(a, value, running_glyph);
        defer a.free(body);
        const span = CommandSpan{ .start = 0, .end = body.len, .outcome = .pending, .label_start = commandPrefixLen(value, running_glyph) };
        const tool = try commandLine(a, body, &.{span}, 80, null, .{ .now_ms = now });
        defer a.free(tool);
        const dot = theme.runningDot(.dark, now);
        const tool_prefix = try std.mem.concat(a, u8, &.{ theme.reset, dot.tone, dot.glyph, theme.tool_name, " bash " });
        defer a.free(tool_prefix);
        try std.testing.expect(std.mem.startsWith(u8, tool, tool_prefix));
        try std.testing.expectEqual(text.width(body), output.displayWidth(tool));
        for ([_]usize{ 0, 7, 12, 15, 80 }) |columns| for ([_]shared.activity.RateBand{ .slow, .fast, .unknown }) |band| {
            const rendered = try prompt(a, "model", .{ .tokens = 10, .limit = 100 }, columns, .{ .busy = true, .streaming = true, .now_ms = now, .phase = 7, .rate_band = band, .reasoning_effort = .high });
            defer rendered.deinit(a);
            try expectPromptSuffix(rendered.styled, ending);
            try std.testing.expectEqual(text.width(rendered.plain), output.displayWidth(rendered.styled));
            try std.testing.expect(text.width(rendered.plain) <= @max(columns, 2));
        };
    }
}
test "bash keeps a single separator when a long cd command crosses the old width threshold" {
    try text.initLocale();
    const a = std.testing.allocator;
    const value: Caption = .{ .kind = .bash, .label = "cd /usr/local/sample/project && ls docs/*.md docs/*.json 2>/dev/null" };
    for ([_]Outcome{ .pending, .success, .failed }) |outcome| {
        const glyph = if (outcome == .pending) running_glyph else statusGlyph(outcome);
        const body = try commandText(a, value, glyph);
        defer a.free(body);
        const span = CommandSpan{ .start = 0, .end = body.len, .outcome = outcome, .label_start = commandPrefixLen(value, glyph) };
        for ([_]usize{ 47, 48, 80, 120 }) |cols| {
            const line = try commandLine(a, body, &.{span}, cols, 250, .{ .now_ms = 0 });
            defer a.free(line);
            const visible = try visibleRow(a, line);
            defer a.free(visible);
            try std.testing.expect(std.mem.startsWith(u8, visible[text.nextCluster(visible, 0, 0).end..], " bash cd /usr/local/"));
            try std.testing.expectEqual(cols, text.width(visible));
            try std.testing.expect(std.mem.endsWith(u8, visible, "  250ms"));
        }
    }
}
test "all four tool rows flow without moving glyphs, columns or widths" {
    try text.initLocale();
    const a = std.testing.allocator;
    const output = @import("markdown_writer.zig");
    for ([_]activity.Tool{ .bash, .read, .write, .memory }) |kind| {
        const value: Caption = .{ .kind = kind, .label = "operation target" };
        const name = activity.toolName(kind);
        const active_body = try commandText(a, value, running_glyph);
        defer a.free(active_body);
        const settled_body = try commandText(a, value, statusGlyph(.success));
        defer a.free(settled_body);
        const active_span = CommandSpan{ .start = 0, .end = active_body.len, .outcome = .pending, .label_start = commandPrefixLen(value, running_glyph) };
        const start = try commandLine(a, active_body, &.{active_span}, 100, null, .{ .now_ms = 0 });
        defer a.free(start);
        const later = try commandLine(a, active_body, &.{active_span}, 100, null, .{ .now_ms = 0, .flow_elapsed_ms = 80 });
        defer a.free(later);
        // The band moved, yet every frame keeps the same glyphs and columns.
        try std.testing.expect(!std.mem.eql(u8, start, later));
        // The command band never recolors the marker or tool name.
        const head_prefix = try std.fmt.allocPrint(a, "{s}{s}{s}{s} {s} ", .{ theme.reset, theme.runningDot(.dark, 0).tone, theme.steady_dot.glyph, theme.tool_name, name });
        defer a.free(head_prefix);
        try std.testing.expect(std.mem.startsWith(u8, start, head_prefix));
        try std.testing.expectEqual(text.width(active_body), output.displayWidth(start));
        try std.testing.expectEqual(output.displayWidth(start), output.displayWidth(later));
        // The settled row keeps the same one-column slot with its outcome glyph.
        try std.testing.expectEqual(text.width(settled_body), text.width(active_body));
        // The band bounces over the command body: the last command column is
        // fully lit at the turn. One full sweep reproduces the first frame.
        const width = output.displayWidth("operation target");
        const tail = try commandLine(a, active_body, &.{active_span}, 100, null, .{ .now_ms = 40 * (width - 1) });
        defer a.free(tail);
        const tail_prefix = try std.fmt.allocPrint(a, "{s}{s}{s}", .{ theme.flow_band[0], "operation target"[15..], theme.reset });
        defer a.free(tail_prefix);
        try std.testing.expect(std.mem.endsWith(u8, tail, tail_prefix));
        const again = try commandLine(a, active_body, &.{active_span}, 100, null, .{ .now_ms = 0, .flow_elapsed_ms = 40 * (2 * (width - 1)) });
        defer a.free(again);
        try std.testing.expectEqualStrings(start, again);
        // A settled row never flows, whatever clock the caller holds.
        const done_span = CommandSpan{ .start = 0, .end = settled_body.len, .outcome = .success, .label_start = commandPrefixLen(value, statusGlyph(.success)) };
        const done = try commandLine(a, settled_body, &.{done_span}, 100, null, .{ .now_ms = 120 });
        defer a.free(done);
        const expected = try std.fmt.allocPrint(a, "{s}{s}{s}{s} {s} {s}{s}{s}", .{ theme.reset, theme.muted, statusGlyph(.success), theme.muted, name, theme.muted, "operation target", theme.reset });
        defer a.free(expected);
        try std.testing.expectEqualStrings(expected, done);
        for (theme.flow_band) |tone| try std.testing.expect(std.mem.indexOf(u8, done, tone) == null);
    }
    try std.testing.expectEqualStrings("read_file", activity.toolName(.read));
    try std.testing.expectEqualStrings("write_file", activity.toolName(.write));
    try std.testing.expectEqualStrings("memory", activity.toolName(.memory));
}
test "tool details survive old cutoffs and rows clip at full width with complete clusters and dots" {
    try text.initLocale();
    const a = std.testing.allocator;
    const output = @import("markdown_writer.zig");
    for ([_][]const u8{ "bash", "read_file", "write_file", "memory" }) |name| {
        const long_detail: [260]u8 = @splat('a');
        const args = if (std.mem.eql(u8, name, "bash")) try std.fmt.allocPrint(a, "{{\"command\":\"{s}\"}}", .{long_detail[0..]}) else if (std.mem.eql(u8, name, "memory")) try std.fmt.allocPrint(a, "{{\"action\":\"read\",\"topic\":\"{s}\"}}", .{long_detail[0..]}) else try std.fmt.allocPrint(a, "{{\"path\":\"{s}\"}}", .{long_detail[0..]});
        defer a.free(args);
        const value = try caption(a, name, args);
        defer value.deinit(a);
        try std.testing.expect(value.label.len >= 260);
        const body = try commandText(a, value, statusGlyph(.pending));
        defer a.free(body);
        for ([_]usize{ 0, 1, 4, 10, 80, 200, 512 }) |columns| {
            const line = try commandLine(a, body, &.{CommandSpan{ .start = 0, .end = body.len, .outcome = .pending }}, columns, null, .{ .now_ms = 80 });
            defer a.free(line);
            try std.testing.expect(output.displayWidth(line) <= commandColumns(columns));
            try std.testing.expect(std.unicode.utf8ValidateSlice(line));
            if (columns >= 10 and columns <= 200) try std.testing.expect(std.mem.endsWith(u8, line, "..." ++ theme.reset));
        }
    }
    const body = "r 中文é repeated-path 中文é repeated-path 中文é repeated-path";
    const line = try commandLine(a, body, &.{CommandSpan{ .start = 0, .end = body.len, .outcome = .pending }}, 80, null, .{ .now_ms = 120 });
    defer a.free(line);
    try std.testing.expect(output.displayWidth(line) <= 80);
    try std.testing.expect(std.unicode.utf8ValidateSlice(line));
    try std.testing.expectEqual(@as(usize, 100), commandColumns(100));
    try std.testing.expectEqual(@as(usize, 79), commandColumns(79));
    for (0..128) |columns| try std.testing.expectEqual(columns, commandColumns(columns));
    try std.testing.expect(commandColumns(std.math.maxInt(usize)) <= std.math.maxInt(usize));
    const memory = try caption(a, "memory", "{\"action\":\"write\",\"topic\":\"core\",\"content\":\"hidden-body\"}");
    defer memory.deinit(a);
    try std.testing.expectEqualStrings("write core.md", memory.label);
    const missing = try caption(a, "memory", "{\"action\":\"invented\"}");
    defer missing.deinit(a);
    try std.testing.expectEqualStrings("(operation unavailable)", missing.label);
}
test "command duration stays last and inside the row width for every outcome" {
    try text.initLocale();
    const a = std.testing.allocator;
    const output = @import("markdown_writer.zig");
    const cases = [_]struct { ms: u64, suffix: []const u8 }{
        .{ .ms = 7, .suffix = "7ms" },
        .{ .ms = 1234, .suffix = "1.23s" },
        .{ .ms = 62000, .suffix = "1m02s" },
        .{ .ms = std.math.maxInt(u64), .suffix = "307445734561825m51s" },
    };
    for ([_]Outcome{ .pending, .success, .failed, .canceled }) |outcome| {
        const body = try commandText(a, .{ .kind = .bash, .label = "echo 中文é very-long-command 中文é very-long-command 中文é tail" }, statusGlyph(outcome));
        defer a.free(body);
        for (cases) |case| {
            const ending = try std.fmt.allocPrint(a, "  {s}{s}", .{ case.suffix, theme.reset });
            defer a.free(ending);
            for ([_]usize{ 0, 1, 7, 12, 16, 40, 79, 200 }) |columns| {
                const line = try commandLine(a, body, &.{CommandSpan{ .start = 0, .end = body.len, .outcome = outcome }}, columns, case.ms, .{ .now_ms = 120 });
                defer a.free(line);
                try std.testing.expect(output.displayWidth(line) <= commandColumns(columns));
                try std.testing.expect(std.unicode.utf8ValidateSlice(line));
                if (columns == 79 and case.ms == 62000)
                    try std.testing.expectEqual(false, std.mem.find(u8, line, "  running  ") != null);
                if (commandColumns(columns) >= case.suffix.len + 6) try std.testing.expect(std.mem.endsWith(u8, line, ending));
            }
        }
    }
}
test "only the executing row flows while completed spans stay static and clipped safely" {
    const a = std.testing.allocator;
    const body = "> sleep 1";
    const spans = &.{CommandSpan{ .start = 0, .end = body.len, .outcome = .pending }};
    const first = try commandLine(a, body, spans, 79, null, .{ .now_ms = 0 });
    defer a.free(first);
    const second = try commandLine(a, body, spans, 79, null, .{ .now_ms = 180 });
    defer a.free(second);
    try std.testing.expect(!std.mem.eql(u8, first, second));
    // Only the command body joins the band.
    try std.testing.expect(std.mem.startsWith(u8, first, theme.reset ++ (comptime theme.runningDot(.dark, 0).tone) ++ ">"));
    try std.testing.expect(std.mem.find(u8, first, theme.flow_band[0]) != null);
    // A clip that eats the icon cannot fabricate one: no prefix, no flow.
    const narrow = try commandLine(a, "r long-path", &.{CommandSpan{ .start = 0, .end = "r long-path".len, .outcome = .pending }}, 3, null, .{ .now_ms = 1 });
    defer a.free(narrow);
    try std.testing.expect(std.unicode.utf8ValidateSlice(narrow));
    try std.testing.expectEqualStrings(theme.muted ++ "..." ++ theme.reset, narrow);
    for ([_]Outcome{ .success, .failed, .canceled }) |outcome| {
        const complete = &.{CommandSpan{ .start = 0, .end = body.len, .outcome = outcome }};
        const one = try commandLine(a, body, complete, 79, null, .{ .now_ms = 0 });
        defer a.free(one);
        const two = try commandLine(a, body, complete, 79, null, .{ .now_ms = 180 });
        defer a.free(two);
        try std.testing.expectEqualStrings(one, two);
    }
}
test "executing rows keep every column after the static status slot while the band moves" {
    try text.initLocale();
    const a = std.testing.allocator;
    const times = [_]u64{ 0, 40, 80, 120, 160, 200, 240, 280, 480, 720, 960, std.math.maxInt(u64) };
    for ([_]activity.Tool{ .bash, .read, .write, .memory, .background, .other }) |kind| {
        const value: Caption = .{ .kind = kind, .label = "operation 中文 target" };
        const name = activity.toolName(kind);
        const active_body = try commandText(a, value, running_glyph);
        defer a.free(active_body);
        const settled_body = try commandText(a, value, statusGlyph(.success));
        defer a.free(settled_body);
        const held_body = try commandText(a, value, statusGlyph(.pending));
        defer a.free(held_body);
        const active_span = CommandSpan{ .start = 0, .end = active_body.len, .outcome = .pending, .label_start = commandPrefixLen(value, running_glyph) };
        const done_span = CommandSpan{ .start = 0, .end = settled_body.len, .outcome = .success, .label_start = commandPrefixLen(value, statusGlyph(.success)) };
        const done = try commandLine(a, settled_body, &.{done_span}, 80, 250, .{ .now_ms = 900 });
        defer a.free(done);
        const done_visible = try visibleRow(a, done);
        defer a.free(done_visible);
        const done_suffix = done_visible[text.nextCluster(done_visible, 0, 0).end + 1 ..];
        var lit: [theme.flow_band.len]bool = @splat(false);
        for (times) |now| {
            const line = try commandLine(a, active_body, &.{active_span}, 80, 250, .{ .now_ms = now });
            defer a.free(line);
            const visible = try visibleRow(a, line);
            defer a.free(visible);
            // Only the one-column status slot changes glyph; the tool name,
            // command and timer keep their exact columns on every frame.
            try std.testing.expectEqualStrings(done_suffix, visible[text.nextCluster(visible, 0, 0).end + 1 ..]);
            try std.testing.expectEqual(text.styledWidth(done), text.styledWidth(line));
            for (theme.flow_band, 0..) |tone, index| {
                if (std.mem.indexOf(u8, line, tone) != null) lit[index] = true;
            }
        }
        // The band sweeps with several distinct levels over its run.
        var shades: usize = 0;
        for (lit) |seen| shades += @intFromBool(seen);
        try std.testing.expect(shades >= 4);
        // Generation keeps the muted waiting marker until execution starts.
        for ([_]u64{ 0, 180, 900, std.math.maxInt(u64) }) |now| {
            const held_span = CommandSpan{ .start = 0, .end = held_body.len, .outcome = .pending, .generating = true, .label_start = commandPrefixLen(value, statusGlyph(.pending)) };
            const generating = try commandLine(a, held_body, &.{held_span}, 80, null, .{ .now_ms = now });
            defer a.free(generating);
            const expected = try std.fmt.allocPrint(a, "{s}{s}·{s} {s} {s}{s}{s}", .{ theme.reset, theme.muted, theme.tool_name, name, theme.muted, "operation 中文 target", theme.reset });
            defer a.free(expected);
            try std.testing.expectEqualStrings(expected, generating);
            for (theme.flow_band) |tone| try std.testing.expect(std.mem.indexOf(u8, generating, tone) == null);
        }
    }
}
test "long byte capped paths use complete clusters and only ascii truncation dots" {
    try text.initLocale();
    const a = std.testing.allocator;
    const suffix: [30]u8 = @splat('b');
    for ([_]usize{ 497, 510, 511 }) |count| {
        const start = try a.alloc(u8, count);
        defer a.free(start);
        @memset(start, 'a');
        const args = try std.fmt.allocPrint(a, "{{\"path\":\"{s}é{s}\"}}", .{ start, suffix[0..] });
        defer a.free(args);
        const value = try caption(a, "read_file", args);
        defer value.deinit(a);
        try std.testing.expect(value.label.len <= 512);
        const body = try commandText(a, value, statusGlyph(.success));
        defer a.free(body);
        const row = try commandLine(a, body, &.{.{ .start = 0, .end = body.len, .outcome = .success }}, 1000, null, null);
        defer a.free(row);
        try std.testing.expect(std.mem.indexOf(u8, row, "[truncated]") == null);
        try std.testing.expect(std.mem.indexOf(u8, row, "e...") == null);
        try std.testing.expect(std.mem.indexOf(u8, row, "...") != null);
        if (count == 497) try std.testing.expect(std.mem.indexOf(u8, row, "é") != null);
    }
    const literal = try caption(a, "read_file", "{\"path\":\"literal[truncated]file\"}");
    defer literal.deinit(a);
    try std.testing.expectEqualStrings("literal[truncated]file", literal.label);
}
test "all tool outcome prefixes are colored without recoloring summaries or durations" {
    const a = std.testing.allocator;
    for ([_]activity.Tool{ .bash, .read, .memory, .write }) |kind| {
        for ([_]Outcome{ .success, .failed, .canceled, .denied, .skipped, .not_started, .unknown }) |outcome| {
            const value: Caption = .{ .kind = kind, .label = "operation target" };
            const name = activity.toolName(kind);
            const body = try commandText(a, value, statusGlyph(outcome));
            defer a.free(body);
            const label_start = commandPrefixLen(value, statusGlyph(outcome));
            const spans = &.{CommandSpan{ .start = 0, .end = body.len, .outcome = outcome, .label_start = label_start }};
            const line = try commandLine(a, body, spans, 100, 250, .{ .now_ms = 0 });
            defer a.free(line);
            const color = switch (outcome) {
                .success => theme.muted,
                .failed => theme.failure,
                .canceled, .skipped, .not_started => theme.muted,
                .denied, .unknown => theme.warning,
                .pending => unreachable,
            };
            const spaces: [100]u8 = @splat(' ');
            const gap = spaces[0 .. 100 - text.width(body) - "  250ms".len];
            const expected = try std.fmt.allocPrint(a, "{s}{s}{s}{s} {s} {s}{s}{s}{s}{s}  250ms{s}", .{ theme.reset, color, statusGlyph(outcome), if (outcome == .denied) theme.warning else if (outcome == .success) theme.muted else theme.tool_name, name, outcomeColor(outcome), "operation target", theme.reset, gap, theme.duration, theme.reset });
            defer a.free(expected);
            try std.testing.expectEqualStrings(expected, line);
            // The tool name always separates the status from the command.
            try std.testing.expect(!std.mem.eql(u8, color, theme.tool_name));
            try std.testing.expect(!std.mem.eql(u8, theme.tool_name, outcomeColor(outcome)));
            try std.testing.expect(!std.mem.eql(u8, theme.thinking, color));
            try std.testing.expect(!std.mem.eql(u8, theme.thinking, outcomeColor(outcome)));
            // Three columns cannot keep the icon, so the row is dots only.
            const clipped = try commandLine(a, body, spans, 3, 250, .{ .now_ms = 0 });
            defer a.free(clipped);
            const clipped_expected = try std.fmt.allocPrint(a, "{s}...{s}", .{ outcomeColor(outcome), theme.reset });
            defer a.free(clipped_expected);
            try std.testing.expectEqualStrings(clipped_expected, clipped);
        }
    }
}
test "individual command rows retain their icons and own outcome prefix colors" {
    const a = std.testing.allocator;
    const body = "> date ✗ error";
    const line = try commandLine(a, body, &.{.{ .start = 0, .end = body.len, .outcome = .failed }}, 79, null, null);
    defer a.free(line);
    const success = "> pwd";
    const success_line = try commandLine(a, success, &.{.{ .start = 0, .end = success.len, .outcome = .success }}, 79, null, null);
    defer a.free(success_line);
    try std.testing.expect(std.mem.find(u8, line, theme.reset ++ theme.failure ++ ">" ++ theme.failure ++ " date ✗ error") != null);
    try std.testing.expect(std.mem.find(u8, success_line, theme.reset ++ theme.muted ++ ">" ++ theme.muted ++ " pwd") != null);
    try std.testing.expect(std.mem.find(u8, line, "pwd") == null);
    try std.testing.expect(std.mem.find(u8, success_line, "date") == null);
    try std.testing.expect(std.mem.findScalar(u8, line, '\n') == null);
    try std.testing.expect(std.mem.findScalar(u8, success_line, '\n') == null);
    const clipped = try commandLine(a, body, &.{.{ .start = 0, .end = body.len, .outcome = .failed }}, 10, null, null);
    defer a.free(clipped);
    try std.testing.expect(std.mem.endsWith(u8, clipped, "..." ++ theme.reset));
}
test "usage details show the precise context source or unknown" {
    const a = std.testing.allocator;
    const formatter = @import("usage.zig");
    for ([_]?shared.ContextSnapshot{ .{ .tokens = 307, .estimated = 651, .limit = 1000 }, .{ .tokens = 0, .limit = 1000 }, null }, [_][]const u8{ "Context (estimated): 65.1% (651/1000 tokens)", "Context (reported): 0.0% (0/1000 tokens)", "Context: unknown" }) |snapshot, expected| {
        const panel = try formatter.details(a, .{}, .{}, 5000, snapshot, null);
        defer a.free(panel);
        try std.testing.expectEqualStrings(expected, panel[std.mem.lastIndexOfScalar(u8, panel, '\n').? + 1 ..]);
    }
}

test "usage availability names the provider-specific allowance" {
    const a = std.testing.allocator;
    for ([_]@import("../core/providers.zig").Id{ .deepseek, .openai_codex, .opencode_go }, [_][]const u8{
        "Sufficient balance: yes", "Standard usage allowed: yes", "Subscription quota available: yes",
    }) |provider, label| {
        const doc = try @import("usage.zig").details(a, .{}, .{ .provider = provider, .status = .ready, .available = true }, 0, null, null);
        defer a.free(doc);
        try std.testing.expect(std.mem.find(u8, doc, label) != null);
        try std.testing.expect(std.mem.find(u8, doc, "Token counts are partial.") == null);
    }
}
