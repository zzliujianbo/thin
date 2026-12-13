test "user card partial resize never strands a full background before its text" {
    inline for (.{ .before_user, .inside_user, .after_user }) |cut| try checkAbandonedRestore(cut, true);
}

test "resume divider partial resize does not replay a fully printed local caption" {
    const moved = theme.muted ++ "尾"; // Wrapping can restore several SGRs after the last glyph.
    try std.testing.expectEqual(moved.len, text.styledGlyphEnd(moved ++ theme.muted ++ theme.reset));
    try std.testing.expectEqual(@as(usize, 0), text.styledGlyphEnd(theme.muted ++ theme.reset));
    inline for (.{ .before_caption, .inside_caption, .caption, .after_caption, .baseline_after_caption, .before_user, .after_user }) |cut| try checkAbandonedRestore(cut, false);
}

test "regular transcript writes committed rows above a natural composer tail without role tags" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    _ = try ui.add(.user, "unique committed user");
    try ui.appendDraft(.assistant, "uncanonical draft");
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "unique committed user") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "Streaming") == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "History preview") == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "[user]") == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "[assistant") == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, theme.user_background) != null);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try screen.replay(ui.frame);
    // One released user row above the gap+draft body and the hinted composer.
    try std.testing.expectEqual(screen.rows - 1, screen.row);
    try std.testing.expect(std.mem.find(u8, &screen.grid[screen.rows - 1 - ui.frame_height], "unique committed user") != null);
    try std.testing.expect(!ui.records.items[0].output);
    try std.testing.expectEqual(@as(usize, 5), ui.frame_height); // One committed user row, no full-screen padding.
    testAcknowledgeFullFrame(&ui);
    try std.testing.expect(ui.records.items[0].output);
    try std.testing.expect(!ui.records.items[1].output);
    try ui.replaceCommitted(&.{.{ .text = "unique canonical reply" }}, false, true);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "unique committed user") == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "uncanonical draft") == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "unique canonical reply") != null);
    try std.testing.expectEqual(@as(usize, 3), ui.frame_height); // Leading gap + canonical body, no title.
    try screen.replay(ui.frame);
    try std.testing.expectEqual(screen.rows - 1, screen.row);
    testAcknowledgeFullFrame(&ui);
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expectEqual(screen.rows - 1, screen.row);
    try std.testing.expectEqual(@as(usize, 1), screen.count("unique canonical reply"));
    try std.testing.expect(std.mem.find(u8, ui.frame, "unique canonical reply") == null);
    try std.testing.expect(std.mem.startsWith(u8, ui.frame, terminal_module.sync_begin ++ "\x1b[?25l\r\x1b[2A"));
    for ([_][]const u8{ "1049", "1047", "\x1b[H", "\x1b[2J", ";1H" }) |forbidden|
        try std.testing.expect(std.mem.find(u8, ui.frame, forbidden) == null);
}
test "static assistant EOF drains once without phantom transcript rows" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    const index = try ui.add(.assistant, "static-row-one\nstatic-row-two");
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(ui.records.items[index].output);
    try std.testing.expect(ui.records.items[index].stream.?.isDrained());
    const before = screen.grid;
    const history_before = screen.history_len;
    const above_before = ui.menu_history.?.above.len;
    const owned_rows = ui.menu_history.?.above.ptr;
    try ui.draw();
    try std.testing.expectEqual(above_before, ui.frame_menu_history.?.above.len);
    try std.testing.expect(above_before != 0 and ui.frame_menu_history.?.above.ptr == owned_rows);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expect(ui.menu_history.?.above.ptr == owned_rows);
    try std.testing.expectEqual(history_before, screen.history_len);
    for (before[0 .. ui.size.rows - 2], screen.grid[0 .. ui.size.rows - 2]) |old, actual|
        try std.testing.expectEqualStrings(&old, &actual);
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("/", sink);
    try ui.draw();
    // Opening a menu may borrow owned rows, but cannot append new transcript.
    const menu_history = ui.frame_menu_history.?;
    try std.testing.expectEqual(above_before, menu_history.above.len + menu_history.borrowed.len);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(history_before, screen.history_len);
}
test "growing a compact live tail keeps replaceable drafts out of scrollback" {
    for ([_]bool{ false, true }) |same_final| {
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        var old: std.ArrayList(u8) = .empty;
        defer old.deinit(std.testing.allocator);
        for (0..20) |_| try old.appendSlice(std.testing.allocator, "older-row\n");
        try old.appendSlice(std.testing.allocator, "last-older-row");
        _ = try ui.add(.assistant, old.items);
        var screen: @import("../tests/regular_screen.zig").Screen = .{};
        try replayToolFrame(&ui, &screen);
        try std.testing.expectEqual(@as(usize, 3), ui.tail_height);
        try std.testing.expectEqual(@as(usize, 23), screen.row);

        try ui.appendDraft(.assistant, "growth-draft-marker\nsecond-draft-line");
        try replayToolFrame(&ui, &screen);
        try std.testing.expectEqual(@as(usize, 6), ui.tail_height); // Gap + two draft rows + hinted footer; no preview-title row.
        try std.testing.expectEqual(@as(usize, 23), screen.row);
        const draft_row = screen.row;
        for (screen.history[0..screen.history_len]) |line| try std.testing.expect(std.mem.find(u8, &line, "growth-draft-marker") == null);

        try ui.replaceCommitted(&.{.{ .text = if (same_final) "growth-draft-marker" else "different-final-marker" }}, false, true);
        try replayToolFrame(&ui, &screen);
        try std.testing.expectEqual(@as(usize, @intFromBool(same_final)), screen.count("growth-draft-marker"));
        try std.testing.expectEqual(@as(usize, @intFromBool(!same_final)), screen.count("different-final-marker"));
        try std.testing.expectEqual(@as(usize, 0), screen.count("second-draft-line"));
        // The released rows plus reused tail preserve the physical bottom.
        try std.testing.expectEqual(draft_row, screen.row);
        try std.testing.expectEqual(@as(usize, 4), ui.tail_height);
    }
}
test "user thinking streaming prefixes and revised replies keep explicit gaps" {
    for ([_]usize{ 80, 20 }) |columns| {
        var harness: UiFixture = .{};
        var ui = harness.init(null);
        defer harness.deinit(&ui);
        ui.size.columns = columns;
        var screen: @import("../tests/regular_screen.zig").Screen = .{};
        _ = try ui.add(.user, "user-row-one\nuser-row-end");
        try ui.appendDraft(.reasoning, "old-think\nthink-first\nthink-second\nthink-last");
        try ui.draw();
        try screen.replay(ui.frame);
        try expectTranscriptGap(&screen, "user-row-end", "think-last");
        try std.testing.expect(screen.visible("think-last"));
        try std.testing.expectEqual(@as(usize, 1), screen.count("think-last"));
        for ([_][]const u8{ "old-think", "think-first", "think-second" }) |marker| try std.testing.expectEqual(@as(usize, 0), screen.count(marker));
        // Two released user rows and the live reasoning stay above the footer.
        try std.testing.expectEqual(screen.rows - 1, screen.row);
        testAcknowledgeFullFrame(&ui);
        try ui.appendDraft(.reasoning, "\nthink-new\nthink-new-last");
        try ui.draw();
        try screen.replay(ui.frame);
        try expectTranscriptGap(&screen, "user-row-end", "think-new-last");
        try std.testing.expect(screen.visible("think-new-last"));
        try std.testing.expectEqual(@as(usize, 1), screen.count("think-new-last"));
        for ([_][]const u8{ "old-think", "think-first", "think-second", "think-last" }) |marker| try std.testing.expectEqual(@as(usize, 0), screen.count(marker));
        try std.testing.expectEqual(screen.rows - 1, screen.row);
        testAcknowledgeFullFrame(&ui);
        try ui.appendDraft(.assistant, "live-start\nlive-end");
        try ui.draw();
        try screen.replay(ui.frame);
        try expectTranscriptGap(&screen, "user-row-end", "live-start");
        try std.testing.expectEqual(screen.rows - 1, screen.row);
        try std.testing.expectEqual(@as(usize, 0), screen.count("think-"));
        try std.testing.expect(std.mem.indexOf(u8, ui.frame, "Streaming") == null);
        try std.testing.expect(std.mem.indexOf(u8, ui.frame, "History preview") == null);
        testAcknowledgeFullFrame(&ui);
        // Growing native history preserves the original start and its gap,
        // instead of clipping the stream into a moving last-screen window.
        for (0..60) |i| {
            const delta = try std.fmt.allocPrint(std.testing.allocator, "\nlive-line-{d}", .{i});
            defer std.testing.allocator.free(delta);
            try ui.appendDraft(.assistant, delta);
        }
        const prior_tail = ui.tail_height;
        try ui.draw();
        // draw stages a new tail; tail_height remains the prior complete ACK.
        try std.testing.expectEqual(prior_tail, ui.tail_height);
        try screen.replay(ui.frame);
        try expectTranscriptGap(&screen, "user-row-end", "live-start");
        try std.testing.expect(screen.count("live-line-") > 0);
        try std.testing.expectEqual(@as(usize, 1), screen.count("user-row-end"));
        // The draft grew past the window, so its tail ends on the physical bottom
        // without necessarily owning every physical row.
        try std.testing.expectEqual(@as(usize, 23), screen.row);
        // The staged footprint is the remaining draft rows after the pending
        // released prefix, plus any fresh leading gap and the fixture footer,
        // clamped to the physical window. A short bottom-anchored tail is valid.
        const draft_record = &ui.records.items[ui.draft.?];
        const released = draft_record.pending_stream_rows;
        try std.testing.expect(released != 0);
        const remaining = draft_record.lines.len -| released;
        const leading_gap: usize = @intFromBool(released == 0);
        const fixture_footer_rows: usize = 3; // notice, separator, composer
        const staged = @min(ui.size.rows, remaining + leading_gap + fixture_footer_rows);
        try std.testing.expectEqual(staged, ui.frame_height);
        testAcknowledgeFullFrame(&ui);
        try std.testing.expectEqual(staged, ui.tail_height);
        // First row owned by the ACKed tail: the revision frame starts here.
        try ui.replaceCommitted(&.{.{ .text = "formal-final" }}, false, true);
        try ui.draw();
        try screen.replay(ui.frame);
        try expectTranscriptGap(&screen, "Response revised", "formal-final");
        try std.testing.expectEqual(@as(usize, 1), screen.count("formal-final"));
        try std.testing.expect(screen.count("live-line-") > 0);
        try std.testing.expectEqual(@as(usize, 1), screen.count("user-row-end"));
        // The revision and its footer remain anchored at the physical bottom.
        try std.testing.expectEqual(screen.rows - 1, screen.row);
        testAcknowledgeFullFrame(&ui);
    }
}
test "folded paste uses one composer row and visual cursor stops on both axes" {
    const a = std.testing.allocator;
    try text.initLocale();
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.natural_flow = true;
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    screen.row = screen.rows - 1;
    ui.entry_origin = .{ .size = ui.size, .row = screen.row };
    _ = try ui.add(.assistant, "keep row above the input");
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("pre", sink);
    try ui.draw();
    try screen.replay(ui.frame);
    const prefix_col = screen.col;
    testAcknowledgeFullFrame(&ui);

    const payload = "first private line\nsecond private line\nlast private line";
    try ui.parser.feed("\x1b[200~first private line\r", sink);
    // CRLF split across reads still counts once. Text after the terminator
    // belongs to the ordinary editor, even though it shares the paste batch.
    try ui.parser.feed("\nsecond private line\nlast private line\x1b[201~tail\r", sink);
    try std.testing.expectEqualStrings("pre" ++ payload ++ "tail", ui.editor.bytes.items);
    try ui.draw();
    try std.testing.expectEqual(@as(usize, 1), ui.frame_composer_rows);
    try std.testing.expectEqual(@as(usize, 0), ui.frame_menu_history.?.editor_loan);
    try std.testing.expect(std.mem.find(u8, ui.frame, "private line") == null);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const projected = try ui.editor.displayText(arena.allocator());
    try std.testing.expect(std.mem.startsWith(u8, projected, "pre[") and std.mem.endsWith(u8, projected, "#1 +3 lines]tail"));
    const label = projected["pre".len .. projected.len - "tail".len];
    try screen.replay(ui.frame);
    try std.testing.expect(screen.visible(projected));
    try std.testing.expect(screen.visible("keep row above the input"));
    try std.testing.expectEqual(prefix_col + text.width(label) + "tail".len, screen.col);
    testAcknowledgeFullFrame(&ui);

    // An ordinary LF stays visible. From its row, Up lands two characters
    // into the first row's literal suffix, not inside the multiline payload.
    try ui.parser.feed("\n", sink);
    for (0.."pre".len + text.width(label) + 2) |_| try ui.parser.feed("s", sink);
    const end = ui.editor.cursor;
    try ui.parser.feed("\x1b[A", sink);
    try std.testing.expectEqual("pre".len + payload.len + 2, ui.editor.cursor);
    try ui.draw();
    try std.testing.expectEqual(@as(usize, 2), ui.frame_composer_rows);
    try screen.replay(ui.frame);
    try std.testing.expectEqual(screen.rows - 2, screen.row);
    try std.testing.expectEqual(prefix_col + text.width(label) + 2, screen.col);
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\x1b[B", sink);
    try std.testing.expectEqual(end, ui.editor.cursor);
    try ui.parser.feed("\x1b[H\x06\x06\x06\x06", sink);
    try std.testing.expectEqual("pre".len + payload.len, ui.editor.cursor);
    try ui.parser.feed("\x02\x0b", sink);
    try std.testing.expectEqualStrings("pre", ui.editor.bytes.items);
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expectEqual(@as(usize, 1), ui.frame_composer_rows);
    try std.testing.expect(!screen.visible(label));
    testAcknowledgeFullFrame(&ui);

    // At eight layout cells the label itself spans several rows. When the
    // destination is inside it, an arrow must cross to a legal edge, not stall.
    ui.resize(.{ .columns = 9, .rows = 12 });
    try ui.parser.feed("\x1b[200~a\nb\x1b[201~", sink);
    try ui.parser.feed("\x02\x1b[B", sink);
    try std.testing.expectEqual(ui.editor.bytes.items.len, ui.editor.cursor);
    try ui.parser.feed("\x1b[A", sink);
    try std.testing.expectEqual("pre".len, ui.editor.cursor);
}

test "folded paste submits and queues raw bytes only on a subsequent Enter" {
    const payload = "  original\n中文\ntrailing  ";
    for ([_]bool{ false, true }) |busy| {
        var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .busy = busy, .control_epoch = 6 } };
        var harness: UiFixture = .{};
        var ui = harness.init(&fake);
        defer harness.deinit(&ui);
        ui.remote_kind = .prompt;
        const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
        try ui.parser.feed("\x1b[200~" ++ payload ++ "\x1b[201~\r\x1b\r", sink);
        try std.testing.expectEqual(@as(usize, 0), fake.submits + fake.enqueues);
        try std.testing.expectEqualStrings(payload, ui.editor.bytes.items);
        try ui.draw();
        try std.testing.expect(std.mem.find(u8, ui.frame, "#1 +3 lines]") != null);
        testAcknowledgeFullFrame(&ui);
        try ui.parser.feed("\r", sink);
        try std.testing.expectEqual(@as(usize, @intFromBool(!busy)), fake.submits);
        try std.testing.expectEqual(@as(usize, @intFromBool(busy)), fake.enqueues);
        try std.testing.expectEqualStrings(payload, fake.text[0..fake.text_len]);
    }
}

test "folded paste preserves slash masking and retained bang command provenance" {
    var fake: FakeRemote = .{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    try ui.feedInput("\x1b[200~/login private\ncredential\x1b[201~");
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "/login [arguments hidden; no key argument]") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "private") == null and std.mem.find(u8, ui.frame, "credential") == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "#1 +2 lines]") == null and !ui.commandMenuVisible());
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\x15");
    try ui.feedInput("x\x1b[200~!first\nsecond\x1b[201~");
    try ui.feedInput("\x01\x06\x15\r"); // Mixed edit + CR is not a standalone Enter.
    try std.testing.expectEqualStrings("!first\nsecond", ui.editor.bytes.items);
    try std.testing.expect(ui.editor_pasted and !ui.command_mode);
    try std.testing.expectEqual(@as(usize, 0), fake.submits + fake.enqueues);
    try ui.feedInput("\r");
    try std.testing.expectEqual(@as(usize, 1), fake.submits);
    try std.testing.expectEqual(session_client.TaskKind.command, fake.last_submit_kind);
    try std.testing.expectEqualStrings("!first\nsecond", fake.text[0..fake.text_len]);
}

test "composer history arrows require exact origin while slash arrows only select commands" {
    const a = std.testing.allocator;
    try text.initLocale();
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    for ([_][]const u8{ "first\n中文", "second" }) |message|
        ui.input_history.commit(a, try ui.input_history.prepare(a, message));
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("\x1b[B", sink);
    try std.testing.expectEqualStrings("", ui.editor.bytes.items);
    try ui.parser.feed("\x1b[A", sink);
    try std.testing.expectEqualStrings("second", ui.editor.bytes.items);
    try ui.parser.feed("\x1b[A\x1b[A", sink);
    try std.testing.expectEqualStrings("first\n中文", ui.editor.bytes.items);
    try ui.parser.feed("\x1b[B\x1b[B", sink);
    try std.testing.expectEqualStrings("", ui.editor.bytes.items);
    try ui.parser.feed("manual\x1b[A\x1b[B", sink);
    try std.testing.expectEqualStrings("manual", ui.editor.bytes.items);
    try ui.parser.feed("\x15\x1b[A\x1b[F-edited\x1b[A\x1b[B", sink);
    try std.testing.expectEqualStrings("second-edited", ui.editor.bytes.items);
    try std.testing.expect(ui.input_history.index == null);
    try ui.parser.feed("\x15/\x1b[B", sink);
    try std.testing.expectEqualStrings("/", ui.editor.bytes.items);
    try std.testing.expectEqual(command_menu_module.Command.auth, ui.command_menu.choice(ui.command_matches).?);
    try std.testing.expect(!ui.busy and ui.future == null); // Browsing is never submission.
    ui.wipeEditor();
    ui.beginSecret(null);
    try ui.parser.feed("fake-secret-never-history", sink);
    ui.endSecret();
    try std.testing.expectEqual(@as(usize, 2), ui.input_history.entries.items.len);
    try std.testing.expectEqualStrings("second", ui.input_history.target(false).?.text);
}
test "composer arrows move visual rows and only exact origin browses history with draft restoration" {
    const a = std.testing.allocator;
    try text.initLocale();
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.size = .{ .columns = 30, .rows = 12 };
    for ([_][]const u8{ "older", "newer" }) |message|
        ui.input_history.commit(a, try ui.input_history.prepare(a, message));
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const prepared = try ui.prepareComposer(arena.allocator(), ui.connection.current(), 29);
    const first_width = 29 - text.width(prepared.decoration.plain);
    const draft = try a.alloc(u8, first_width * 3 + 3);
    defer a.free(draft);
    @memset(draft, 'x');
    _ = try ui.editor.insert(draft);
    ui.editor_pasted = true;
    ui.editor.cursor = first_width + 2;
    try Ui.key(&ui, .up);
    try std.testing.expectEqual(@as(usize, 2), ui.editor.cursor);
    try Ui.key(&ui, .up);
    try std.testing.expectEqual(@as(usize, 2), ui.editor.cursor);
    try Ui.key(&ui, .up); // Top row, nonzero column: never browse history.
    try std.testing.expectEqual(@as(usize, 2), ui.editor.cursor);
    try std.testing.expect(ui.input_history.index == null);
    try Ui.key(&ui, .down);
    try std.testing.expectEqual(first_width + 2, ui.editor.cursor);
    try std.testing.expectEqualStrings(draft, ui.editor.bytes.items);
    try Ui.key(&ui, .home);
    try Ui.key(&ui, .up);
    try std.testing.expectEqualStrings("newer", ui.editor.bytes.items);
    try std.testing.expectEqual(@as(usize, 0), ui.editor.cursor);
    try Ui.key(&ui, .up);
    try std.testing.expectEqualStrings("older", ui.editor.bytes.items);
    try Ui.key(&ui, .down);
    try std.testing.expectEqualStrings("newer", ui.editor.bytes.items);
    try Ui.key(&ui, .down);
    try std.testing.expectEqualStrings(draft, ui.editor.bytes.items);
    try std.testing.expect(ui.editor_pasted and ui.history_draft == null and ui.input_history.index == null);
    try std.testing.expectEqual(@as(usize, 0), ui.editor.cursor);
    try std.testing.expect(!ui.busy and ui.future == null);
}
