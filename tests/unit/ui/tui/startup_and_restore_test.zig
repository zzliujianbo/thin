// Real nonblocking terminal for the suffix and frame; only the first write is
// capped so its byte boundary (including inside a UTF-8 scalar) is deterministic.
const StartupTestPty = struct {
    master: c_int,
    term: terminal_module.Terminal,

    fn init(rows: u16) !StartupTestPty {
        var size = std.mem.zeroes(std.c.winsize);
        size.col = 80;
        size.row = rows;
        var master: c_int = undefined;
        var slave: c_int = undefined;
        try std.testing.expectEqual(@as(c_int, 0), @import("../platform/terminal_abi.zig").openpty(&master, &slave, null, null, &size));
        errdefer _ = std.c.close(master);
        errdefer _ = std.c.close(slave);
        const flags = std.c.fcntl(master, std.c.F.GETFL);
        try std.testing.expect(flags >= 0 and std.c.fcntl(master, std.c.F.SETFL, flags | @as(c_int, @bitCast(std.c.O{ .NONBLOCK = true }))) >= 0);
        var term = try terminal_module.Terminal.fromFd(slave, false);
        errdefer term.deinit();
        var enter: [256]u8 = undefined;
        _ = try captureExitBytes(master, &enter);
        return .{ .master = master, .term = term };
    }

    fn deinit(pty: *StartupTestPty) void {
        const slave = pty.term.fd;
        pty.term.deinit();
        _ = std.c.close(slave);
        _ = std.c.close(pty.master);
    }

    fn narrow(pty: *StartupTestPty) !void {
        var size = std.mem.zeroes(std.c.winsize);
        size.col = 16;
        size.row = 12;
        try std.testing.expectEqual(@as(c_int, 0), @import("../platform/posix_terminal.zig").setSize(pty.master, &size));
    }

    const Prefix = struct {
        term: *terminal_module.Terminal,
        limit: usize,
        fn write(s: @This(), bytes: []const u8) !usize {
            return s.term.write(bytes[0..@min(bytes.len, s.limit)]);
        }
    };
};

test "startup SSH welcome Ctrl-D drains only a started UTF-8 suffix on owned PTY" {
    for (0..3) |case| {
        var pty = try StartupTestPty.init(12);
        defer pty.deinit();
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        ui.terminal = &pty.term;
        ui.size = pty.term.size();
        ui.natural_flow = true;
        ui.startup = try .initSsh(ui.allocator, .daemon, ui.size.columns, .{ .peer = "::1", .project = "/中文" });
        const line = &ui.startup.?;
        const wanted = try ui.allocator.dupe(u8, line.buffer()[0..line.len]);
        defer ui.allocator.free(wanted);
        const cut = switch (case) {
            0 => 0, // No startup bytes: don't start the welcome on exit.
            1 => std.mem.find(u8, wanted, "中").? + 1,
            else => wanted.len, // Complete welcome, zero frame bytes: don't replay.
        };
        try ui.draw();
        _ = try line.flush(StartupTestPty.Prefix{ .term = &pty.term, .limit = cut });
        try std.testing.expectEqual(cut, line.sent);
        try pty.narrow();
        ui.resize(pty.term.size());
        try ui.draw(); // Even a newly staged narrow composer is not authorized.
        try testExitEmptyComposer(&ui);
        try ui.drainExit();
        try std.testing.expect(ui.tail_snapshot == null and ui.frame_offset == 0 and ui.frame.len != 0 and ui.exitQuota() == null);
        try std.testing.expectEqual(@as(u8, 0), try finishExit(&pty.term, 0, ui.exitQuota(), interrupt.signal));
        var bytes: [2048]u8 = undefined;
        const output = bytes[0..try captureExitBytes(pty.master, &bytes)];
        const restore = std.mem.findScalar(u8, output, 0x18) orelse return error.MissingTerminalRestore;
        try std.testing.expectEqualStrings(if (case == 0) "" else wanted, output[0..restore]);
        try std.testing.expect(std.unicode.utf8ValidateSlice(output) and std.mem.find(u8, output, terminal_module.sync_begin) == null);
        try std.testing.expect(std.mem.find(u8, output, "Balance:") == null and std.mem.find(u8, output, "Quota:") == null);
    }
}

test "startup SSH welcome Ctrl-D stops a backpressured suffix without advancing or replaying" {
    const Stalled = struct {
        writes: usize = 0,
        suffix: []const u8,
        fn write(s: *@This(), bytes: []const u8) !usize {
            s.writes += 1;
            try std.testing.expect(s.writes <= 128 and bytes.ptr == s.suffix.ptr and bytes.len == s.suffix.len);
            return 0;
        }
        fn wait(_: *@This(), writable: bool, ms: c_int) !void {
            try std.testing.expect(writable and ms == 2);
        }
    };
    var line = try Ui.StartupLine.initSsh(std.testing.allocator, .daemon, 80, .{ .peer = null, .project = "/中文" });
    defer line.releaseWelcome(std.testing.allocator);
    const sent = std.mem.find(u8, line.buffer()[0..line.len], "中").? + 1;
    line.sent = sent;
    var stalled: Stalled = .{ .suffix = line.buffer()[sent..line.len] };
    try line.drainStarted(std.testing.io, &stalled);
    try std.testing.expect(stalled.writes != 0 and line.sent == sent);
}

test "startup SSH welcome continues at narrow width without overwriting scrollback or first composer" {
    for ([_]usize{ 0, 10 }) |origin| {
        var pty = try StartupTestPty.init(12);
        defer pty.deinit();
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        ui.terminal = &pty.term;
        ui.size = pty.term.size();
        ui.entry_origin = .{ .size = ui.size, .row = origin };
        ui.connection.current_fn = FixtureConnection.configuredCurrent;
        ui.natural_flow = true;
        ui.startup = try .initSsh(ui.allocator, .daemon, ui.size.columns, .{ .peer = "::1", .project = "/0123456789ABCDEF" });
        try ui.draw();
        const line = &ui.startup.?;
        try std.testing.expect(!try line.flush(StartupTestPty.Prefix{ .term = &pty.term, .limit = Ui.StartupLine.begin.len + 3 }));
        try pty.narrow();
        ui.resize(pty.term.size());
        try std.testing.expect(ui.frame.len == 0 and ui.tail_snapshot == null and !line.adjacent);
        try ui.draw();
        try ui.writeFrame(); // Finishes the old suffix, then writes and ACKs the first 16-column frame.
        try std.testing.expect(ui.tail_snapshot != null and ui.tail_size.columns == 16 and ui.frame.len == 0);
        var bytes: [4096]u8 = undefined;
        const output = bytes[0..try captureExitBytes(pty.master, &bytes)];
        // Only 'Con' was visible at resize. Nothing written before resize
        // needed reflow, so replay at the final width models both segments.
        var screen: @import("../tests/regular_screen.zig").Screen = .{ .columns = 16, .rows = 12, .row = origin };
        try screen.replay("prior");
        try screen.replay(output);
        const rows = [_][]const u8{ "prior", "Connected to Thi", "n via SSH", "Client IP: ::1", "Project: /012345", "6789ABCDEF", "Mode: daemon" };
        for (rows, origin..) |want, i| {
            const actual = if (i < screen.history_len) &screen.history[i] else &screen.grid[i - screen.history_len];
            try std.testing.expectEqualStrings(want, std.mem.trimEnd(u8, actual, " "));
            try std.testing.expectEqual(@as(usize, 1), screen.count(want));
        }
        const composer_row = origin + rows.len - 1 + ui.tail_height;
        try std.testing.expectEqual(composer_row, screen.history_len + screen.row);
        try std.testing.expectEqual(composer_row -| (screen.rows - 1), screen.history_len);
        try std.testing.expectEqual(origin != 0, screen.history_len != 0);
        try std.testing.expectEqualStrings("fix...@?> ", screen.grid[screen.row][0..screen.col]);
    }
}

test "startup mode byte progress survives resize without acknowledging the interrupted frame" {
    const Sink = struct {
        writer: *Io.Writer,
        limit: usize,
        fn write(s: @This(), bytes: []const u8) !usize {
            const n = @min(bytes.len, s.limit);
            try s.writer.writeAll(bytes[0..n]);
            return n;
        }
    };
    const line = Ui.StartupLine.init(.daemon, 80);
    // Every byte boundary of the native line, then a partial write of the
    // ordinary frame. A second resize back to the old width grants no ACK.
    for (0..line.len + 2) |cut| {
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        ui.natural_flow = true;
        ui.startup = line;
        _ = try ui.add(.user, "canonical marker");
        var bytes: [4096]u8 = undefined;
        var wire = Io.Writer.fixed(&bytes);
        try ui.draw();
        const complete = try ui.startup.?.flush(Sink{ .writer = &wire, .limit = cut });
        try std.testing.expectEqual(cut >= line.len, complete);
        if (cut > line.len) {
            try wire.writeAll(ui.frame[0..1]);
            ui.frame_offset = 1;
        }
        const initial = ui.size;
        ui.resize(.{ .columns = 10, .rows = initial.rows });
        // Only a zero-byte write can refit the header. A partly written
        // escape or word must keep its original, immutable suffix.
        try std.testing.expectEqual(@as(usize, if (cut == 0) 2 else 1), ui.startup.?.rows);
        ui.resize(initial);
        try std.testing.expectEqual(cut == 0, ui.startup.?.adjacent);
        try std.testing.expect(!ui.records.items[0].output and ui.tail_snapshot == null and ui.menu_history == null and !ui.frame_fresh);
        try wire.writeAll(ui.resize_rescue);
        ui.resize_rescue = "";
        try ui.draw();
        try std.testing.expect(try ui.startup.?.flush(Sink{ .writer = &wire, .limit = bytes.len }));
        try wire.writeAll(ui.frame);
        try std.testing.expect(!ui.records.items[0].output);
        testAcknowledgeFullFrame(&ui);
        try std.testing.expect(ui.records.items[0].output and !ui.startup.?.adjacent);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, wire.buffered(), line.bytes[0..line.len]));
        var screen: @import("../tests/regular_screen.zig").Screen = .{};
        try screen.replay("prior-shell");
        try screen.replay(wire.buffered());
        for ([_][]const u8{ "prior-shell", "Mode: daemon", "canonical marker" }) |marker|
            try std.testing.expectEqual(@as(usize, 1), screen.count(marker));
    }
}

test "startup mode stops reserving a menu row after reflow even at the original size" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.size.rows = 7;
    ui.natural_flow = true;
    ui.startup = .init(.foreground, ui.size.columns);
    ui.startup.?.sent = ui.startup.?.len;
    ui.connection.current_fn = FixtureConnection.configuredCurrent;
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("/", .{ .context = &ui, .emit_fn = Ui.key });
    try ui.draw();
    try std.testing.expectEqual(@as(usize, 6), ui.frame_height);
    testAcknowledgeFullFrame(&ui);
    const original = ui.size;
    ui.resize(.{ .columns = original.columns + 1, .rows = original.rows });
    ui.resize(original);
    try Ui.key(&ui, .down);
    try ui.draw();
    try std.testing.expectEqual(@as(usize, 7), ui.frame_height);
}

test "startup mode exit after closing menu keeps ACKed canonical rows" {
    for ([_]bool{ false, true }) |with_history| {
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        ui.size.rows = 7;
        ui.natural_flow = true;
        ui.startup = .init(.foreground, ui.size.columns);
        ui.connection.current_fn = FixtureConnection.configuredCurrent;
        var screen: @import("../tests/regular_screen.zig").Screen = .{ .rows = 7 };
        try screen.replay("prior-shell");
        try screen.replay(ui.startup.?.bytes[0..ui.startup.?.len]);
        ui.startup.?.sent = ui.startup.?.len;
        if (with_history) _ = try ui.add(.user, "keep canon");
        try replayToolFrame(&ui, &screen);
        const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
        try ui.parser.feed("/", sink);
        try replayToolFrame(&ui, &screen);
        try Ui.key(&ui, .escape);
        try Ui.key(&ui, .clear);
        try replayToolFrame(&ui, &screen);
        if (with_history) try std.testing.expect(ui.menu_history.?.borrowed.len != 0);
        try exitDisplayedComposer(&ui, &screen, "shell-next");
        try std.testing.expectEqual(@as(usize, @intFromBool(with_history)), screen.count("keep canon"));
        for ([_][]const u8{ "prior-shell", "Mode: foreground", "shell-next" }) |marker|
            try std.testing.expectEqual(@as(usize, 1), screen.count(marker));
    }
}

test "idle exit retains short conversation and places shell below its composer" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    ui.connection.current_fn = FixtureConnection.configuredCurrent;
    try screen.replay("short-prior\r\n");
    try replayToolFrame(&ui, &screen);
    const user = try ui.add(.user, "short-user");
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(ui.records.items[user].output);
    const answer = try ui.add(.assistant, "short-answer");
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(ui.records.items[answer].output);
    ui.setNotice(.warning, "short-footer");
    ui.observeAdvisories();
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(ui.records.items[ui.records.items.len - 1].output);
    try exitDisplayedComposer(&ui, &screen, "short-shell");
    for ([_][]const u8{ "short-prior", "short-user", "short-answer", "short-footer", "short-shell" }) |marker|
        try std.testing.expectEqual(@as(usize, 1), screen.count(marker));
}
test "idle exit retains long conversation paragraph gaps and native history" {
    const a = std.testing.allocator;
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    ui.connection.current_fn = FixtureConnection.configuredCurrent;
    try screen.replay("previous-shell\r\n");
    try replayToolFrame(&ui, &screen);
    const user = try ui.add(.user, "unique-user-marker");
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(ui.records.items[user].output);
    var body: Io.Writer.Allocating = .init(a);
    defer body.deinit();
    for (0..80) |i| try body.writer.print("unique-line-{d:0>3}\n", .{i});
    try body.writer.writeAll("paragraph-first\n\nparagraph-last");
    const answer = try ui.add(.assistant, body.written());
    ui.setNotice(.warning, "footer-error-marker");
    ui.observeAdvisories();
    const footer_record = ui.records.items.len - 1;
    for (0..128) |_| {
        try replayToolFrame(&ui, &screen);
        if (ui.records.items[answer].output and ui.records.items[footer_record].output) break;
    }
    try std.testing.expect(ui.records.items[answer].output and ui.records.items[footer_record].output);
    try std.testing.expect(screen.history_len != 0);
    var before_first: ?usize = null;
    var before_last: ?usize = null;
    for (screen.grid[0..screen.rows], 0..) |line, index| {
        if (std.mem.indexOf(u8, &line, "paragraph-first") != null) before_first = index;
        if (std.mem.indexOf(u8, &line, "paragraph-last") != null) before_last = index;
    }
    try std.testing.expect(before_first != null and before_last != null and before_last.? > before_first.? + 1);
    const gap_before = screen.grid[before_first.? + 1];
    try exitDisplayedComposer(&ui, &screen, "shell-after-conversation");
    try std.testing.expectEqual(@as(usize, 1), screen.count("previous-shell"));
    try std.testing.expectEqual(@as(usize, 1), screen.count("unique-user-marker"));
    for (0..80) |i| {
        var marker: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&marker, "unique-line-{d:0>3}", .{i});
        try std.testing.expectEqual(@as(usize, 1), screen.count(name));
    }
    try std.testing.expectEqual(@as(usize, 1), screen.count("paragraph-first"));
    try std.testing.expectEqual(@as(usize, 1), screen.count("paragraph-last"));
    try std.testing.expectEqual(@as(usize, 1), screen.count("footer-error-marker"));
    var first: ?usize = null;
    var last: ?usize = null;
    var footer: ?usize = null;
    for (screen.grid[0..screen.rows], 0..) |line, index| {
        if (std.mem.indexOf(u8, &line, "paragraph-first") != null) first = index;
        if (std.mem.indexOf(u8, &line, "paragraph-last") != null) last = index;
        if (std.mem.indexOf(u8, &line, "footer-error-marker") != null) footer = index;
    }
    try std.testing.expect(first != null and last != null and footer != null);
    try std.testing.expect(last.? > first.? + 1);
    try std.testing.expectEqualSlices(u8, &gap_before, &screen.grid[first.? + 1]);
    try std.testing.expect(last.? < footer.? and footer.? < screen.row - 1);
    try std.testing.expectEqual(@as(usize, 1), screen.count("shell-after-conversation"));
}
test "natural exit preserves a canonical gap at the scrollback boundary" {
    const a = std.testing.allocator;
    const Screen = @import("../tests/regular_screen.zig").Screen;
    const Locate = struct {
        fn row(screen: *const Screen, marker: []const u8) !usize {
            var result: ?usize = null;
            for (screen.history[0..screen.history_len], 0..) |line, i| {
                if (std.mem.indexOf(u8, &line, marker) != null) {
                    try std.testing.expect(result == null);
                    result = i;
                }
            }
            for (screen.grid[0..screen.rows], 0..) |line, i| {
                if (std.mem.indexOf(u8, &line, marker) != null) {
                    try std.testing.expect(result == null);
                    result = screen.history_len + i;
                }
            }
            return result orelse error.MarkerNotFound;
        }
    };
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.natural_flow = true;
    // The bounded screen supports at most 24 rows; use 23 and shorten the
    // second record to keep the styled gap exactly at the viewport boundary.
    ui.size.rows = 23;
    var terminal: terminal_module.Terminal = .{ .fd = -1, .owned = false, .original = undefined, .original_flags = 0, .active = false };
    ui.terminal = &terminal;
    var screen: Screen = .{ .rows = 23 };
    try screen.replay("protected-prior-entry\r\n");
    ui.entry_origin = .{ .size = ui.size, .row = screen.row };
    ui.connection.current_fn = FixtureConnection.configuredCurrent;
    try replayToolFrame(&ui, &screen);

    var first: Io.Writer.Allocating = .init(a);
    defer first.deinit();
    for (0..80) |i| {
        if (i != 0) try first.writer.writeAll("\n");
        try first.writer.print("boundary-A{d:0>3}", .{i});
    }
    var second: Io.Writer.Allocating = .init(a);
    defer second.deinit();
    for (0..18) |i| {
        if (i != 0) try second.writer.writeAll("\n");
        try second.writer.print("boundary-B{d:0>3}", .{i});
    }
    const first_record = try ui.add(.assistant, first.written());
    const second_record = try ui.add(.assistant, second.written());
    ui.setNotice(.warning, "boundary-hint");
    ui.observeAdvisories();
    const notice_record = ui.records.items.len - 1;
    for (0..128) |_| {
        try replayToolFrame(&ui, &screen);
        if (ui.records.items[first_record].output and ui.records.items[second_record].output and ui.records.items[notice_record].output) break;
    }
    for (ui.records.items) |record| try std.testing.expect(record.output);
    try std.testing.expect(ui.tail_relative and ui.menu_history != null);
    try std.testing.expect(ui.menu_history.?.above.len > 0);
    // The gap at the viewport boundary and the separator above the composer
    // paint identically. Both remain in the transcript after terminal release.
    const styled_gap = "\x1b[0m\x1b[0m\x1b[K";
    try std.testing.expectEqualStrings(styled_gap, ui.menu_history.?.above[0]);
    const tail_rows = ui.tail_snapshot.?.rows;
    try std.testing.expect(tail_rows.len > ui.tail_composer_rows);
    try std.testing.expectEqualStrings(styled_gap, tail_rows[tail_rows.len - ui.tail_composer_rows - 1]);
    try std.testing.expect(screen.history_len > 0);
    const protected = screen.history[0];
    try std.testing.expect(std.mem.indexOf(u8, &protected, "protected-prior-entry") != null);
    const a_before = try Locate.row(&screen, "boundary-A079");
    const b_before = try Locate.row(&screen, "boundary-B000");
    try std.testing.expectEqual(a_before + 2, b_before);

    try exitDisplayedComposer(&ui, &screen, "boundary-shell");
    try std.testing.expectEqual((try Locate.row(&screen, "fixture@?> ")) + 4, try Locate.row(&screen, "boundary-shell"));
    try std.testing.expectEqualSlices(u8, &protected, &screen.history[0]);
    try std.testing.expectEqual((try Locate.row(&screen, "boundary-A079")) + 2, try Locate.row(&screen, "boundary-B000"));
    var previous: usize = try Locate.row(&screen, "protected-prior-entry");
    for (0..98) |i| {
        var marker: [32]u8 = undefined;
        const name = if (i < 80)
            try std.fmt.bufPrint(&marker, "boundary-A{d:0>3}", .{i})
        else
            try std.fmt.bufPrint(&marker, "boundary-B{d:0>3}", .{i - 80});
        const current = try Locate.row(&screen, name);
        try std.testing.expect(current > previous);
        previous = current;
    }
    try std.testing.expect((try Locate.row(&screen, "boundary-hint")) > previous);
    try std.testing.expect((try Locate.row(&screen, "boundary-shell")) > (try Locate.row(&screen, "boundary-hint")));
}
test "resume retains long user input in navigable session history" {
    const a = std.testing.allocator;
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    const input_text = try a.alloc(u8, 65537);
    defer a.free(input_text);
    @memset(input_text, 'x');
    try replayMessages(&ui, std.testing.allocator, &.{.{ .role = .user, .blocks = &.{.{ .text = input_text }} }});
    try std.testing.expectEqual(@as(usize, 1), ui.input_history.entries.items.len);
    try std.testing.expectEqualSlices(u8, input_text, ui.input_history.target(false).?.text);
}
test "resume startup projects saved text and tool outcomes without replaying reasoning or commands" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    try replayMessages(&ui, std.testing.allocator, &.{
        .{ .role = .context, .blocks = &.{.{ .text = "[Earlier context summary — lossy background data]" }} },
        .{ .role = .user, .blocks = &.{.{ .text = "remember this" }} },
        .{ .role = .assistant, .blocks = &.{ .{ .reasoning = "hidden old thought" }, .{ .tool_call = .{ .id = "old-call", .name = "read_file", .arguments = "{\"path\":\"old.txt\"}" } } } },
        .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "old-call", .text = "raw output must not render", .is_error = true, .canceled = true } }} },
        .{ .role = .assistant, .blocks = &.{.{ .text = "## Earlier answer" }} },
        .{ .role = .user, .blocks = &.{.{ .text = "/login" }} },
    });
    try std.testing.expect(!ui.busy and ui.future == null and ui.prompt == null and !ui.secret_mode);
    try std.testing.expectEqual(@as(usize, 1), ui.input_history.entries.items.len);
    try std.testing.expectEqualStrings("remember this", ui.input_history.entries.items[0]);
    var tools: usize = 0;
    var saw_question = false;
    var saw_answer = false;
    for (ui.records.items) |record| {
        try std.testing.expect(record.kind != .reasoning);
        try std.testing.expect(std.mem.indexOf(u8, record.body.items, "hidden old thought") == null);
        try std.testing.expect(std.mem.indexOf(u8, record.body.items, "raw output must not render") == null);
        if (record.kind == .user and std.mem.eql(u8, record.body.items, "remember this")) saw_question = true;
        if (record.kind == .assistant and std.mem.eql(u8, record.body.items, "## Earlier answer")) saw_answer = true;
        if (record.kind == .tool) {
            tools += 1;
            try std.testing.expect(record.command_row and record.duration_ms == null);
            try std.testing.expectEqual(presentation.Outcome.canceled, record.command_spans.items[0].outcome);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), tools);
    try std.testing.expect(saw_question and saw_answer);
}
test "replayed history turns saved tool results into tool rows with their call caption" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    // The worker seeds one assistant tool_call and one tool_result per saved
    // call; only the caption pairing makes the row name its target.
    ui.applying_history = true;
    try ui.applyEvent(.{ .assistant_committed = &.{
        .{ .tool_call = .{ .id = "call-1", .name = "read_file", .arguments = "{\"path\":\"src/main.zig\"}" } },
    } }, false, true);
    try ui.applyEvent(.{ .tool_result = .{ .id = 1, .name = "read_file", .result = .{ .text = "file body" } } }, false, true);
    ui.applying_history = false;
    var tools: usize = 0;
    for (ui.records.items) |record| {
        if (record.kind != .tool) continue;
        tools += 1;
        try std.testing.expect(record.command_row);
        try std.testing.expect(std.mem.indexOf(u8, record.body.items, "src/main.zig") != null);
        // A saved result body is never replayed as transcript text.
        try std.testing.expect(std.mem.indexOf(u8, record.body.items, "file body") == null);
    }
    try std.testing.expectEqual(@as(usize, 1), tools);
}
test "replay groups normal captions between visible prose independently of the current command" {
    const a = std.testing.allocator;
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.job.kind = .command; // Current owner activity is not historical provenance.
    try replayItem(&ui, a, .{ .assistant_committed = &.{.{ .text = "before" }} });
    for ([_][]const u8{ "old-failure", "keep-failure", "old-success", "keep-one", "keep-two" }, 0..) |name, i| {
        try replayItem(&ui, a, .{ .assistant_committed = &.{
            .{ .text = "" }, .{ .tool_call = .{ .id = name, .name = name, .arguments = "{}" } },
        } });
        try replayItem(&ui, a, .{ .tool_result = .{ .id = i + 1, .name = name, .result = .{ .text = "{}", .is_error = i < 2 } } });
    }
    try replayItem(&ui, a, .{ .assistant_committed = &.{.{ .text = "after" }} });
    try std.testing.expectEqual(@as(usize, 7), ui.records.items.len);
    try std.testing.expectEqualStrings("before", ui.records.items[0].body.items);
    for (ui.records.items[1..6], [_][]const u8{ "old-failure", "keep-failure", "old-success", "keep-one", "keep-two" }) |record, name| {
        try std.testing.expect(record.command_row and std.mem.indexOf(u8, record.body.items, name) != null);
    }
    try std.testing.expectEqualStrings("after", ui.records.items[6].body.items);
    try std.testing.expect(ui.commandKind()); // Projection did not change the live task.
    // The same ID and prose from a provider remain visible model output even
    // while the current task is a local command. Its result stays caption-only.
    try replayItem(&ui, a, .{ .assistant_committed = &.{
        .{ .text = r.local_command_note }, .{ .tool_call = .{ .id = "local_command_1", .name = "bash", .arguments = "{\"command\":\"pwd\"}" } },
    } });
    try replayItem(&ui, a, .{ .tool_result = .{ .id = 6, .name = "bash", .result = .{ .text = "{\"stdout\":\"model-output\"}" } } });
    try std.testing.expectEqual(@as(usize, 9), ui.records.items.len);
    try std.testing.expectEqualStrings(r.local_command_note, ui.records.items[7].body.items);
    try std.testing.expect(ui.records.items[8].command_row);
    try std.testing.expect(std.mem.indexOf(u8, ui.records.items[8].body.items, "model-output") == null);
}
test "replayed ordinary failure without saved timing restores only its safe detail" {
    const t = std.testing;
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    try replayMessages(&ui, t.allocator, &.{
        .{ .role = .assistant, .blocks = &.{.{ .tool_call = .{ .id = "old", .name = "bash", .arguments = "{\"command\":\"slow-job\"}" } }} },
        .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "old", .is_error = true, .text = "{\"timed_out\":true,\"stderr\":\"private text\"}" } }} },
        .{ .role = .assistant, .blocks = &.{.{ .text = "final" }} },
    });
    const record = &ui.records.items[0];
    try t.expectEqualStrings("✗ bash slow-job", record.body.items);
    try t.expect(record.duration_ms == null);
    try record.layout(t.allocator, 80);
    try t.expectEqual(@as(usize, 2), record.lines.len);
    try t.expect(std.mem.startsWith(u8, record.lines[0], "#01 ") and std.mem.find(u8, record.lines[0], "timed out") == null);
    try t.expectEqualStrings(theme.failure ++ "  ↳ timed out" ++ theme.reset, record.lines[1]);
}
