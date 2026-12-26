test "slash menu enter selects the highlighted model entry" {
    try text.initLocale();
    var fixture = SelectionFixture{};
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("/", sink);
    // The first entry is `/model`, which opens the model picker rather than
    // switching directly, so the fixture records no selection yet.
    try std.testing.expectEqual(command_menu_module.Command.model, ui.command_menu.choice(ui.command_matches).?);
    try ui.parser.feed("\r", sink);
    try std.testing.expect(ui.model_picker == null);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r", sink);
    try std.testing.expect(ui.model_picker != null);
    try std.testing.expectEqual(@as(usize, 0), fixture.selections);
}
test "slash menu Tab completes only an ACKed choice without executing while ordinary Tab indents" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("/", sink);
    try ui.draw();
    // A partial frame cannot authorize even a text-only completion.
    ui.frame_offset = ui.frame.len / 2;
    try ui.parser.feed("\t", sink);
    try std.testing.expectEqualStrings("/", ui.editor.bytes.items);
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\t", sink);
    try std.testing.expectEqualStrings("/model", ui.editor.bytes.items);
    try std.testing.expectEqual(ui.editor.bytes.items.len, ui.editor.cursor);
    try std.testing.expect(ui.model_picker == null and !ui.commandMenuVisible());
    try std.testing.expect(!ui.busy and !ui.secret_mode and !ui.provider_open);
    try std.testing.expect(ui.displayed_menu.command == null);
    try ui.draw();
    try std.testing.expect(!ui.commandMenuVisible());
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\t", sink); // Already complete: no spaces, cycling or action.
    try std.testing.expectEqualStrings("/model", ui.editor.bytes.items);
    try std.testing.expect(ui.model_picker == null and !ui.busy);
    try ui.parser.feed("\r", sink);
    try std.testing.expect(ui.model_picker != null);
    try ui.modelKey(.escape);
    try ui.parser.feed("\t", sink);
    try std.testing.expectEqualStrings("    ", ui.editor.bytes.items);
}
test "slash menu Tab canonicalizes filtered commands without opening surfaces or jobs" {
    for ([_]struct { prefix: []const u8, full: []const u8 }{
        .{ .prefix = "/mo", .full = "/model" },
        .{ .prefix = "/LG", .full = "/login" },
        .{ .prefix = "/cpt", .full = "/compact" },
        .{ .prefix = "/stg", .full = "/settings" },
        .{ .prefix = "/settings", .full = "/settings" },
    }) |case| {
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
        try ui.parser.feed(case.prefix, sink);
        try ui.parser.feed("\t", sink); // No visible ACK yet.
        try std.testing.expectEqualStrings(case.prefix, ui.editor.bytes.items);
        try ui.draw();
        testAcknowledgeFullFrame(&ui);
        try ui.parser.feed("\t", sink);
        try std.testing.expectEqualStrings(case.full, ui.editor.bytes.items);
        try std.testing.expectEqual(case.full.len, ui.editor.cursor);
        try std.testing.expect(!ui.commandMenuVisible());
        try std.testing.expect(!ui.busy and !ui.secret_mode and !ui.provider_open and ui.model_picker == null);
        try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);
        try ui.parser.feed("\x7f", sink); // Editing the token reopens its suggestions.
        try std.testing.expect(ui.commandMenuVisible());
    }
}
test "slash menu Tab honors highlighted selection only after a new ACK" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("/", sink);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\x1b[B\t", sink);
    try std.testing.expectEqualStrings("/", ui.editor.bytes.items);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\t", sink);
    try std.testing.expectEqualStrings("/login", ui.editor.bytes.items);
    try std.testing.expect(!ui.secret_mode and !ui.provider_open and ui.model_picker == null and !ui.busy);
}
test "pasted exact resume and acknowledged fuzzy resume open only on a fresh Enter" {
    inline for (.{ "/resume", "/res" }) |token| {
        var actions: FakeAsync = .{};
        defer actions.deinit();
        var fake: FakeRemote = .{};
        var harness: UiFixture = .{};
        var ui = harness.initAsync(&fake, &actions);
        defer harness.deinit(&ui);
        try ui.feedInput("\x1b[200~" ++ token ++ "\x1b[201~\t\r");
        try std.testing.expectEqualStrings(token, ui.editor.bytes.items);
        try std.testing.expect(actions.next == 0);
        try ui.draw();
        try std.testing.expectEqual(command_menu_module.Command.@"resume", ui.command_menu.choice(ui.command_matches).?);
        testAcknowledgeFullFrame(&ui);
        if (token.len != "/resume".len) {
            try ui.feedInput("\x1b[B\r"); // Selection generation changed, stale ACK.
            try std.testing.expectEqualStrings(token, ui.editor.bytes.items);
            try std.testing.expect(actions.next == 0);
            try ui.draw();
            testAcknowledgeFullFrame(&ui);
            try ui.feedInput("\r\r"); // Do not even rewrite the draft for a batched Enter.
            try std.testing.expectEqualStrings(token, ui.editor.bytes.items);
        }
        try ui.feedInput("\r");
        try std.testing.expectEqual(@as(usize, 1), actions.next);
        try std.testing.expect(actions.requests[0].?.action.manage == .saved_sessions);
        try std.testing.expect(fake.submits == 0 and fake.enqueues == 0);
    }
}
test "slash menu pasted Tab remains literal and never completes" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("\x1b[200~/mo\t\x1b[201~", sink);
    try std.testing.expectEqualStrings("/mo\t", ui.editor.bytes.items);
    try std.testing.expect(!ui.commandMenuVisible() and !ui.busy and ui.model_picker == null);
}
test "slash menu rejects stale navigation generations and resize ABA" {
    for ([_]bool{ false, true }) |resize_case| {
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
        try ui.parser.feed("/", sink);
        try ui.draw();
        if (resize_case) {
            const original = ui.size;
            ui.resize(.{ .columns = original.columns - 1, .rows = original.rows });
            ui.resize(original);
        } else {
            // Same token/choice after clear must not inherit the earlier frame.
            try ui.parser.feed("\x15/", sink);
        }
        testAcknowledgeFullFrame(&ui);
        try ui.parser.feed("\t", sink);
        try std.testing.expectEqualStrings("/", ui.editor.bytes.items);
        try ui.parser.feed("\r", sink);
        try std.testing.expect(ui.model_picker == null and !ui.secret_mode);
        try ui.draw();
        testAcknowledgeFullFrame(&ui);
        try ui.parser.feed("lg\t\r", sink);
        try std.testing.expect(!ui.secret_mode); // Changed token/selection is not yet shown.
        try ui.draw();
        testAcknowledgeFullFrame(&ui);
        try ui.parser.feed("\r", sink);
        try std.testing.expect(ui.secret_mode);
    }
}
test "popup close restores every visible transcript row for root provider and model menus" {
    // Isolate reversible popup borrowing from the permanent command echo a
    // /login or /model dispatch would legitimately append to the transcript.
    const Popup = enum {
        root,
        provider,
        model,

        fn open(popup: @This(), ui: *Ui, sink: input.Sink) !void {
            switch (popup) {
                .root => try ui.parser.feed("/", sink),
                .provider => ui.openProviderPicker(),
                .model => ui.openModelPicker(),
            }
        }
    };
    try text.initLocale();
    for ([_]usize{ 2, 60 }) |history_length| {
        for ([_]terminal_module.Size{
            .{ .columns = 80, .rows = 24 }, .{ .columns = 16, .rows = 24 },
            .{ .columns = 16, .rows = 12 }, .{ .columns = 16, .rows = 7 },
            .{ .columns = 9, .rows = 7 },
        }) |dimensions| {
            for ([_]Popup{ .root, .provider, .model }) |popup| {
                var fixture = SelectionFixture{};
                defer fixture.deinit();
                var harness: UiFixture = .{};
                var ui = harness.initConnected(fixture.connection());
                defer harness.deinit(&ui);
                ui.connection.configure_provider_fn = SelectionFixture.configureProvider;
                ui.size = dimensions;
                var history: std.ArrayList(u8) = .empty;
                defer history.deinit(std.testing.allocator);
                for (0..history_length) |i| {
                    const line = try std.fmt.allocPrint(std.testing.allocator, "{s}row-{d:0>3}", .{ if (i == 0) "" else "\n", i });
                    defer std.testing.allocator.free(line);
                    try history.appendSlice(std.testing.allocator, line);
                }
                _ = try ui.add(.assistant, history.items);
                var screen: @import("../tests/regular_screen.zig").Screen = .{ .columns = dimensions.columns, .rows = dimensions.rows };
                try ui.draw();
                const initial_height = ui.frame_height;
                const initial_above = ui.frame_menu_history.?.above.len;
                const initial_borrowed = ui.frame_menu_history.?.borrowed.len;
                try screen.replay(ui.frame);
                const initial_tail_start = (screen.row + ui.frame_cursor_rows_up + 1) -| initial_height;
                testAcknowledgeFullFrame(&ui);
                const before = screen.grid;
                const history_before = screen.history_len;
                const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
                try popup.open(&ui, sink);
                try ui.draw();
                const menu_height = ui.frame_height;
                const menu_borrow_count = ui.frame_borrow_rows;
                const menu_above = ui.frame_menu_history.?.above.len;
                const menu_borrowed = ui.frame_menu_history.?.borrowed.len;
                try screen.replay(ui.frame);
                testAcknowledgeFullFrame(&ui);
                try std.testing.expectEqual(screen.rows - 1, screen.row + ui.tail_cursor_rows_up);
                // Locate the actual first candidate, not merely missing labels.
                var first: ?usize = null;
                for (screen.grid, 0..) |line, i| {
                    if (std.mem.startsWith(u8, &line, "> ")) {
                        first = i;
                        break;
                    }
                }
                try std.testing.expect(first != null and first.? > 0);
                try std.testing.expectEqualStrings("", std.mem.trim(u8, &screen.grid[first.? - 1], " "));
                // Popup borrowing is reversible and must not scroll long history.
                try std.testing.expectEqual(history_before, screen.history_len);
                try ui.parser.feed("\x1b", sink);
                try ui.parser.expireEscape(sink);
                try ui.parser.feed("\x15", sink);
                try ui.draw();
                const close_height = ui.frame_height;
                const close_above = ui.frame_menu_history.?.above.len;
                const close_borrowed = ui.frame_menu_history.?.borrowed.len;
                try screen.replay(ui.frame);
                testAcknowledgeFullFrame(&ui);
                try std.testing.expectEqual(screen.rows - 1, screen.row + ui.tail_cursor_rows_up);
                for (before[0 .. dimensions.rows - 2], screen.grid[0 .. dimensions.rows - 2], 0..) |old, restored, row| {
                    if (!std.mem.eql(u8, &old, &restored)) {
                        std.debug.print("popup restore history={d} size={d}x{d} popup={s} row={d}\ninitial height={d} tail_start={d} above={d} borrowed={d}; menu height={d} borrow_count={d} above={d} borrowed={d}; close height={d} above={d} borrowed={d}\n", .{
                            history_length,    dimensions.columns, dimensions.rows, @tagName(popup),  row,
                            initial_height,    initial_tail_start, initial_above,   initial_borrowed, menu_height,
                            menu_borrow_count, menu_above,         menu_borrowed,   close_height,     close_above,
                            close_borrowed,
                        });
                    }
                    try std.testing.expectEqualStrings(&old, &restored);
                }
                try std.testing.expectEqual(history_before, screen.history_len);
                // A second ordinary frame must retain the repaired history too.
                try replayToolFrame(&ui, &screen);
                for (before[0 .. dimensions.rows - 2], screen.grid[0 .. dimensions.rows - 2]) |old, restored|
                    try std.testing.expectEqualStrings(&old, &restored);
                if (history_length == 60) {
                    // Completed history belongs to native scrollback: PageUp is
                    // not a program preview and never regroups canonical records.
                    const browsing_before = screen.grid;
                    for (0..8) |_| try ui.parser.feed("\x1b[5~", sink);
                    try ui.draw();
                    try std.testing.expect(std.mem.find(u8, ui.frame, "row-0") == null);
                    try screen.replay(ui.frame);
                    testAcknowledgeFullFrame(&ui);
                    try std.testing.expectEqual(history_before, screen.history_len);
                    for (browsing_before[0 .. dimensions.rows - 2], screen.grid[0 .. dimensions.rows - 2]) |old, restored|
                        try std.testing.expectEqualStrings(&old, &restored);
                    for (0..8) |_| try ui.parser.feed("\x1b[6~", sink);
                    try ui.draw();
                    try std.testing.expect(std.mem.find(u8, ui.frame, "row-0") == null);
                    try screen.replay(ui.frame);
                    testAcknowledgeFullFrame(&ui);
                    for (browsing_before[0 .. dimensions.rows - 2], screen.grid[0 .. dimensions.rows - 2]) |old, restored|
                        try std.testing.expectEqualStrings(&old, &restored);
                    try std.testing.expectEqual(history_before, screen.history_len);
                }
                _ = try ui.add(.assistant, "new-row");
                try replayToolFrame(&ui, &screen);
                // Releasing a repaired prefix for subsequent output must not
                // duplicate or lose ANY earlier line, including native history.
                for (0..history_length) |i| {
                    var marker: [16]u8 = undefined;
                    const value = try std.fmt.bufPrint(&marker, "row-{d:0>3}", .{i});
                    try std.testing.expectEqual(@as(usize, 1), screen.count(value));
                }
                try std.testing.expectEqual(@as(usize, 1), screen.count("new-row"));
                try popup.open(&ui, sink);
                try replayToolFrame(&ui, &screen);
                // A width ABA revokes every physical coordinate. The next fresh
                // frame establishes a bottom anchor without reclaiming stale rows
                // or regenerating completed record text.
                ui.resize(.{ .columns = dimensions.columns - 1, .rows = dimensions.rows });
                ui.resize(dimensions);
                try std.testing.expect(ui.tail_snapshot == null and ui.abandon_tail and !ui.tail_bottom);
                // ABA back to the original size grants no autonomous repaint.
                ui.clock_ms += 5000;
                ui.resize(dimensions);
                ui.animate();
                try std.testing.expect(!ui.drawReady() and ui.frame.len == 0);
                ui.requestDraw(); // Genuine input, not a geometry repair.
                try ui.draw();
                try std.testing.expect(std.mem.find(u8, ui.frame[0..ui.frame_clear_end], "\x1b[999B") == null);
                try std.testing.expect(std.mem.find(u8, ui.frame[0..ui.frame_clear_end], "\x1b[2J") == null);
                try std.testing.expect(std.mem.find(u8, ui.frame[0..ui.frame_clear_end], "\x1b[0J") == null);
                try std.testing.expect(std.mem.startsWith(u8, ui.frame, terminal_module.sync_begin ++ "\x1b[?25l\r"));
                try std.testing.expect(std.mem.find(u8, ui.frame[0..ui.frame_clear_end], "\x1b[2J") == null);
                try std.testing.expect(std.mem.find(u8, ui.frame, "row-0") == null);
                try screen.replay(ui.frame);
                testAcknowledgeFullFrame(&ui);
                try ui.parser.feed("\x1b", sink);
                try ui.parser.expireEscape(sink);
                try ui.parser.feed("\x15", sink);
                try ui.draw();
                try std.testing.expect(std.mem.find(u8, ui.frame, "row-0") == null);
                try screen.replay(ui.frame);
                testAcknowledgeFullFrame(&ui);
                // Closing revokes the popup rows. Rows that lived only inside the
                // revoked overlay are not regenerated, but nothing is duplicated.
                for (0..history_length) |i| {
                    var marker: [16]u8 = undefined;
                    const value = try std.fmt.bufPrint(&marker, "row-{d:0>3}", .{i});
                    try std.testing.expect(screen.count(value) <= 1);
                }
                try std.testing.expect(screen.count("new-row") <= 1);
                // Pre-ABA overlay pixels are terminal-managed now and may survive
                // outside our ownership. Only the freshly ACKed tail is ours to
                // claim: locate it from the real cursor and tail geometry instead
                // of scanning the whole grid, and require no candidate inside it.
                const tail_bottom = screen.row + ui.tail_cursor_rows_up;
                try std.testing.expect(ui.tail_height != 0 and tail_bottom == screen.rows - 1);
                try std.testing.expect(tail_bottom + 1 >= ui.tail_height);
                const tail_top = tail_bottom + 1 - ui.tail_height;
                try std.testing.expect(tail_top <= screen.row);
                // An empty composer is not a menu candidate. Below the full
                // prefix budget presentation.prompt drops the label, so the live
                // composer legitimately renders a plain "> " prompt. Derive
                // that prompt here rather than skipping composer-shaped rows:
                // the exemption below is exactly one cursor row, and every
                // other owned "> ..." row must still be rejected.
                const state_after = ui.connection.current();
                const narrow_prompt = try presentation.prompt(std.testing.allocator, state_after.model, null, dimensions.columns - 1, .{});
                defer narrow_prompt.deinit(std.testing.allocator);
                const plain_prompt = dimensions.columns < 8; // Reserve the last column; two names and three separators need five cells.
                if (plain_prompt) {
                    try std.testing.expectEqualStrings("> ", narrow_prompt.plain);
                } else {
                    // Wide layouts keep the model label, so the exemption is
                    // unreachable and a "> "-shaped row would still fail.
                    try std.testing.expect(!std.mem.startsWith(u8, narrow_prompt.plain, "> "));
                }
                try std.testing.expectEqual(@as(usize, 0), ui.editor.bytes.items.len);
                for (tail_top..tail_bottom + 1) |owned| {
                    if (!std.mem.startsWith(u8, &screen.grid[owned], "> ")) continue;
                    // Sole permitted case: the actual cursor row holding the
                    // empty plain-"> " composer, text trimmed to ">", with the
                    // cursor resting exactly after the two-glyph prompt.
                    try std.testing.expect(plain_prompt);
                    try std.testing.expectEqual(screen.row, owned);
                    try std.testing.expectEqualStrings(">", std.mem.trim(u8, &screen.grid[owned], " "));
                    try std.testing.expectEqual(@as(usize, 0), ui.editor.bytes.items.len);
                    try std.testing.expectEqual(@as(usize, 2), screen.col);
                }
                try popup.open(&ui, sink);
                try replayToolFrame(&ui, &screen);
                const resized: terminal_module.Size = if (dimensions.rows == 12)
                    .{ .columns = 80, .rows = 24 }
                else
                    .{ .columns = 16, .rows = 12 };
                ui.resize(resized);
                // This bounded no-reflow grid models the changed geometry;
                // every transcript marker fits both widths. No physical reflow
                // behavior or native viewport position is inferred here.
                screen.columns = resized.columns;
                screen.rows = resized.rows;
                screen.row = @min(screen.row, resized.rows - 1);
                screen.col = @min(screen.col, resized.columns - 1);
                try replayToolFrame(&ui, &screen);
                try std.testing.expect(ui.tail_bottom and ui.tail_height != 0);
                try std.testing.expectEqual(resized.rows - 1, screen.row + ui.tail_cursor_rows_up);
                try std.testing.expectEqual(resized, ui.tail_size);
                const resized_menu_height = ui.tail_height;
                try ui.parser.feed("\x1b", sink);
                try ui.parser.expireEscape(sink);
                try ui.parser.feed("\x15", sink);
                try ui.draw();
                try std.testing.expect(std.mem.find(u8, ui.frame, "row-0") == null);
                try screen.replay(ui.frame);
                testAcknowledgeFullFrame(&ui);
                // After the geometry change only the owned tail is painted at the
                // new width; completed rows are neither reflowed nor replayed and
                // never duplicated.
                for (0..history_length) |i| {
                    var marker: [16]u8 = undefined;
                    const value = try std.fmt.bufPrint(&marker, "row-{d:0>3}", .{i});
                    try std.testing.expect(screen.count(value) <= 1);
                }
                try std.testing.expect(screen.count("new-row") <= 1);
                // The ACKed overlay footprint remains owned after an empty close;
                // only its current composer row and legitimate footer hint may contain text.
                try std.testing.expectEqual(resized_menu_height, ui.tail_height);
                try std.testing.expect(ui.tail_snapshot != null);
                try std.testing.expectEqual(resized, ui.tail_size);
                const resized_bottom = screen.row + ui.tail_cursor_rows_up;
                try std.testing.expectEqual(resized.rows - 1, resized_bottom);
                try std.testing.expect(resized_bottom + 1 >= ui.tail_height);
                const resized_top = resized_bottom + 1 - ui.tail_height;
                try std.testing.expect(screen.row >= resized_top and screen.row <= resized_bottom);
                try std.testing.expectEqual(@as(usize, 0), ui.editor.bytes.items.len);
                var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
                defer arena.deinit();
                const expected_hint = try ui.hint(arena.allocator(), ui.connection.current());
                try std.testing.expect(expected_hint.len != 0);
                try std.testing.expect(std.mem.indexOfScalar(u8, expected_hint, '\n') == null);
                try std.testing.expectEqual(@as(usize, 1), ui.tail_composer_rows);
                const cols = @max(1, resized.columns - 1);
                const expected_hint_prefix = expected_hint[0..text.fitBytes(expected_hint, cols)];
                for (resized_top..resized_bottom + 1) |owned| {
                    if (owned == screen.row) continue;
                    if (expected_hint.len != 0 and owned == resized_bottom - 1) {
                        try std.testing.expectEqualStrings(std.mem.trim(u8, expected_hint_prefix, " "), std.mem.trim(u8, &screen.grid[owned], " "));
                    } else {
                        try std.testing.expectEqualStrings("", std.mem.trim(u8, &screen.grid[owned], " "));
                    }
                }
            }
        }
    }
}
test "slash menu grows a short tail and cannot authorize a clipped panel" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    ui.tail_height = 2;
    try ui.parser.feed("/", sink);
    try ui.draw();
    try std.testing.expect(ui.frame_height >= 4);
    try std.testing.expect(std.mem.find(u8, ui.frame, "/model") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "/login") != null);
    testAcknowledgeFullFrame(&ui);
    ui.resize(.{ .columns = 7, .rows = 6 });
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\t", sink);
    try std.testing.expectEqualStrings("/", ui.editor.bytes.items);
    try ui.parser.feed("\r", sink);
    try std.testing.expect(ui.model_picker == null and !ui.secret_mode);
}
test "reasoning window grows below the committed user row and never borrows it" {
    try text.initLocale();
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .columns = 80, .rows = 24 };
    // A small bottom-anchored tail: the user row and separator are already committed.
    _ = try ui.add(.user, "stream-task");
    try replayToolFrame(&ui, &screen);
    const tail_before = ui.tail_height;
    try std.testing.expect(tail_before != 0 and tail_before < 6);
    try std.testing.expectEqual(screen.rows - ui.tail_height, ui.menu_history.?.above.len);
    try std.testing.expect(std.mem.indexOf(u8, ui.menu_history.?.above[ui.menu_history.?.above.len - 2], "stream-task") != null);
    try std.testing.expectEqual(@as(usize, 1), screen.count("stream-task"));
    const history_before = screen.history_len;
    try ui.appendDraft(.reasoning, "think-one\nthink-two\nthink-three\nthink-four");
    try ui.draw();
    try screen.replay(ui.frame);
    // Thinking and the footer separator now follow the committed prompt gap.
    try std.testing.expectEqual(tail_before + 2, ui.frame_height);
    for ([_][]const u8{ "think-one", "think-two", "think-three" }) |marker| try std.testing.expect(!screen.visible(marker));
    try std.testing.expectEqual(@as(usize, 1), screen.count("think-four"));
    try std.testing.expectEqual(@as(usize, 1), screen.count("stream-task"));
    try expectBlankBetween(&screen, "stream-task", "think-four");
    try std.testing.expect(screen.visible("stream-task"));
    try std.testing.expectEqual(history_before + 2, screen.history_len);
    try std.testing.expectEqual(screen.rows - 1, screen.row);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(usize, 0), ui.menu_history.?.borrowed.len);
    const window_rows = ui.tail_height;
    // A later reasoning update repaints only that same row.
    try ui.appendDraft(.reasoning, "\nthink-five\nthink-six");
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expectEqual(window_rows, ui.frame_height);
    for ([_][]const u8{ "think-two", "think-four", "think-five" }) |marker| try std.testing.expect(!screen.visible(marker));
    try std.testing.expectEqual(@as(usize, 1), screen.count("think-six"));
    try std.testing.expectEqual(@as(usize, 1), screen.count("stream-task"));
    try expectBlankBetween(&screen, "stream-task", "think-six");
    try std.testing.expectEqual(history_before + 2, screen.history_len);
    testAcknowledgeFullFrame(&ui);
    // The canonical answer replaces the window; the user row is not replayed.
    try ui.appendDraft(.assistant, "final-answer");
    try std.testing.expect(ui.reasoning == null);
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expectEqual(@as(usize, 0), screen.count("think-"));
    try std.testing.expectEqual(@as(usize, 1), screen.count("stream-task"));
    try std.testing.expect(screen.visible("final-answer"));
    testAcknowledgeFullFrame(&ui);
}
test "inline stop during reasoning keeps user row and window visible" {
    try text.initLocale();
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .columns = 80, .rows = 24 };
    _ = try ui.add(.user, "stream-task");
    try replayToolFrame(&ui, &screen);
    const tail_before = ui.tail_height;
    try std.testing.expect(tail_before != 0 and tail_before < 6);
    // The stop confirmation grows forward without covering the user or window.
    const history_before = screen.history_len;
    try ui.appendDraft(.reasoning, "think-one\nthink-two\nthink-three\nthink-four");
    ui.busy = true;
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("\x03", sink);
    try std.testing.expect(ui.stop_open and !ui.stop_danger and !cancel.isRequested());
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expectEqual(history_before + (ui.frame_height -| tail_before), screen.history_len);
    try std.testing.expectEqual(@as(usize, 0), ui.frame_borrow_rows);
    try std.testing.expectEqual(@as(usize, 0), ui.frame_menu_history.?.borrowed.len);
    try std.testing.expect(screen.visible("> Continue"));
    try std.testing.expect(screen.visible("Stop task"));
    for ([_][]const u8{ "think-one", "think-two", "think-three" }) |marker| try std.testing.expect(!screen.visible(marker));
    for ([_][]const u8{ "stream-task", "think-four" }) |marker| {
        try std.testing.expect(screen.visible(marker));
        try std.testing.expectEqual(@as(usize, 1), screen.count(marker));
    }
    try expectBlankBetween(&screen, "stream-task", "think-four");
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(usize, 0), ui.menu_history.?.borrowed.len);
    const modal_history = screen.history_len;
    const modal_height = ui.tail_height;
    try Ui.key(&ui, .escape);
    try std.testing.expect(!ui.stop_open);
    try std.testing.expect(!cancel.isRequested());
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expectEqual(modal_history + (ui.frame_height -| modal_height), screen.history_len);
    try std.testing.expectEqual(@as(usize, 0), ui.frame_borrow_rows);
    try std.testing.expectEqual(@as(usize, 0), ui.frame_menu_history.?.borrowed.len);
    try std.testing.expect(!screen.visible("> Continue"));
    for ([_][]const u8{ "think-one", "think-two", "think-three" }) |marker| try std.testing.expect(!screen.visible(marker));
    for ([_][]const u8{ "stream-task", "think-four" }) |marker| {
        try std.testing.expect(screen.visible(marker));
        try std.testing.expectEqual(@as(usize, 1), screen.count(marker));
    }
    try expectBlankBetween(&screen, "stream-task", "think-four");
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(usize, 0), ui.menu_history.?.borrowed.len);
    try std.testing.expect(ui.tail_height >= tail_before);
    const restored_height = ui.tail_height;
    const restored_history = screen.history_len;
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expectEqual(restored_height, ui.frame_height);
    try std.testing.expectEqual(restored_history, screen.history_len);
    for ([_][]const u8{ "think-one", "think-two", "think-three" }) |marker| try std.testing.expect(!screen.visible(marker));
    for ([_][]const u8{ "stream-task", "think-four" }) |marker|
        try std.testing.expectEqual(@as(usize, 1), screen.count(marker));
    try expectBlankBetween(&screen, "stream-task", "think-four");
    try std.testing.expect(screen.visible("stream-task"));
    try std.testing.expectEqual(screen.rows - 1, screen.row);
    testAcknowledgeFullFrame(&ui);
}
test "resized reasoning frame revokes the old ACK without autonomous recovery" {
    try text.initLocale();
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .columns = 80, .rows = 24 };
    // Height-only shrink: the top `overflow` rows leave the viewport into native
    // history, the remaining rows move up, rows beyond the new logical height are
    // cleared, and the cursor drops by the same amount. Not a reflow model.
    const Shrink = struct {
        fn apply(target: *@import("../tests/regular_screen.zig").Screen, new_rows: usize) !void {
            const old_rows = target.rows;
            if (new_rows == 0 or new_rows >= old_rows or old_rows > target.grid.len) return;
            const overflow = old_rows - new_rows;
            if (target.history_len + overflow > target.history.len) return error.ScrollbackLimit;
            for (0..overflow) |i| target.history[target.history_len + i] = target.grid[i];
            target.history_len += overflow;
            for (0..new_rows) |row_index| target.grid[row_index] = target.grid[row_index + overflow];
            for (new_rows..target.grid.len) |row_index| target.grid[row_index] = @splat(' ');
            target.row -|= overflow;
            target.wrap = false;
            target.rows = new_rows;
        }
    };
    const markers = [_][]const u8{ "canon-c10", "canon-c11", "canon-c12", "canon-c13", "think-C" };
    const footer_rows = 3; // Gap, fixture notice and composer.
    const reasoning_footprint = reasoning_tail_rows + footer_rows;
    try seedCompactAckedTail(&ui, &screen);
    try ui.appendDraft(.reasoning, "think-A\nthink-B\nthink-C");
    try replayToolFrame(&ui, &screen);
    for (markers) |marker| try std.testing.expect(screen.count(marker) <= 1);
    // Partial geometry (same width, unknown height) grants no upward ownership.
    ui.tail_size = .{ .columns = ui.size.columns, .rows = ui.size.rows + 1 };
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "think-") == null);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    for (markers) |marker| try std.testing.expect(screen.count(marker) <= 1);
    const records_before = ui.records.items.len;
    // Height-only resize invalidates every old ACKed geometry.
    ui.resize(.{ .columns = 80, .rows = 18 });
    try Shrink.apply(&screen, 18);
    // Resize is not content: no timer and no animation pulse may stage a frame.
    ui.clock_ms += 5000;
    ui.resize(.{ .columns = 80, .rows = 18 });
    ui.animate();
    try std.testing.expect(!ui.drawReady() and !ui.dirty and ui.frame.len == 0);
    try std.testing.expect(ui.tail_snapshot == null and !ui.tail_bottom and ui.abandon_tail);
    try std.testing.expectEqual(@as(usize, 18), ui.size.rows);
    // The next genuine update establishes a bounded bottom anchor without
    // clearing the screen or reclaiming old coordinates.
    ui.requestDraw();
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "\x1b[999B") == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "\x1b[2J") == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "\x1b[0J") == null);
    try std.testing.expect(std.mem.startsWith(u8, ui.frame, terminal_module.sync_begin ++ "\x1b[?25l\r\x1b[18B"));
    // The bounded reasoning window carries its visible rows only; completed
    // canonical rows are neither reflowed nor replayed at the new width.
    try std.testing.expectEqual(reasoning_footprint, ui.frame_height);
    try std.testing.expect(std.mem.find(u8, ui.frame, "canon-c") == null);
    try screen.replay(ui.frame);
    // Old visible previews may remain after an interrupted geometry; they are
    // discarded display state, not a duplicate canonical record. No zero-ghost
    // or unique-viewport requirement survives the resize any more.
    try std.testing.expectEqual(records_before, ui.records.items.len);
    for (ui.records.items) |record| {
        if (record.kind == .reasoning) continue;
        try std.testing.expect(record.output);
    }
    // Freeze what that single frame produced; stability means no further
    // appends or duplicate rows, not that history matches the pre-resize state.
    var recovered: [markers.len]usize = undefined;
    for (markers, 0..) |marker, index| recovered[index] = screen.count(marker);
    const recovered_history = screen.history_len;
    testAcknowledgeFullFrame(&ui);
    // The fresh tail borrowed no unknown or old-width row.
    try std.testing.expectEqual(@as(usize, 0), ui.menu_history.?.borrowed.len);
    // The next stable frame keeps the same content-derived footprint without
    // replaying canonical rows.
    try ui.draw();
    try std.testing.expectEqual(reasoning_footprint, ui.frame_height);
    try screen.replay(ui.frame);
    for (markers, 0..) |marker, index| {
        try std.testing.expectEqual(recovered[index], screen.count(marker));
    }
    try std.testing.expectEqual(recovered_history, screen.history_len);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(usize, 0), ui.menu_history.?.borrowed.len);
}

test "terminal features help searches commands and shortcuts locally" {
    try text.initLocale();
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    try ui.feedInput("/help Ctrl+P\r");
    try std.testing.expectEqual(@as(usize, 1), ui.resume_picker.?.itemCount());
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "Search input history") != null);
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\x15\t");
    try std.testing.expectEqual(ui.resume_picker.?.shortcut_start, ui.resume_picker.?.selected);
    try ui.feedInput("\t");
    try std.testing.expectEqual(@as(usize, 0), ui.resume_picker.?.selected);
    try ui.feedInput("/logout");
    try std.testing.expectEqual(@as(usize, 1), ui.resume_picker.?.itemCount());
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "Sign out of a provider") != null);
    testAcknowledgeFullFrame(&ui);
    ui.resumeKey(.enter);
    try std.testing.expect(!ui.provider_open and !ui.busy);
    ui.resumeKey(.escape);
    try ui.feedInput("/");
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "Tab Complete") != null);
}

test "terminal features invalid rename keeps the draft and never submits it" {
    var fake: FakeRemote = .{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    try ui.feedInput("/rename\r");
    try std.testing.expectEqualStrings("/rename", ui.editor.bytes.items);
    try std.testing.expect(!ui.commandMenuVisible());
    try std.testing.expect(std.mem.find(u8, ui.notice.text, "/rename") != null);
    try ui.feedInput(" new title");
    fake.snapshot.busy = true;
    try ui.feedInput("\r");
    try std.testing.expectEqualStrings("/rename new title", ui.editor.bytes.items);
    try std.testing.expect(fake.manages == 0 and fake.submits == 0);
}
