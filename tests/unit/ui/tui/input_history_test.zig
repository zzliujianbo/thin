test "history browsing returns the original folded draft and continues its paste numbering" {
    const a = std.testing.allocator;
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    ui.input_history.commit(a, try ui.input_history.prepare(a, "old chat"));
    ui.editor.beginPaste();
    _ = try ui.editor.insertPasted("  first\nsecond\n");
    ui.editor_pasted = true;
    try Ui.key(&ui, .home);
    try Ui.key(&ui, .up);
    try std.testing.expectEqualStrings("old chat", ui.editor.bytes.items);
    try Ui.key(&ui, .down);
    try std.testing.expect(ui.editor_pasted);
    try std.testing.expectEqualStrings("  first\nsecond\n", ui.editor.bytes.items);
    try std.testing.expectEqualStrings("[paste #1 +2 lines]", try ui.editor.displayText(arena.allocator()));
    try Ui.key(&ui, .end);
    ui.editor.beginPaste();
    _ = try ui.editor.insertPasted("third\nfourth");
    try std.testing.expectEqualStrings("[paste #1 +2 lines][paste #2 +2 lines]", try ui.editor.displayText(arena.allocator()));
    ui.wipeEditor();
    ui.editor.beginPaste();
    _ = try ui.editor.insertPasted("new\ndraft");
    try std.testing.expectEqualStrings("[paste #1 +2 lines]", try ui.editor.displayText(arena.allocator()));
}
test "composer history replacement allocation failure preserves original draft ownership" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, composerHistoryAllocationScenario, .{});
}
test "editing recalled history commits draft ownership only after insertion succeeds" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, composerHistoryEditAllocationScenario, .{});

    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    const full = try std.testing.allocator.alloc(u8, 65536);
    defer std.testing.allocator.free(full);
    @memset(full, 'h');
    ui.input_history.commit(std.testing.allocator, try ui.input_history.prepare(std.testing.allocator, full));
    _ = try ui.editor.insert("draft");
    ui.editor.cursor = 0;
    ui.editor_pasted = true;
    try ui.navigateInput(false);
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
    const prior_allocator = ui.editor.allocator;
    ui.editor.allocator = failing.allocator();
    const insertion = try std.testing.allocator.alloc(u8, 65537);
    defer std.testing.allocator.free(insertion);
    @memset(insertion, 'x');
    const attempted = Ui.key(&ui, .{ .text = .{ .value = insertion, .pasted = false } });
    ui.editor.allocator = prior_allocator;
    try std.testing.expectError(error.OutOfMemory, attempted);
    try std.testing.expectEqual(@as(usize, 65536), ui.editor.bytes.items.len);
    try std.testing.expect(ui.input_history.index != null and ui.history_draft != null);
    try ui.navigateInput(true);
    try std.testing.expectEqualStrings("draft", ui.editor.bytes.items);
    try std.testing.expect(ui.editor_pasted);
}
test "Escape protects draft then cancels active task only from empty input" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    ui.busy = true;
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("draft-next\x1b[200~\x1b[A\x1b[201~\x1b[", sink);
    try ui.parser.expireEscape(sink);
    try std.testing.expect(!cancel.isRequested());
    try ui.parser.feed("A", sink);
    try ui.parser.expireEscape(sink);
    try std.testing.expect(!cancel.isRequested());
    try ui.parser.feed("\x1b", sink);
    try std.testing.expect(!cancel.isRequested());
    try ui.parser.expireEscape(sink);
    try std.testing.expect(!cancel.isRequested() and !ui.exitAuthorized());
    try std.testing.expectEqualStrings("draft-next", ui.editor.bytes.items);
    ui.wipeEditor();
    try ui.parser.feed("\x1b", sink);
    try ui.parser.expireEscape(sink);
    try std.testing.expect(cancel.isRequested());
    try std.testing.expectEqualStrings("Canceling...", ui.notice.text);
}
test "first entry anchor protects history and entry rows through idle exit" {
    for ([_]usize{ 0, 10, 23 }) |entry_row| {
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        var screen: @import("../tests/regular_screen.zig").Screen = .{};
        screen.history_len = 1;
        screen.history[0] = @splat('P');
        for (0..screen.rows) |row| screen.grid[row][0] = @intCast('A' + row);
        screen.row = entry_row;
        ui.entry_origin = .{ .size = ui.size, .row = entry_row };
        try ui.draw();
        try std.testing.expect(ui.entry_origin != null and ui.tail_snapshot == null);
        try screen.replay(ui.frame);
        try std.testing.expectEqual(screen.rows - 1, screen.row);
        testAcknowledgeFullFrame(&ui);
        try std.testing.expect(ui.entry_origin == null and ui.tail_snapshot != null);
        try std.testing.expect(screen.history_len <= entry_row + 2);
        try exitDisplayedComposer(&ui, &screen, "shell-next");
        try std.testing.expectEqual(@as(u8, 'P'), screen.history[0][0]);
        for (0..entry_row + 1) |row| {
            const logical = row + 1;
            const actual = if (logical < screen.history_len) screen.history[logical][0] else screen.grid[logical - screen.history_len][0];
            try std.testing.expectEqual(@as(u8, @intCast('A' + row)), actual);
        }
    }
}
test "natural entry owns only written rows and tracks a conservative endpoint" {
    for ([_]usize{ 0, 10, 23 }) |entry_row| {
        for ([_]bool{ false, true }) |known| {
            var harness: UiFixture = .{};
            var ui = harness.init(null);
            defer harness.deinit(&ui);
            ui.natural_flow = true;
            var terminal: terminal_module.Terminal = .{ .fd = -1, .owned = false, .original = undefined, .original_flags = 0, .active = false };
            ui.terminal = &terminal;
            var screen: @import("../tests/regular_screen.zig").Screen = .{};
            screen.row = entry_row;
            screen.grid[entry_row][0] = 'P';
            if (known) ui.entry_origin = .{ .size = ui.size, .row = entry_row };
            try ui.draw();
            try std.testing.expect(ui.frame_relative and !ui.tail_relative);
            try std.testing.expectEqual(@as(usize, 0), ui.frame_menu_history.?.above.len);
            try screen.replay(ui.frame);
            try std.testing.expectEqual(@min(screen.rows - 1, entry_row + ui.frame_height), screen.row);
            testAcknowledgeFullFrame(&ui);
            try std.testing.expect(ui.tail_relative);
            try std.testing.expectEqual(@min(screen.rows - 1, (if (known) entry_row else 0) + ui.tail_height), ui.tail_end_floor);
            try std.testing.expect(!ui.tail_bottom);
            const prior = screen.row;
            _ = try ui.editor.insert("hello");
            try ui.draw();
            try screen.replay(ui.frame);
            try std.testing.expect(screen.row >= prior);
            testAcknowledgeFullFrame(&ui);
            ui.resize(.{ .columns = ui.size.columns - 1, .rows = ui.size.rows });
            try std.testing.expect(!ui.tail_relative and !ui.frame_relative and ui.tail_end_floor == 0);
        }
    }
}
test "natural partial write promotes staged proof only on complete frame ACK" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest; // Requires Linux F_SETPIPE_SZ.
    const Pipe = struct {
        extern "c" fn pipe2(*[2]c_int, c_int) c_int;
    };
    var fds: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), Pipe.pipe2(&fds, 0x800 | 0x80000));
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);
    // Linux F_SETPIPE_SZ: deterministic capacity below the enlarged frame.
    try std.testing.expectEqual(@as(c_int, 4096), std.c.fcntl(fds[1], 1031, @as(c_int, 4096)));

    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var terminal: terminal_module.Terminal = .{ .fd = fds[1], .owned = false, .original = undefined, .original_flags = 0, .active = false };
    ui.terminal = &terminal;
    ui.natural_flow = true;
    ui.entry_origin = .{ .size = ui.size, .row = 0 };
    try ui.draw();
    try std.testing.expect(ui.frame_relative and ui.frame_tail_snapshot != null);
    const floor = ui.frame_end_floor;
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try screen.replay(ui.frame);
    const first_row = screen.row;
    const raw = ui.frame;
    const expanded = try ui.frame_arena.?.allocator().alloc(u8, 16384 + raw.len);
    for (0..4096) |i| @memcpy(expanded[i * 4 ..][0..4], "\x1b[0m");
    @memcpy(expanded[16384..], raw);
    ui.frame = expanded;
    ui.tail_bottom = true;
    ui.tail_relative = true;
    ui.tail_end_floor = 9;
    try ui.writeFrame();
    try std.testing.expect(ui.frame_offset > 0 and ui.frame_offset < ui.frame.len);
    try std.testing.expect(!ui.tail_bottom and !ui.tail_relative and ui.tail_end_floor == 0);
    try std.testing.expect(ui.frame_relative and ui.frame_end_floor == floor and ui.frame_tail_snapshot != null);
    var drain: [8192]u8 = undefined;
    for (0..32) |_| {
        if (ui.frame.len == 0) break;
        const n = std.c.read(fds[0], &drain, drain.len);
        try std.testing.expect(n > 0);
        try ui.writeFrame();
    }
    try std.testing.expectEqual(@as(usize, 0), ui.frame.len);
    try std.testing.expect(ui.tail_relative and ui.tail_end_floor == floor and ui.tail_snapshot != null);
    try std.testing.expect(!ui.tail_bottom);
    _ = try ui.editor.insert("hello");
    try ui.draw();
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, ui.frame, "\n"));
    try screen.replay(ui.frame);
    try std.testing.expect(screen.row >= first_row);
}
test "natural idle prompts menus and long output retain native flow" {
    const a = std.testing.allocator;
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.natural_flow = true;
    var terminal: terminal_module.Terminal = .{ .fd = -1, .owned = false, .original = undefined, .original_flags = 0, .active = false };
    ui.terminal = &terminal;
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    screen.row = 1;
    ui.entry_origin = .{ .size = ui.size, .row = screen.row };
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try replayToolFrame(&ui, &screen);
    var row = screen.row;
    for (0..2) |_| {
        try Ui.key(&ui, .enter);
        try replayToolFrame(&ui, &screen);
        try std.testing.expectEqual(row, screen.row);
        try std.testing.expectEqual(@as(usize, 1), screen.count("fixture@?:--%> "));
        const before_menu = screen.history_len + screen.row;
        try ui.parser.feed("/model", sink);
        try replayToolFrame(&ui, &screen);
        try std.testing.expect(ui.commandMenuVisible());
        try Ui.key(&ui, .escape);
        try Ui.key(&ui, .clear);
        try replayToolFrame(&ui, &screen);
        try std.testing.expectEqual(@as(usize, 1), screen.count("fixture@?:--%> "));
        try std.testing.expectEqual(before_menu, screen.history_len + screen.row);
        row = screen.row;
        for (0..2) |_| {
            try replayToolFrame(&ui, &screen);
            try std.testing.expectEqual(row, screen.row);
            try std.testing.expectEqual(@as(usize, 1), screen.count("fixture@?:--%> "));
        }
    }
    var body: Io.Writer.Allocating = .init(a);
    defer body.deinit();
    for (0..80) |i| try body.writer.print("natural-line-{d:0>3}\n", .{i});
    const answer = try ui.add(.assistant, body.written());
    for (0..128) |_| {
        try replayToolFrame(&ui, &screen);
        if (ui.records.items[answer].output) break;
    }
    try std.testing.expect(ui.records.items[answer].output);
    try std.testing.expectEqual(screen.rows - 1, screen.row);
    try std.testing.expect(!ui.tail_bottom and ui.tail_relative);
    for (0..2) |_| {
        try replayToolFrame(&ui, &screen);
        try std.testing.expectEqual(screen.rows - 1, screen.row);
    }
    const bottom_height = ui.tail_height;
    const bottom_history = screen.history_len;
    try ui.parser.feed("/", sink);
    try replayToolFrame(&ui, &screen);
    try Ui.key(&ui, .clear);
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(ui.tail_height >= bottom_height);
    try std.testing.expect(screen.history_len >= bottom_history);
    for (0..80) |i| {
        var marker: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&marker, "natural-line-{d:0>3}", .{i});
        try std.testing.expectEqual(@as(usize, 1), screen.count(name));
    }
}
test "reversible ordinary composer restores floating and bottom transcript on every shrink" {
    const Screen = @import("../tests/regular_screen.zig").Screen;
    const abi = @import("../platform/terminal_abi.zig");
    var size = std.mem.zeroes(std.c.winsize);
    size.col = 80;
    size.row = 24;
    var master: c_int = undefined;
    var slave: c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), abi.openpty(&master, &slave, null, null, &size));
    defer _ = std.c.close(slave);
    defer _ = std.c.close(master);
    var terminal = fixture_terminal;
    terminal.fd = slave;
    for ([_]usize{ 0, 11, 23 }) |origin| {
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        ui.natural_flow = true;
        ui.terminal = &terminal;
        var screen: Screen = .{};
        screen.row = origin;
        screen.grid[origin][0] = 'P';
        ui.entry_origin = .{ .size = ui.size, .row = origin };
        _ = try ui.add(.assistant, "doc-a\ndoc-b\ndoc-c\ndoc-d\ndoc-e\ndoc-f\ndoc-g\ndoc-h");
        _ = try ui.editor.insert("Q");
        for (0..2) |_| {
            try replayToolFrame(&ui, &screen);
        }
        try std.testing.expectEqual(origin == 23, ui.tail_bottom);
        const original = screen.grid;
        const endpoint = screen.row;
        const history = screen.history_len;
        for (0..2) |_| {
            for ([_][]const u8{ "a\nb\nc\nd", "a\nb", "a\nb\nc\nd", "Q" }) |draft| {
                ui.editor.clear();
                _ = try ui.editor.insert(draft);
                const n = std.mem.count(u8, draft, "\n");
                for (0..2) |_| {
                    try ui.draw();
                    try std.testing.expectEqual(1 + n, ui.frame_composer_rows);
                    try std.testing.expectEqual((endpoint + n) -| (screen.rows - 1), ui.frame_menu_history.?.editor_loan);
                    try screen.replay(ui.frame);
                    testAcknowledgeFullFrame(&ui);
                    try std.testing.expectEqual(history, screen.history_len);
                    try std.testing.expectEqual(@min(endpoint + n, screen.rows - 1), screen.row);
                }
            }
            try std.testing.expectEqualDeep(original, screen.grid);
        }
        if (origin == 23) {
            // A fully ACKed editor can switch directly to a menu, then back
            // to a one-row draft. The two surfaces must not share stale loans.
            ui.editor.clear();
            _ = try ui.editor.insert("a\nb\nc");
            try replayToolFrame(&ui, &screen);
            try Ui.key(&ui, .clear);
            try ui.parser.feed("/", .{ .context = &ui, .emit_fn = Ui.key });
            try ui.draw();
            try std.testing.expect(ui.commandMenuVisible() and ui.frame_menu_history.?.editor_loan == 0);
            try screen.replay(ui.frame);
            testAcknowledgeFullFrame(&ui);
            try Ui.key(&ui, .clear);
            _ = try ui.editor.insert("Q");
            try replayToolFrame(&ui, &screen);
            try std.testing.expectEqual(history, screen.history_len);
            try std.testing.expectEqualDeep(original, screen.grid);
        }
        // Resize ABA after a partial expansion must not restore its loan at
        // stale coordinates; the first edit reanchors without any borrow.
        _ = try ui.editor.insert("\nsecond\nthird");
        try ui.draw();
        ui.frame_offset = 1;
        const before = ui.size;
        ui.resize(.{ .columns = before.columns - 1, .rows = before.rows });
        ui.resize(before);
        ui.editor.clear();
        try ui.draw();
        try std.testing.expectEqual(@as(usize, 0), ui.frame_borrow_rows);
        try std.testing.expectEqual(@as(usize, 0), ui.frame_menu_history.?.borrowed.len);
        try std.testing.expect(std.mem.find(u8, ui.frame, "doc-") == null);
        testAcknowledgeFullFrame(&ui);
        if (origin == 23) {
            // A margin-wrapped group is not a MenuHistory row. Leave it to
            // the terminal; keep multiline editing even with only one safe row.
            var body: Io.Writer.Allocating = .init(std.testing.allocator);
            defer body.deinit();
            for (0..30) |_| try body.writer.writeAll("force-bottom\n");
            for (0..40) |_| try body.writer.writeAll("WRAP");
            try body.writer.writeAll("\nsafe-end");
            _ = try ui.add(.assistant, body.written());
            try ui.draw();
            testAcknowledgeFullFrame(&ui);
            try std.testing.expectEqual(@as(usize, 1), ui.menu_history.?.above.len);
            try std.testing.expect(ui.tail_bottom);
            _ = try ui.editor.insert("a\nb\nc\nd");
            try ui.draw();
            try std.testing.expectEqual(@as(usize, 4), ui.frame_composer_rows);
            try std.testing.expectEqual(@as(usize, 1), ui.frame_borrow_rows);
            try std.testing.expect(std.mem.find(u8, ui.frame, "WRAP") == null);
            testAcknowledgeFullFrame(&ui);
        }
    }
}

test "reversible ordinary composer crops live rows without advancing the stream" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.natural_flow = true;
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    screen.row = 23;
    ui.entry_origin = .{ .size = ui.size, .row = screen.row };
    var body: Io.Writer.Allocating = .init(std.testing.allocator);
    defer body.deinit();
    for (0..20) |i| try body.writer.print("live-{d:0>2}{s}", .{ i, if (i == 19) "" else "\n" });
    try ui.appendDraft(.assistant, body.written());
    _ = try ui.editor.insert("Q");
    try replayToolFrame(&ui, &screen);
    const baseline = screen.grid;
    const history = screen.history_len;
    const record = &ui.records.items[ui.draft.?];
    const base = record.stream.?.base;
    for ([_][]const u8{ "Q\na\nb\nc\nd\ne\nf\ng", "Q" }) |draft| {
        ui.editor.clear();
        _ = try ui.editor.insert(draft);
        try ui.draw();
        try std.testing.expectEqual(1 + std.mem.count(u8, draft, "\n"), ui.frame_composer_rows);
        try screen.replay(ui.frame);
        testAcknowledgeFullFrame(&ui);
        try std.testing.expectEqual(base, record.stream.?.base);
        try std.testing.expectEqual(history, screen.history_len);
    }
    try std.testing.expectEqualDeep(baseline, screen.grid);
    _ = try ui.editor.insert("\na\nb\nc\nd\ne\nf\ng");
    try replayToolFrame(&ui, &screen);
    try ui.appendDraft(.assistant, "\nlive-new");
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(screen.visible("live-new"));
    try std.testing.expectEqual(record.stream.?.acceptedSourceEnd(), record.delivery_visible);
}

test "terminal features history searches newest first and only restores the acknowledged draft" {
    try text.initLocale();
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    const a = std.testing.allocator;
    ui.input_history.commit(a, try ui.input_history.prepare(a, "旧输入\nsecond"));
    ui.input_history.commit(a, try ui.input_history.prepare(a, "newer"));
    try ui.feedInput("draft");
    try ui.feedInput("\x10");
    try std.testing.expectEqualStrings("newer", ui.resume_picker.?.entries.items[0]);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("旧\r");
    try std.testing.expectEqual(@as(usize, 1), ui.resume_picker.?.itemCount());
    try std.testing.expectEqualStrings("draft", ui.editor.bytes.items);
    ui.resumeKey(.escape);
    try std.testing.expectEqualStrings("draft", ui.editor.bytes.items);
    try ui.feedInput("\x10");
    try ui.feedInput("SECOND");
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\r");
    try std.testing.expect(ui.resume_picker == null and !ui.busy);
    try std.testing.expectEqualStrings("旧输入\nsecond", ui.editor.bytes.items);
}
