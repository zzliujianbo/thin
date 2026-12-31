test "cd directory menu browses acknowledged server project and HOME rows without submitting a prompt" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "entry/local A");
    try tmp.dir.createDirPath(io, "entry/local B");
    try tmp.dir.createDirPath(io, "server alpha");
    try tmp.dir.createDirPath(io, "server beta/project C");
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const home = buf[0..try tmp.dir.realPath(io, &buf)];
    const project = try std.fs.path.join(std.testing.allocator, &.{ home, "entry" });
    defer std.testing.allocator.free(project);
    var fake: FakeRemote = .{ .project_dir = project, .suggestion = .{ .generation = 1, .status = .ready, .text = .from("hidden proposal") } };
    var cancel = p.Cancellation{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, io, &cancel);
    defer bridge.deinit();
    var ui = remoteUi(&fake, &bridge, &cancel);
    defer ui.deinit();
    ui.connection.home_dir = home;

    try ui.feedInput("/cd \r"); // Unseen first row cannot change project.
    try std.testing.expectEqual(@as(usize, 0), fake.manages);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "> local A") != null and std.mem.find(u8, ui.frame, "local B") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "hidden proposal") == null);
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("~/server ");
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "> server alpha") != null and std.mem.find(u8, ui.frame, "server beta") != null);
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\x1b[B\t\r"); // Newly selected beta needs its own ACK.
    try std.testing.expectEqualStrings("/cd ~/server ", ui.editor.bytes.items);
    try ui.draw();
    ui.frame_offset = ui.frame.len - 1;
    ui.finishFrame();
    try ui.feedInput("\t");
    try std.testing.expectEqualStrings("/cd ~/server ", ui.editor.bytes.items);
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\t\x0b\x1b[3~\r"); // Ctrl-K and Delete at end are no-ops, not consent.
    try std.testing.expectEqualStrings("/cd ~/server beta/", ui.editor.bytes.items);
    try std.testing.expectEqual(@as(usize, 0), fake.manages);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "> project C") != null);
    ui.frame_offset = ui.frame.len - 1;
    ui.finishFrame();
    try ui.feedInput("\r");
    try std.testing.expectEqual(@as(usize, 0), fake.manages);
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\x1b[A"); // Explicit selection, even for one child.
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    fake.snapshot.steering = 1;
    try ui.feedInput("\r");
    try std.testing.expectEqual(@as(usize, 0), fake.manages);
    try std.testing.expectEqualStrings(directory_idle_hint, ui.notice.text);
    try std.testing.expectEqualStrings("/cd ~/server beta/", ui.editor.bytes.items);
    fake.snapshot.steering = 0;
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\r");
    try std.testing.expectEqualStrings("~/server beta/project C", fake.text[0..fake.text_len]);
    try std.testing.expect(fake.manages == 1 and fake.submits == 0 and fake.enqueues == 0 and ui.input_history.entries.items.len == 0);
}

test "cd directory menu leaves literal paths and paste with their owner and never rescans on redraw" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "topic-one/child");
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var fake: FakeRemote = .{ .project_dir = buf[0..try tmp.dir.realPath(io, &buf)] };
    var cancel = p.Cancellation{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, io, &cancel);
    defer bridge.deinit();
    var ui = remoteUi(&fake, &bridge, &cancel);
    defer ui.deinit();
    try ui.feedInput("/cd topic");
    try ui.draw();
    try std.testing.expectEqualStrings("topic-one", ui.directory_menu.?.items[0]);
    testAcknowledgeFullFrame(&ui);
    // The exact directory is absent from the cached (potentially bounded)
    // listing. Enter must still select the typed path, not its visible sibling.
    try tmp.dir.createDirPath(io, "topic");
    try ui.draw();
    try std.testing.expectEqual(@as(usize, 1), ui.directory_menu.?.items.len);
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\r");
    try std.testing.expectEqualStrings("topic", fake.text[0..fake.text_len]);
    try ui.feedInput("/cd topic-one/");
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\r");
    try std.testing.expectEqualStrings("topic-one/", fake.text[0..fake.text_len]);

    try ui.feedInput("/cd topic-o");
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    const original = ui.size;
    ui.resize(.{ .columns = 9, .rows = original.rows });
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\r"); // Clipping the candidate cannot authorize it.
    try std.testing.expectEqual(@as(usize, 2), fake.manages);
    ui.resize(original);
    try ui.feedInput("\r");
    try std.testing.expectEqual(@as(usize, 2), fake.manages);
    try ui.feedInput("\x04\r"); // Dismiss the directory candidates, do not switch projects.
    try ui.draw();
    try std.testing.expect(!ui.commandMenuVisible());
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqualStrings("/cd topic-o", ui.editor.bytes.items);
    try ui.feedInput("\x15\x1b[200~/cd topic-o\x1b[201~\r");
    try ui.draw();
    try std.testing.expect(ui.commandMenuVisible());
    try std.testing.expectEqualStrings("topic-one", ui.directory_menu.?.items[0]);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(usize, 2), fake.manages);
    try ui.feedInput("\r");
    try std.testing.expectEqualStrings("topic-o", fake.text[0..fake.text_len]);
    try std.testing.expectEqual(@as(usize, 3), fake.manages);

    try ui.feedInput("\x1b[200~/cd\x1b[201~");
    try ui.feedInput("    topic-o"); // Edit arguments after pasting just the slash token.
    try ui.draw();
    try std.testing.expectEqualStrings("/cd    topic-o", ui.editor.bytes.items);
    try std.testing.expect(std.mem.find(u8, ui.frame, "/cd    topic-o") != null and ui.command_matches.len == 0);
    try std.testing.expectEqualStrings("topic-one", ui.directory_menu.?.items[0]);
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\x1b[B\r"); // New selection needs its own frame.
    try std.testing.expectEqual(@as(usize, 3), fake.manages);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\t\r");
    try std.testing.expectEqualStrings("/cd topic-one/", ui.editor.bytes.items);
    try std.testing.expectEqual(@as(usize, 3), fake.manages);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\x1b[B");
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\r\r"); // Even an ACKed selected path needs a standalone Enter.
    try std.testing.expectEqual(@as(usize, 3), fake.manages);
    try ui.feedInput("\r");
    try std.testing.expectEqualStrings("topic-one/child", fake.text[0..fake.text_len]);
    try std.testing.expect(fake.manages == 4 and fake.submits == 0 and fake.enqueues == 0);
}

test "cd directory menu discards stopped read keys but drains every split paste opener" {
    const open = "\x1b[200~";
    const close = "\x1b[201~";
    var fake: FakeRemote = .{ .project_dir = "/entry" };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    for (1..open.len + 1) |n| {
        try ui.feedInput(("/cd\rignored" ++ open)[0 .. "/cd\rignored".len + n]);
        try ui.feedInput(open[n..]);
        try ui.feedInput("private draft\r/cd private\r");
        // A second paste can start in the discarded terminator read too.
        try ui.feedInput(close ++ "\r" ++ open);
        try ui.feedInput("second\r" ++ close ++ "\r");
        try std.testing.expect(!ui.busy and ui.editor.bytes.items.len == 0 and ui.input_history.entries.items.len == 0);
        try std.testing.expect(fake.manages == 0 and fake.submits == 0 and fake.enqueues == 0);
        try std.testing.expectEqual(2 * n, ui.records.items.len);
        try expectCommandInput(&ui.records.items[2 * n - 2], "/cd");
        try expectNoticeRow(&ui.records.items[2 * n - 1], .plain, "/entry");
    }
    try ui.feedInput("ok");
    try std.testing.expectEqualStrings("ok", ui.editor.bytes.items);
}

test "cd directory menu rejects stripped bytes in typed and terminator-tail paths" {
    var fake: FakeRemote = .{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    for ([_]bool{ false, true }) |tail| inline for (.{ "\xff", "\xe4", "\x00", "\x1b[99~" }) |discarded| {
        if (tail) try ui.feedInput("\x1b[200~/cd a\x1b[201~" ++ discarded) else try ui.feedInput("/cd a" ++ discarded);
        try ui.feedInput("b");
        try std.testing.expectEqualStrings("/cd ab", ui.editor.bytes.items);
        try ui.feedInput("\r");
        try std.testing.expectEqualStrings("Invalid directory path", ui.notice.text);
        try std.testing.expect(fake.manages == 0 and fake.submits == 0 and fake.enqueues == 0);
        try ui.feedInput("\x15");
    };
    try ui.feedInput("/cd ab\r");
    try std.testing.expectEqual(@as(usize, 1), fake.manages);
    try std.testing.expectEqualStrings("ab", fake.text[0..fake.text_len]);
}

test "cd directory menu quotes edge spaces without confusing literal quotes or authorizing clipping" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ " project ", "\" project \"", "project", "project " }) |name| try tmp.dir.createDir(t.io, name, .default_dir);
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var fake: FakeRemote = .{ .project_dir = buf[0..try tmp.dir.realPath(t.io, &buf)] };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    try ui.feedInput("/cd ");
    try ui.draw();
    for ([_][]const u8{ "> \" project \"", "  \"\\\" project \\\"\"", "  project", "  \"project \"" }) |label| try t.expect(std.mem.find(u8, ui.frame, label) != null);
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("   "); // More separators, not a prefix for names starting with spaces.
    try ui.draw();
    try t.expectEqual(@as(usize, 4), ui.directory_menu.?.items.len);
    for ([_][]const u8{ " project ", "\" project \"", "project", "project " }, ui.directory_menu.?.items) |name, item| try t.expectEqualStrings(name, item);
    testAcknowledgeFullFrame(&ui);
    const original = ui.size;
    ui.resize(.{ .columns = 12, .rows = original.rows });
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\r"); // Raw name fits; quoted label does not.
    try t.expectEqual(@as(usize, 0), fake.manages);
    ui.resize(original);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\r");
    try t.expectEqualStrings(" project ", fake.text[0..fake.text_len]);
    try t.expectEqual(@as(usize, 1), fake.manages);
}

test "cd directory menu round trips a leading-space name through Tab and literal Enter" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, " two  words /child");
    try tmp.dir.createDirPath(t.io, "two  words /wrong");
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var fake: FakeRemote = .{ .project_dir = buf[0..try tmp.dir.realPath(t.io, &buf)] };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);

    try ui.feedInput("/cd   ");
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\t\r");
    try t.expectEqualStrings("/cd ./ two  words /", ui.editor.bytes.items);
    try t.expectEqual(@as(usize, 0), fake.manages);
    try ui.draw();
    try t.expectEqualStrings("./ two  words /child", ui.directory_menu.?.items[0]);
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\r");
    try t.expectEqualStrings("./ two  words /", fake.text[0..fake.text_len]);

    // Both names exist. Separators alone must not select the leading-space one.
    try ui.feedInput("/cd     two  words \r");
    try t.expectEqualStrings("two  words ", fake.text[0..fake.text_len]);
    try ui.feedInput("/cd     ./ two  words \r");
    try t.expectEqualStrings("./ two  words ", fake.text[0..fake.text_len]);
    try t.expect(fake.manages == 3 and fake.submits == 0 and fake.enqueues == 0);
}

test "cd directory menu allocation failure keeps only the literal manual command" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(t.io, "sibling", .default_dir);
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var fake: FakeRemote = .{ .project_dir = buf[0..try tmp.dir.realPath(t.io, &buf)] };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    for (0..3) |index| {
        try ui.feedInput("/cd si");
        var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = index });
        ui.allocator = failing.allocator();
        defer ui.allocator = t.allocator;
        try ui.feedInput("\t");
        try t.expect(failing.has_induced_failure and ui.directory_menu == null);
        ui.allocator = t.allocator;
        try ui.draw(); // No hidden retry or auto-selection on this revision.
        testAcknowledgeFullFrame(&ui);
        try t.expect(ui.directory_menu == null);
        try ui.feedInput("\r");
        try t.expectEqualStrings("si", fake.text[0..fake.text_len]);
        try t.expectEqual(index + 1, fake.manages);
    }
}

test "multiline and damaged drafts cannot authorize exact or menu expanded commands" {
    var actions: FakeAsync = .{};
    defer actions.deinit();
    var fake: FakeRemote = .{};
    var harness: UiFixture = .{};
    var ui = harness.initAsync(&fake, &actions);
    defer harness.deinit(&ui);
    for ([_][]const u8{ "\n/review", "/review\n", " /compact\n ", "\n/resume", "/new\n", "/ne\xffw", "/re\x00view", "/compact\xe2", "/resu\x1b[99~me", "/new\x1b[\x03", "/review\x1b[\x04" }) |raw| {
        try ui.feedInput(raw);
        const draft = try std.testing.allocator.dupe(u8, ui.editor.bytes.items);
        defer std.testing.allocator.free(draft);
        try std.testing.expect(draft.len != 0);
        try ui.feedInput("\r");
        try std.testing.expectEqualStrings(draft, ui.editor.bytes.items);
        try std.testing.expect(actions.next == 0 and fake.manages + fake.submits + fake.enqueues == 0);
        try std.testing.expect(ui.resume_pending == null and ui.resume_picker == null);
        ui.wipeEditor();
    }
    try ui.feedInput("\x1b[200~/login\nfake-private-argument\x1b[201~");
    try ui.feedInput("\r"); // The damaged/multiline login draft is private; do not retain it.
    try std.testing.expectEqualStrings("", ui.editor.bytes.items);
    try std.testing.expect(!ui.provider_open and !ui.secret_mode and actions.next == 0);
    try ui.feedInput("/rev");
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\xff");
    try ui.draw();
    try std.testing.expect(!ui.commandMenuVisible());
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\r"); // Never expand /rev from the damaged draft.
    try std.testing.expect(actions.next == 0 and ui.input_history.entries.items.len == 0);
    try std.testing.expectEqualStrings("/rev", ui.editor.bytes.items);
    try ui.feedInput("\x15\x1b[200~/new\x1b[20"); // Explicitly replace the retained draft.
    try ui.submit(); // Even non-key submit paths cannot use a partial marker.
    try std.testing.expect(actions.next == 0 and ui.parser.pasted);
    try ui.feedInput("1~\r");
    try std.testing.expectEqualStrings("/new", ui.editor.bytes.items);
    try std.testing.expect(actions.next == 0);
    try ui.feedInput("\r");
    try std.testing.expectEqual(@as(usize, 1), actions.next);
    try std.testing.expect(actions.requests[0].?.action.manage == .new_session);
}

test "cd rejects controls even where ordinary command trimming would hide them" {
    var actions: FakeAsync = .{};
    defer actions.deinit();
    var fake: FakeRemote = .{};
    var harness: UiFixture = .{};
    var ui = harness.initAsync(&fake, &actions);
    defer harness.deinit(&ui);
    for ([_][]const u8{ "\n/cd dir", "/cd dir\n", "/cd\tdir", "/cd dir\x00x", "/cd x\x1b", "/cd x\xff", "/cd x\u{85}", "/cd x\u{202e}", "/cd x\u{200b}", "/cd x\u{2066}", "/cd x\u{feff}" }) |command| {
        try typeDraft(&ui, command);
        try ui.submit();
        try std.testing.expectEqualStrings("Invalid directory path", ui.notice.text);
        ui.wipeEditor();
    }
    try std.testing.expect(actions.next == 0 and fake.manages == 0 and fake.submits == 0 and fake.enqueues == 0);
}

test "pasted cd needs a separate Enter after a complete paste" {
    var actions: FakeAsync = .{};
    defer actions.deinit();
    var fake: FakeRemote = .{ .project_dir = "/old" };
    var harness: UiFixture = .{};
    var ui = harness.initAsync(&fake, &actions);
    defer harness.deinit(&ui);
    try ui.feedInput("\x1b[20");
    try ui.feedInput("0~/cd\x1b[20");
    try std.testing.expect(ui.parser.pasted and ui.editor_pasted and !ui.commandMenuVisible());
    try ui.feedInput("1~\r"); // Terminator-read CR is never consent.
    try ui.feedInput("\x1b");
    try ui.feedInput("\r"); // Split Alt+Enter is not a separate Enter either.
    try std.testing.expectEqualStrings("/cd", ui.editor.bytes.items);
    ui.observeAdvisories();
    ui.observeAdvisories();
    try std.testing.expect(ui.persistentNotice());
    try std.testing.expect(ui.records.items.len == 0 and actions.next == 0);
    try ui.feedInput("\r");
    try std.testing.expectEqual(@as(usize, 2), ui.records.items.len);
    try expectCommandInput(&ui.records.items[0], "/cd");
    try expectNoticeRow(&ui.records.items[1], .plain, "/old");
    try std.testing.expect(!ui.persistentNotice());
    try std.testing.expect(actions.next == 0 and !ui.editor_pasted);

    try ui.feedInput("\x1b[200~/cd    ~/项目\x1b[201~");
    try ui.feedInput("\r\x1b[20"); // Refusal must not stop parsing halfway into the next paste.
    try ui.feedInput("0~  B \x1b[201~\r");
    try std.testing.expectEqualStrings("/cd    ~/项目  B ", ui.editor.bytes.items);
    try std.testing.expect(actions.next == 0 and !ui.parser.pasted);
    try std.testing.expectEqual(@as(usize, 2), ui.records.items.len);
    try ui.feedInput("\r");
    try std.testing.expectEqual(@as(usize, 3), ui.records.items.len);
    try expectCommandInput(&ui.records.items[2], "/cd");
    try std.testing.expectEqual(@as(usize, 1), actions.next);
    try std.testing.expectEqualStrings("~/项目  B ", actions.requests[0].?.action.manage.change_directory);
    try std.testing.expect(fake.submits == 0 and fake.enqueues == 0 and ui.input_history.entries.items.len == 0);
}

test "pasted cd validates unfolded raw bytes and refuses silently stripped input" {
    var fake: FakeRemote = .{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    const cases = .{
        .{ "\r\n/cd path", "\n/cd path" },
        .{ "/cd path\r\n", "/cd path\n" },
        .{ "/cd path\nmore", "/cd path\nmore" },
        .{ "/cd path\t", "/cd path\t" },
        .{ "/cd a\x03b", "/cd ab" },
        .{ "/cd a\x1b[Db", "/cd ab" },
        .{ "/cd a\x1b[200~b", "/cd ab" },
        .{ "/cd a\xffb", "/cd ab" },
        .{ "/cd a\u{202e}b", "/cd a\u{202e}b" },
    };
    inline for (cases) |case| {
        try ui.feedInput("\x1b[200~" ++ case[0] ++ "\x1b[201~\r");
        try std.testing.expectEqualStrings(case[1], ui.editor.bytes.items);
        try std.testing.expectEqual(std.mem.indexOfScalar(u8, case[1], '\n') != null, ui.editor.folds.items.len != 0);
        try ui.feedInput("\r");
        try std.testing.expectEqualStrings("Invalid directory path", ui.notice.text);
        try std.testing.expectEqualStrings(case[1], ui.editor.bytes.items);
        try std.testing.expect(fake.manages == 0 and fake.submits == 0 and fake.enqueues == 0 and ui.input_history.entries.items.len == 0);
        try ui.feedInput("\x15");
    }
}

test "deleting the last pasted byte restores the typed slash menu but partial drafts stay pasted" {
    var fake: FakeRemote = .{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    for ([_][]const u8{ "\x7f", "\x01\x1b[3~", "\x01\x04", "\x15", "\x01\x0b", "\x17" }) |erase| {
        try ui.feedInput("\x1b[200~x\x1b[201~");
        try ui.feedInput(erase);
        try std.testing.expect(!ui.editor_pasted and ui.editor.bytes.items.len == 0);
        try ui.feedInput("/");
        try std.testing.expect(ui.commandMenuVisible());
        ui.wipeEditor();
    }
    try ui.feedInput("\x1b[200~x\x1b[201~\x7f/settings"); // A terminator-read Backspace is not a manual edit.
    try std.testing.expectEqualStrings("x/settings", ui.editor.bytes.items);
    try std.testing.expect(ui.editor_pasted and !ui.commandMenuVisible() and !ui.settings_open);
    try ui.feedInput("\x15");
    try ui.feedInput("\x1b[200~/settings\x1b[201~\x1b[200~x\ny\x1b[201~");
    try ui.feedInput("\x7f"); // Remove the whole fold, not the surviving single-line paste.
    try std.testing.expectEqualStrings("/settings", ui.editor.bytes.items);
    try std.testing.expect(ui.editor_pasted and ui.commandMenuVisible());
    try std.testing.expect(!ui.settings_open and fake.manages == 0 and fake.submits == 0);
}

test "typed and pasted cd never switch on approval busy session or pending operation" {
    const Block = enum { permission, busy, owner_busy, pending_refresh, pending_stop };
    for ([_]bool{ false, true }) |pasted| for (std.meta.tags(Block)) |block| {
        var actions: FakeAsync = .{};
        defer actions.deinit();
        var fake: FakeRemote = .{};
        var harness: UiFixture = .{};
        var ui = harness.initAsync(&fake, &actions);
        defer harness.deinit(&ui);
        if (pasted) try ui.feedInput("\x1b[200~/cd private\x1b[201~") else try typeDraft(&ui, "/cd private");
        switch (block) {
            .permission => ui.permission = .{ .id = 9, .description = try ui.allocator.dupe(u8, "pending"), .clipped = false },
            .busy => ui.busy = true,
            .owner_busy => fake.snapshot.busy = true,
            .pending_refresh => try std.testing.expect(ui.beginAsync(.refresh_models, .refresh) != null),
            .pending_stop => try std.testing.expect(ui.beginAsync(.{ .confirming = false }, .release_stop) != null),
        }
        if (pasted) try ui.feedInput("\r") else try ui.submit();
        try std.testing.expectEqual(@as(usize, @intFromBool(block == .pending_refresh or block == .pending_stop)), actions.next);
        try std.testing.expect(fake.manages == 0 and fake.submits == 0 and fake.enqueues == 0 and fake.approvals == 0);
        try std.testing.expectEqualStrings("/cd private", ui.editor.bytes.items);
        if (block == .busy) {
            try ui.draw();
            try std.testing.expect(std.mem.find(u8, ui.frame, directory_idle_hint) != null);
        }
    };
}

test "async cd adopts a separate view only on its switching receipt and never transfers the old draft" {
    var actions: FakeAsync = .{};
    defer actions.deinit();
    var fake: FakeRemote = .{};
    var harness: UiFixture = .{};
    var ui = harness.initAsync(&fake, &actions);
    defer harness.deinit(&ui);
    _ = try ui.add(.assistant, "old answer");
    ui.withdrawn_draft = try ui.allocator.dupe(u8, "old withdrawn text");
    try typeDraft(&ui, "/cd ~/项目 a");
    try ui.submit();
    actions.complete(.none, error.NotDir, false);
    ui.pumpAsync();
    try std.testing.expectEqualStrings("Path is not a directory", ui.notice.text);
    try std.testing.expectEqualStrings("old answer", ui.records.items[0].body.items);
    try std.testing.expectEqualStrings("/cd ~/项目 a", ui.editor.bytes.items);
    try std.testing.expectEqual(@as(u64, 1), ui.remote_epoch);
    try ui.submit();
    ui.wipeEditor();
    try typeDraft(&ui, "old private draft");
    try ui.submit(); // A committed switch can still be awaiting its projection.
    try std.testing.expectEqual(@as(usize, 2), actions.next);
    try std.testing.expectEqualStrings("old private draft", ui.editor.bytes.items);
    try std.testing.expectEqualStrings("~/项目 a", actions.requests[1].?.action.manage.change_directory);
    fake.snapshot.control_epoch = 2; // Publication can precede ticket delivery.
    try ui.pumpRemote();
    try std.testing.expectEqualStrings("old answer", ui.records.items[0].body.items);
    actions.complete(.{ .managed = .{ .switched = true, .notice = try ui.allocator.dupe(u8, "/home/test/项目 a") } }, null, false);
    ui.pumpAsync();
    try std.testing.expectEqual(@as(u64, 2), ui.remote_epoch);
    try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
    try std.testing.expectEqual(Kind.notice, ui.records.items[0].kind);
    try std.testing.expectEqualStrings("/home/test/项目 a", ui.records.items[0].body.items);
    try std.testing.expect(ui.withdrawn_draft == null and ui.editor.bytes.items.len == 0 and ui.input_history.entries.items.len == 0);
    try std.testing.expect(actions.next == 2 and fake.manages == 0 and fake.submits == 0 and fake.enqueues == 0);
}

test "switching directories releases the welcome commands exactly once" {
    const t = std.testing;
    var actions: FakeAsync = .{};
    defer actions.deinit();
    var fake: FakeRemote = .{ .project_dir = "/old" };
    var harness: UiFixture = .{};
    var ui = harness.initAsync(&fake, &actions);
    defer harness.deinit(&ui);
    ui.natural_flow = true;
    ui.connection.welcome_on_entry = true;
    try ui.initStartup(.daemon, .{ .peer = "127.0.0.1", .project = "/old" });
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try replayToolFrame(&ui, &screen);
    try ui.feedInput("/cd\r");
    try replayToolFrame(&ui, &screen);
    const command = try rowStartingWith(&screen, "/cd");
    try t.expect(try rowStartingWith(&screen, "Project    /old") < command);
    try t.expectEqualStrings("", std.mem.trimEnd(u8, &screen.grid[command + 1], " "));
    try t.expectEqual(command + 2, try rowStartingWith(&screen, "/old"));
    try ui.feedInput("/cd /new-dir\r");
    try replayToolFrame(&ui, &screen);
    try t.expectEqual(1, screen.count("Welcome back"));
    // The editable path is still present until the remote switch succeeds.
    const dir = try rowStartingWith(&screen, "/old");
    try t.expectEqualStrings("/cd", std.mem.trim(u8, &screen.grid[dir + 2], " "));
    fake.snapshot.control_epoch += 1;
    fake.project_dir = "/new-dir";
    actions.complete(.{ .managed = .{ .switched = true, .notice = try ui.allocator.dupe(u8, "/new-dir") } }, null, false);
    ui.pumpAsync();
    try replayToolFrame(&ui, &screen);
    try replayToolFrame(&ui, &screen);
    try t.expectEqual(0, screen.count("Welcome back"));
    try t.expectEqual(2, screen.count("/cd"));
    try t.expectEqual(1, screen.count("/old"));
    try t.expectEqual(1, screen.count("/new-dir"));
    try t.expectEqual(0, ui.input_history.entries.items.len);
    try t.expectEqual(0, fake.submits);
}
