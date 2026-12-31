const EditorControlCase = enum { commits, batch, stream, missing_cpr, queue, queue_early, queue_late };

fn exerciseEditorControl(case: EditorControlCase, expand: bool, screen: *@import("../tests/regular_screen.zig").Screen) !void {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    ui.natural_flow = true;
    screen.row = if (case == .queue) 0 else screen.rows - 1;
    if (case != .missing_cpr) ui.entry_origin = .{ .size = ui.size, .row = screen.row };
    if (case == .queue) {
        ui.busy = true;
        _ = try ui.inbox.enqueue(std.testing.allocator, .follow_up, "queued-input-marker");
    }
    _ = try ui.add(.assistant, if (case == .queue) "seed-a" else "seed-a\nseed-b\nseed-c\nseed-d\nseed-e\nseed-f\nseed-g\nseed-h");
    _ = try ui.editor.insert("Q");
    const Frame = struct {
        fn paint(u: *Ui, s: *@import("../tests/regular_screen.zig").Screen) !void {
            try u.draw();
            u.dirty = false;
            try s.replay(u.frame);
            testAcknowledgeFullFrame(u);
        }
    };
    for (0..2) |_| try Frame.paint(&ui, screen);
    if (case == .queue_early) {
        ui.busy = true;
        _ = try ui.inbox.enqueue(std.testing.allocator, .follow_up, "queued-input-marker");
        try Frame.paint(&ui, screen);
    }
    if (expand) _ = try ui.editor.insert("\nb\nc\nd");
    try Frame.paint(&ui, screen);
    if (case == .queue_late) {
        ui.busy = true;
        _ = try ui.inbox.enqueue(std.testing.allocator, .follow_up, "queued-input-marker");
        try Frame.paint(&ui, screen);
    }
    if (case == .stream) {
        var full: Io.Writer.Allocating = .init(std.testing.allocator);
        defer full.deinit();
        for (0..36) |i| {
            var buf: [24]u8 = undefined;
            const part = try std.fmt.bufPrint(&buf, "{s}live-line-{d:0>2}", .{ if (i == 0) "" else "\n", i });
            try full.writer.writeAll(part);
            try ui.appendDraft(.assistant, part);
            try Frame.paint(&ui, screen);
            const rec = &ui.records.items[ui.draft.?];
            try std.testing.expect(screen.visible(std.mem.trim(u8, part, "\n")));
            try std.testing.expectEqual(rec.stream.?.acceptedSourceEnd(), rec.delivery_visible);
        }
        try std.testing.expect(ui.records.items[ui.draft.?].stream_written > 0);
        try ui.replaceCommitted(&.{.{ .text = full.written() }}, false, true);
        try Frame.paint(&ui, screen);
    } else if (case == .batch) {
        var data: Io.Writer.Allocating = .init(std.testing.allocator);
        defer data.deinit();
        for (0..30) |i| try data.writer.print("batch-{d:0>2}\n", .{i});
        const i = try ui.add(.assistant, data.written());
        try Frame.paint(&ui, screen);
        try std.testing.expect(ui.records.items[i].output and screen.visible("batch-29"));
        if (expand and ui.tail_composer_rows != 4) try std.testing.expect(ui.dirty);
        for (0..30) |j| {
            var buf: [8]u8 = undefined;
            try std.testing.expectEqual(@as(usize, 1), screen.count(try std.fmt.bufPrint(&buf, "batch-{d:0>2}", .{j})));
        }
        try Frame.paint(&ui, screen);
        try std.testing.expectEqual(@as(usize, if (expand) 4 else 1), ui.tail_composer_rows);
    } else if (case == .commits) {
        for ([_][]const u8{ "first-notice", "second-notice" }) |marker| {
            const i = try ui.add(.notice, marker);
            try Frame.paint(&ui, screen);
            try std.testing.expectEqual(@as(usize, if (expand) 4 else 1), ui.tail_composer_rows);
            try std.testing.expect(ui.records.items[i].output and screen.visible(marker));
            try Frame.paint(&ui, screen);
            try std.testing.expectEqual(@as(usize, 1), screen.count(marker));
        }
        try ui.appendDraft(.assistant, "live-answer");
        try Frame.paint(&ui, screen);
        try std.testing.expect(screen.visible("live-answer"));
        const i = ui.draft.?;
        try std.testing.expectEqual(ui.records.items[i].stream.?.acceptedSourceEnd(), ui.records.items[i].delivery_visible);
        try ui.replaceCommitted(&.{.{ .text = "live-answer" }}, false, true);
        try Frame.paint(&ui, screen);
        try std.testing.expect(ui.records.items[i].output and screen.visible("live-answer"));
    } else if (case == .queue or case == .queue_early or case == .queue_late) try std.testing.expect(screen.visible("queued-input-marker"));
    ui.editor.clear();
    _ = try ui.editor.insert("Q");
    for (0..2) |_| try Frame.paint(&ui, screen);
}

fn compareEditorControl(case: EditorControlCase) !void {
    const Screen = @import("../tests/regular_screen.zig").Screen;
    var control: Screen = .{};
    var edited: Screen = .{};
    try exerciseEditorControl(case, false, &control);
    try exerciseEditorControl(case, true, &edited);
    try std.testing.expectEqual(control.history_len, edited.history_len);
    try std.testing.expectEqualSlices(@TypeOf(control.history[0]), control.history[0..control.history_len], edited.history[0..edited.history_len]);
    try std.testing.expectEqual(control.row, edited.row);
    try std.testing.expectEqual(control.col, edited.col);
    try std.testing.expectEqualDeep(control.grid, edited.grid);
}

test "editor control preserves ordered real commits across an outstanding loan" {
    try compareEditorControl(.commits);
    try compareEditorControl(.batch);
    try compareEditorControl(.stream);
}

test "editor control borrows exact rows when entry CPR is missing" {
    try compareEditorControl(.missing_cpr);
}

test "editor control keeps multiline height temporary with a queued follow-up" {
    try compareEditorControl(.queue);
    try compareEditorControl(.queue_early);
    try compareEditorControl(.queue_late);
}

test "natural command menu reclaims only acknowledged temporary rows" {
    for ([_]usize{ 0, 10 }) |entry| {
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        ui.natural_flow = true;
        var terminal: terminal_module.Terminal = .{ .fd = -1, .owned = false, .original = undefined, .original_flags = 0, .active = false };
        ui.terminal = &terminal;
        var screen: @import("../tests/regular_screen.zig").Screen = .{};
        screen.history_len = 1;
        screen.history[0] = @splat(' ');
        @memcpy(screen.history[0][0..12], "protected-01");
        screen.row = entry;
        ui.entry_origin = .{ .size = ui.size, .row = entry };
        const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
        try replayToolFrame(&ui, &screen);
        const endpoint = screen.history_len + screen.row;
        const height = ui.tail_height;
        for (0..2) |cycle| {
            try ui.parser.feed("/", sink);
            try replayToolFrame(&ui, &screen);
            try std.testing.expect(ui.tail_menu_extra > 0);
            try ui.parser.feed("model", sink);
            try replayToolFrame(&ui, &screen);
            for (0..5) |_| try Ui.key(&ui, .backspace);
            try replayToolFrame(&ui, &screen);
            if (cycle == 0) try Ui.key(&ui, .escape);
            try Ui.key(&ui, .clear);
            try replayToolFrame(&ui, &screen);
            try std.testing.expectEqual(endpoint, screen.history_len + screen.row);
            try std.testing.expectEqual(height, ui.tail_height);
            try std.testing.expectEqual(@as(usize, 0), ui.tail_menu_extra);
            try std.testing.expectEqual(@as(usize, 1), screen.count("protected-01"));
        }
        // Staged expansion is not an ACK, and resize ABA revokes both copies.
        try ui.parser.feed("/", sink);
        try ui.draw();
        try std.testing.expect(ui.frame_menu_extra > 0 and ui.tail_menu_extra == 0);
        ui.frame_offset = 1;
        const original = ui.size;
        ui.resize(.{ .columns = original.columns - 1, .rows = original.rows });
        ui.resize(original);
        try std.testing.expect(!ui.tail_relative and !ui.frame_relative);
        try std.testing.expectEqual(@as(usize, 0), ui.tail_menu_extra);
        try std.testing.expectEqual(@as(usize, 0), ui.frame_menu_extra);
    }
}
test "repeated bare command menus keep one prompt after empty Enter" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.natural_flow = true;
    var terminal: terminal_module.Terminal = .{ .fd = -1, .owned = false, .original = undefined, .original_flags = 0, .active = false };
    ui.terminal = &terminal;
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    screen.row = 10;
    ui.entry_origin = .{ .size = ui.size, .row = 10 };
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try replayToolFrame(&ui, &screen);
    for (0..3) |_| {
        try Ui.key(&ui, .enter);
        try replayToolFrame(&ui, &screen);
    }
    const endpoint = screen.history_len + screen.row;
    const prompt_count = screen.count("fixture@?:--%> ");
    try std.testing.expectEqual(@as(usize, 1), prompt_count);
    for (0..3) |_| {
        try ui.parser.feed("/", sink);
        try replayToolFrame(&ui, &screen);
        try Ui.key(&ui, .escape);
        try Ui.key(&ui, .clear);
        try replayToolFrame(&ui, &screen);
        try std.testing.expectEqual(endpoint, screen.history_len + screen.row);
        try std.testing.expectEqual(prompt_count, screen.count("fixture@?:--%> "));
        try std.testing.expectEqual(@as(usize, 0), ui.tail_menu_extra);
    }
}
test "first entry origin is not revived by resize ABA or frame acknowledgement" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    const original = ui.size;
    ui.natural_flow = true;
    var terminal: terminal_module.Terminal = .{ .fd = -1, .owned = false, .original = undefined, .original_flags = 0, .active = false };
    ui.terminal = &terminal;
    ui.entry_origin = .{ .size = original, .row = 10 };
    try ui.draw();
    try std.testing.expect(ui.entry_origin != null and ui.frame_relative);
    ui.frame_offset = 1;
    ui.resize(.{ .columns = original.columns - 1, .rows = original.rows });
    try std.testing.expect(ui.entry_origin == null and ui.resize_rescue.len != 0);
    try std.testing.expect(!ui.tail_relative and !ui.frame_relative and ui.frame_end_floor == 0);
    const rescue = "\x18\x1b[0m" ++ terminal_module.sync_end ++ "\x1b[?25h";
    try std.testing.expectEqualStrings(rescue, ui.resize_rescue);
    ui.resize(original);
    ui.finishFrame(); // A late ACK for the abandoned frame cannot revive its origin.
    try std.testing.expect(ui.entry_origin == null and !ui.tail_relative and !ui.frame_relative);
    try std.testing.expect(ui.frame.len == 0 and ui.tail_snapshot == null);
    try std.testing.expectEqualStrings(rescue, ui.resize_rescue);
}
test "early ctrl d never writes an unseen initial frame" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.entry_origin = .{ .size = ui.size, .row = 4 };
    ui.startup = .init(.foreground, ui.size.columns);
    try ui.draw();
    try testExitEmptyComposer(&ui);
    try std.testing.expect(ui.initialExitWithoutFrame() and ui.exitQuota() == null);
    try ui.drainExit();
    try std.testing.expect(ui.frame.len != 0 and ui.frame_offset == 0);
    ui.frame_offset = 1;
    try std.testing.expect(!ui.initialExitWithoutFrame());
    ui.frame_offset = 0;
    _ = try ui.add(.assistant, "pending output");
    try std.testing.expect(ui.initialExitWithoutFrame());
    try ui.drainExit();
    try std.testing.expect(!ui.records.items[0].output and ui.exitQuota() == null);
}
test "ctrl d exit balance requires a completed composer at the current geometry" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    const original = ui.size;
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try testExitEmptyComposer(&ui);
    try std.testing.expect(ui.exitQuota() != null);

    ui.resize(.{ .columns = original.columns, .rows = 6 });
    try std.testing.expect(ui.exitQuota() == null);
    ui.resize(original); // Same dimensions again do not restore the discarded proof.
    try ui.draw();
    try std.testing.expect(ui.frame.len != 0 and ui.frame_offset == 0 and ui.exitQuota() == null);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expect(ui.exitQuota() != null);
}

test "idle exit keeps the displayed composer startup rows and shell history" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.connection.current_fn = FixtureConnection.configuredCurrent;
    _ = try ui.add(.notice, "thin fixture-version\n/fixture\nfixture UTC");
    ui.setNotice(.warning, "fixture-footer");
    ui.observeAdvisories();
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try screen.replay("shell-kept\r\n");
    try ui.draw();
    try std.testing.expect(!ui.records.items[0].output and ui.tail_snapshot == null);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expect(ui.records.items[0].output and ui.tail_snapshot != null);
    try std.testing.expectEqual(screen.rows - 1, screen.row);
    try exitDisplayedComposer(&ui, &screen, "shell-next");
    try std.testing.expectEqual(@as(usize, 0), screen.count("Session ID:"));
    for ([_][]const u8{ "shell-kept", "thin fixture-version", "/fixture", "fixture UTC", "fixture-footer", "shell-next" }) |marker|
        try std.testing.expectEqual(@as(usize, 1), screen.count(marker));
}
test "idle exit after bootstrap places shell after the spaced balance report" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.natural_flow = true;
    const mode = "Mode: foreground";
    ui.startup = .init(.foreground, ui.size.columns);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try screen.replay("prior-shell\r\n");
    try ui.draw();
    try screen.replay(ui.startup.?.bytes[0..ui.startup.?.len]);
    ui.startup.?.sent = ui.startup.?.len;
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    const mode_row = try rowStartingWith(&screen, mode);
    const bootstrap_row = screen.row;
    try std.testing.expectEqual(mode_row + 3, bootstrap_row);
    try std.testing.expect(std.mem.trimEnd(u8, &screen.grid[bootstrap_row - 1], " ").len != 0);

    ui.connection.current_fn = FixtureConnection.configuredCurrent;
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(bootstrap_row, screen.row); // live composer stays put
    try std.testing.expect(std.mem.trimEnd(u8, &screen.grid[bootstrap_row - 1], " ").len == 0);
    try exitDisplayedComposer(&ui, &screen, "shell-next");
    try std.testing.expectEqual(bootstrap_row + 4, screen.row);
    try std.testing.expectEqualStrings(mode, std.mem.trimEnd(u8, &screen.grid[mode_row], " "));
    try std.testing.expectEqual(@as(usize, 1), screen.count(mode));
    try std.testing.expectEqualStrings("prior-shell", std.mem.trimEnd(u8, &screen.grid[0], " "));
    try std.testing.expectEqual(@as(usize, 0), screen.history_len);
}
test "welcome fits small terminal budgets and sanitizes project and model fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const view = welcome_view.View{
        .project = "/home/user/项目\x1b[2J/\n目录",
        .home = "/home/user",
        .model = "vendor/模型-with-a-long-name\x1b]0;wrong\x07",
        .provider = .openrouter,
        .alias = null,
    };
    for ([_]usize{ 8, 15, 16, 18, 22, 32, 40, 44, 48, 55, 56, 65, 66, 80, 120 }) |cols| {
        for (0..11) |budget| {
            _ = arena.reset(.retain_capacity);
            const rows = try welcome_view.rows(arena.allocator(), view, cols, budget);
            try std.testing.expect(rows.len <= budget);
            if (budget == 7 and cols == 66)
                try std.testing.expect(rows.len > 0 and std.mem.startsWith(u8, rows[0], theme.brand ++ "▀█▄"));
            if (budget == 7 and cols == 65)
                try std.testing.expect(rows.len > 0 and std.mem.startsWith(u8, rows[0], theme.brand ++ ">" ++ theme.reset ++ theme.strong ++ "thin"));
            for (rows) |line| {
                try std.testing.expect(text.styledWidth(line) <= cols);
                try std.testing.expect(std.mem.find(u8, line, "\x1b[2J") == null);
                try std.testing.expect(std.mem.find(u8, line, "\x1b]") == null);
                try std.testing.expect(std.mem.indexOfAny(u8, line, "\n\r\x07") == null);
            }
        }
    }
}

test "SSH welcome fits IPv6 and escaped project paths within the terminal and keeps login last" {
    const t = std.testing;
    try text.initLocale();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var view = welcome_view.View{
        .project = "/unrelated",
        .home = "/home/user",
        .model = "qwen4-max",
        .provider = null,
        .alias = "provider/qwen4-max",
        .ssh = .{ .peer = "2001:db8:1234:5678:9012:3456:789a:bcde", .project = "/home/user/目录/测试项目", .owner = .daemon },
    };
    for ([_]bool{ false, true }) |zh| {
        view.chinese = zh;
        for ([_]usize{ 15, 16, 21, 22, 25, 26, 40, 44, 56, 65, 66, 80 }) |cols| {
            for (0..13) |budget| {
                _ = arena.reset(.retain_capacity);
                const rows = try welcome_view.rows(arena.allocator(), view, cols, budget);
                try t.expect(rows.len <= budget);
                for (rows) |line| {
                    try t.expect(text.styledWidth(line) <= cols and std.unicode.utf8ValidateSlice(line));
                    try t.expect(std.mem.find(u8, line, "/unrelated") == null);
                }
                if (budget == 12 and cols == 26) {
                    try t.expect(std.mem.endsWith(u8, rows[2], "2001:db8:1234:5"));
                    try t.expect(std.mem.endsWith(u8, rows[4], "89a:bcde"));
                    try t.expect(std.mem.find(u8, rows[5], "/home/user/目录") != null);
                    try t.expect(std.mem.endsWith(u8, rows[6], "/测试项目"));
                    try t.expect(std.mem.endsWith(u8, rows[7], "daemon"));
                }
            }
        }
    }
    view.chinese = false;
    view.login = .{ .saved = null };
    view.ssh = .{ .peer = null, .project = "/a\n\r\t\x1b\\\xff\u{202e}", .owner = .foreground };
    const rows = try welcome_view.rows(arena.allocator(), view, 80, 10);
    try t.expect(std.mem.endsWith(u8, rows[4], "unknown"));
    try t.expect(std.mem.endsWith(u8, rows[5], "/a\\x0a\\x0d\\x09\\x1b\\x5c\\xff\\xe2\\x80\\xae"));
    try t.expect(std.mem.endsWith(u8, rows[6], "foreground"));
    try t.expect(std.mem.endsWith(u8, rows[rows.len - 1], Copy.login_saved));
}

test "SSH startup draws one temporary header above the editor and no native preface" {
    const t = std.testing;
    var fake: FakeRemote = .{ .project_dir = "/home/user" };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.connection.home_dir = "/home/user";
    ui.connection.welcome_on_entry = true;
    ui.natural_flow = true;
    try ui.initStartup(.daemon, .{ .peer = "192.168.0.253", .project = "/home/user" });
    try t.expect(ui.startup == null);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try replayToolFrame(&ui, &screen);
    const ip_row = try rowStartingWith(&screen, "Client IP  192.168.0.253");
    try t.expect(std.mem.find(u8, &screen.grid[ip_row - 4], "Welcome back") != null);
    try t.expect(std.mem.find(u8, &screen.grid[ip_row - 2], "Connected to Thin via SSH") != null);
    try t.expectEqual(ip_row + 1, try rowStartingWith(&screen, "Project    /home/user"));
    try t.expectEqual(ip_row + 2, try rowStartingWith(&screen, "Mode       daemon"));
    try t.expectEqual(ip_row + 3, try rowStartingWith(&screen, "Model      "));
    try t.expectEqual(0, ui.records.items.len);
    try ui.feedInput("hello\r");
    try replayToolFrame(&ui, &screen);
    try t.expectEqualStrings("hello", fake.text[0..fake.text_len]);
    for ([_][]const u8{ "Welcome back", "Connected to Thin via SSH", "192.168.0.253", "Project    /home/user", "Mode       daemon" }) |marker|
        try t.expectEqual(0, screen.count(marker));
}

test "short SSH entry keeps the connection fields and uses the native fallback only below the welcome minimum" {
    const t = std.testing;
    for ([_]usize{ 6, 7, 8 }) |height| {
        var fake: FakeRemote = .{ .project_dir = "/home/user" };
        var harness: UiFixture = .{};
        var ui = harness.init(&fake);
        defer harness.deinit(&ui);
        ui.connection.welcome_on_entry = true;
        ui.natural_flow = true;
        ui.size.rows = height;
        try ui.initStartup(.daemon, .{ .peer = "::1", .project = "/home/user" });
        if (height < 7) {
            try t.expect(!ui.welcome_enabled and ui.ssh_welcome == null and ui.startup.?.rows == 4);
            continue;
        }
        var screen: @import("../tests/regular_screen.zig").Screen = .{ .rows = height };
        try replayToolFrame(&ui, &screen);
        for ([_][]const u8{ "SSH", "Client IP  ::1", "Project    /home/user", "daemon", "Model      " }) |marker|
            try t.expect(screen.visible(marker));
    }
}

test "welcome reserves color for the wordmark and keeps details neutral" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]?welcome_view.Login{ null, .{ .saved = .openrouter }, .{ .connected = .openai_codex } }) |login| {
        const rows = try welcome_view.rows(arena.allocator(), .{
            .project = "/work/thin",
            .home = null,
            .model = "example",
            .provider = .openrouter,
            .alias = null,
            .login = login,
        }, 80, 10);
        for (rows[3..]) |line| {
            for (line, 0..) |byte, i| {
                if (byte != '\x1b') continue;
                try std.testing.expect(std.mem.startsWith(u8, line[i..], theme.muted) or std.mem.startsWith(u8, line[i..], theme.reset));
            }
        }
    }
}

test "welcome keeps the editor live then contracts on an accepted prompt without entering history" {
    var fake: FakeRemote = .{ .project_dir = "/home/test/work/thin" };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.connection.current_fn = struct {
        fn current(raw: *anyopaque) Connection.State {
            var state = FakeRemote.current(raw);
            state.provider = .openrouter;
            return state;
        }
    }.current;
    ui.connection.home_dir = "/home/test";
    ui.natural_flow = true;
    ui.welcome_enabled = true;
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(screen.visible("Welcome back") and screen.visible("~/work/thin") and screen.visible("OpenRouter"));
    const height = ui.tail_height;
    try ui.feedInput("check this");
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(screen.visible("Welcome back") and screen.visible("check this"));
    try std.testing.expectEqual(0, ui.records.items.len);
    try std.testing.expectEqual(0, fake.submits);
    try ui.feedInput("\r");
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(1, fake.submits);
    try std.testing.expectEqualStrings("check this", fake.text[0..fake.text_len]);
    try std.testing.expect(!screen.visible("Welcome back") and !screen.visible("/resume"));
    try std.testing.expect(ui.tail_height < height);
    try std.testing.expectEqual(0, ui.tail_welcome_rows);
}

test "every slash echo and its notice follow the welcome until the first prompt" {
    const t = std.testing;
    const Command = @import("../app/slash_history.zig").Command;
    for (std.enums.values(Command)) |command| {
        var fake: FakeRemote = .{};
        var harness: UiFixture = .{};
        var ui = harness.init(&fake);
        defer harness.deinit(&ui);
        ui.natural_flow = true;
        ui.welcome_enabled = true;
        var screen: @import("../tests/regular_screen.zig").Screen = .{};
        try replayToolFrame(&ui, &screen);
        ui.recordSlash(command);
        try replayToolFrame(&ui, &screen);
        ui.publishNotice("command result");
        try replayToolFrame(&ui, &screen);
        const links = try rowStartingWith(&screen, "/model  Model");
        try t.expectEqualStrings(command.label(), std.mem.trim(u8, &screen.grid[links + 2], " "));
        try t.expectEqual(links + 4, try rowStartingWith(&screen, "command result"));
        try t.expectEqual(1, screen.count("Welcome back"));
        try ui.feedInput("first prompt\r");
        try replayToolFrame(&ui, &screen);
        try replayToolFrame(&ui, &screen);
        try t.expectEqual(0, screen.count("Welcome back"));
        try t.expectEqual(1, screen.count(command.label()));
        try t.expectEqual(1, screen.count("command result"));
        try expectBlankBetween(&screen, command.label(), "command result");
        try expectBlankBetween(&screen, "command result", "first prompt");
    }
}

test "resize releases only the acknowledged welcome commands once" {
    const t = std.testing;
    for ([_]usize{ 76, 34 }) |width| {
        var fake: FakeRemote = .{ .project_dir = "/work/long-directory-name-to-reflow-after-resize" };
        var harness: UiFixture = .{};
        var ui = harness.init(&fake);
        defer harness.deinit(&ui);
        ui.natural_flow = true;
        ui.connection.welcome_on_entry = true;
        try ui.initStartup(.daemon, .{ .peer = "::1", .project = fake.project_dir.? });
        var screen: @import("../tests/regular_screen.zig").Screen = .{};
        try ui.feedInput("/cd\r");
        try replayToolFrame(&ui, &screen);
        try t.expectEqual(1, screen.count("/cd"));
        // An unpainted notice following the last complete frame must survive.
        ui.publishNotice("new notice");
        ui.resize(.{ .columns = width, .rows = screen.rows });
        screen.columns = width;
        try replayToolFrame(&ui, &screen);
        try replayToolFrame(&ui, &screen);
        try t.expectEqual(1, screen.count("/cd"));
        // A narrow reflow may keep the original header above the editable tail.
        // Only the bare path is the command result.
        const header = screen.count("Project    /work/long-directory");
        try t.expect(header <= 1);
        try t.expectEqual(1 + header, screen.count("/work/long-directory"));
        try t.expectEqual(1, screen.count("new notice"));
        try t.expectEqual(0, ui.tail_welcome_rows);
        if (width == 76) try t.expectEqual(0, screen.count("Welcome back"));
    }
}

test "login refresh follows the welcome receipt even when the command and result share a frame" {
    const t = std.testing;
    const Event = @import("../core/metadata_refresh.zig").Event;
    for ([_]usize{ 24, 7 }) |height| {
        for ([_]bool{ false, true }) |same_frame| {
            var harness: UiFixture = .{};
            var ui = harness.init(null);
            defer harness.deinit(&ui);
            ui.natural_flow = true;
            ui.welcome_enabled = true;
            ui.size.rows = height;
            var screen: @import("../tests/regular_screen.zig").Screen = .{ .rows = height };
            try replayToolFrame(&ui, &screen);
            ui.recordSlash(.login);
            if (!same_frame) try replayToolFrame(&ui, &screen);
            ui.loginReceipt(.{ .saved = .openai });
            if (!same_frame) try replayToolFrame(&ui, &screen);
            var refresh = Event.begin(.{}, .login);
            refresh.publish(.finished, if (same_frame) .login_failed else .official_updated);
            for (0..2) |_| {
                ui.observeRefresh(refresh);
                try replayToolFrame(&ui, &screen);
                try t.expect(screen.visible("Welcome to Thin"));
                try t.expectEqual(1, screen.count(refresh.message()));
                try t.expectEqual(1, screen.count("/login"));
                try expectAdjacentRows(&screen, "/login", "Key saved locally");
                try expectAdjacentRows(&screen, "Key saved locally", refresh.message());
            }
            ui.welcome_enabled = false;
            try replayToolFrame(&ui, &screen);
            try t.expect(!screen.visible("Welcome to Thin"));
            try t.expectEqual(1, screen.count(refresh.message()));
            try t.expectEqual(2, ui.records.items.len);
            try expectCommandInput(&ui.records.items[0], "/login");
            try expectNoticeRow(&ui.records.items[1], if (same_frame) .warning else .plain, refresh.message());
        }
    }
}

test "welcome distinguishes local key storage from confirmed sign-in and suppresses restored views" {
    var fake: FakeRemote = .{ .project_dir = "/work/fixture" };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.connection.current_fn = struct {
        fn current(raw: *anyopaque) Connection.State {
            var state = FakeRemote.current(raw);
            state.available = false;
            state.model = "";
            return state;
        }
    }.current;
    ui.natural_flow = true;
    ui.welcome_enabled = true;
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(screen.count("Welcome to Thin") == 1 and screen.visible("Start with /login"));
    try std.testing.expect(!screen.visible("Welcome back") and !screen.visible("Signed in"));
    ui.loginReceipt(.{ .saved = .openrouter });
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(screen.visible("Key saved locally") and screen.visible("/model"));
    try std.testing.expect(!screen.visible("Signed in"));
    ui.loginReceipt(.{ .connected = .openai_codex });
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(screen.visible("Signed in") and !screen.visible("Key saved locally"));
    ui.history_notice_shown = true;
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(!screen.visible("Welcome") and !screen.visible("Signed in"));
    try std.testing.expectEqual(0, fake.submits);
    try std.testing.expectEqual(0, ui.records.items.len);
}

test "startup mode uses muted for every row and restores default style" {
    inline for (.{ .daemon, .foreground }, .{ "Mode: daemon", "Mode: foreground" }) |owner, label| {
        const wide = Ui.StartupLine.init(owner, 80);
        const prefix = "\r\n" ++ theme.reset ++ "\x1b[K" ++ theme.muted;
        try std.testing.expectEqualStrings(prefix ++ label ++ theme.reset, wide.bytes[0..wide.len]);
        const narrow = Ui.StartupLine.init(owner, 1);
        var wire = narrow.bytes[0..narrow.len];
        for (label) |byte| {
            try std.testing.expect(std.mem.startsWith(u8, wire, prefix));
            try std.testing.expectEqual(byte, wire[prefix.len]);
            wire = wire[prefix.len + 1 ..];
        }
        try std.testing.expectEqualStrings(theme.reset, wire);
    }
}

test "startup SSH welcome preserves four distinct rows and escapes arbitrary path bytes" {
    const a = std.testing.allocator;
    var line = try Ui.StartupLine.initSsh(a, .daemon, 80, .{ .peer = null, .project = "/a\n\r\t\x1b\\\xff\u{202e}" });
    defer line.releaseWelcome(a);
    const row = Ui.StartupLine.begin;
    try std.testing.expectEqualStrings(row ++ "Connected to Thin via SSH" ++ row ++ "Client IP: unknown" ++
        row ++ "Project: /a\\x0a\\x0d\\x09\\x1b\\x5c\\xff\\xe2\\x80\\xae" ++ row ++ "Mode: daemon" ++ theme.reset, line.buffer()[0..line.len]);
    try std.testing.expectEqual(@as(usize, 4), line.rows);

    try text.initLocale();
    var narrow = try Ui.StartupLine.initSsh(a, .daemon, 3, .{ .peer = "::1", .project = "/中文" });
    defer narrow.releaseWelcome(a);
    const wire = narrow.buffer()[0 .. narrow.len - theme.reset.len];
    var rows = std.mem.splitSequence(u8, wire[row.len..], row);
    var joined: Io.Writer.Allocating = .init(a);
    defer joined.deinit();
    while (rows.next()) |part| {
        try std.testing.expect(text.width(part) <= 2 and std.unicode.utf8ValidateSlice(part));
        try joined.writer.writeAll(part);
    }
    try std.testing.expectEqualStrings("Connected to Thin via SSHClient IP: ::1Project: /中文Mode: daemon", joined.written());
    // At one physical column, even a single CJK glyph needs escaped bytes.
    narrow.fit(1);
    rows = std.mem.splitSequence(u8, narrow.buffer()[row.len .. narrow.len - theme.reset.len], row);
    joined.writer.end = 0;
    while (rows.next()) |part| {
        try std.testing.expectEqual(@as(usize, 1), part.len);
        try joined.writer.writeAll(part);
    }
    try std.testing.expectEqualStrings("Connected to Thin via SSHClient IP: ::1Project: /\\xe4\\xb8\\xad\\xe6\\x96\\x87Mode: daemon", joined.written());
}

test "startup SSH welcome completes once across partial writes resize and session restore" {
    const Sink = struct {
        out: *Io.Writer,
        max: usize,
        fn write(s: @This(), bytes: []const u8) !usize {
            const n = @min(s.max, bytes.len);
            try s.out.writeAll(bytes[0..n]);
            return n;
        }
    };
    const a = std.testing.allocator;
    var fake: FakeRemote = .{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    const original = ui.size;
    ui.startup = try .initSsh(a, .daemon, original.columns, .{ .peer = "127.0.0.1", .project = "/initial" });
    const line = &ui.startup.?;
    ui.resize(.{ .columns = 8, .rows = original.rows });
    try std.testing.expect(line.rows > 4);
    ui.resize(original);
    const expected = try a.dupe(u8, line.buffer()[0..line.len]);
    defer a.free(expected);
    try ui.draw();
    var output: Io.Writer.Allocating = .init(a);
    defer output.deinit();
    try std.testing.expect(!try line.flush(Sink{ .out = &output.writer, .max = 3 }));
    ui.resize(.{ .columns = 9, .rows = original.rows });
    ui.resize(original);
    try std.testing.expect(ui.tail_snapshot == null and ui.frame_offset == 0 and !line.adjacent);
    try ui.draw();
    try std.testing.expect(try line.flush(Sink{ .out = &output.writer, .max = expected.len }));
    line.releaseWelcome(a);
    try std.testing.expect(ui.tail_snapshot == null); // Native rows acknowledge no session frame.
    testAcknowledgeFullFrame(&ui);
    try ui.resetSessionView(ui.remote().?.snapshot());
    try ui.draw();
    try std.testing.expect(try line.flush(Sink{ .out = &output.writer, .max = expected.len }));
    try std.testing.expectEqualStrings(expected, output.written());
    for ([_][]const u8{ "Connected to Thin via SSH", "Client IP: 127.0.0.1", "Project: /initial", "Mode: daemon" }) |marker| {
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, expected, marker));
        try std.testing.expect(std.mem.indexOf(u8, ui.frame, marker) == null);
    }
}
