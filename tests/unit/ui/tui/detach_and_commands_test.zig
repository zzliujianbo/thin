test "busy SSH detach fits eight through thirteen chrome cells and still requires the whole frame" {
    for (8..14) |cols| {
        var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .busy = true } };
        var cancel: p.Cancellation = .{};
        var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
        defer bridge.deinit();
        var ui = remoteUi(&fake, &bridge, &cancel);
        defer ui.deinit();
        var terminal = ui.terminal.*;
        terminal.remote = true;
        ui.terminal = &terminal;
        ui.resize(.{ .columns = cols + 1, .rows = 8 });
        try ui.feedInput("\x04");
        try ui.draw();
        try std.testing.expect(std.mem.find(u8, ui.frame, "^D again") != null);
        ui.didWriteFrame(ui.frame.len - 1);
        try ui.feedInput("\x04");
        try std.testing.expect(!ui.exitAuthorized());
        ui.didWriteFrame(1);
        try ui.feedInput("\x04");
        try std.testing.expect(ui.exitAuthorized() and !cancel.isRequested());
    }
}

test "Ctrl+D on empty input leaves active or queued work alone" {
    for ([_]bool{ false, true }) |busy| {
        var cancel: p.Cancellation = .{};
        var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
        defer bridge.deinit();
        var ui = fixtureUi(&bridge, &cancel);
        defer ui.deinit();
        ui.busy = busy;
        if (!busy) _ = try ui.inbox.enqueue(ui.allocator, .follow_up, "queued fixture");
        for (0..2) |_| {
            try ui.parser.feed("\x04", .{ .context = &ui, .emit_fn = Ui.key });
            try std.testing.expect(!ui.exitAuthorized() and !cancel.isRequested() and !ui.stop_open);
        }
        try std.testing.expectEqual(busy, ui.busy);
        try std.testing.expectEqual(@as(usize, @intFromBool(!busy)), ui.inbox.snapshot().follow_up);
    }
}
test "compact slash menu requires acknowledged choice then joins a summary-only job" {
    const cfg = @import("../core/config.zig");
    var config = cfg.Config{ .provider = .{ .base_url = "http://localhost/fixture" }, .model = .{ .name = "fixture-model", .context_tokens = 32768, .protocol = .chat } };
    var cancel = p.Cancellation{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var fixture = AuthFixture{ .configured = true };
    var runtime = try r.Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &fixture, .call_fn = AuthFixture.call }, .{ .context = &fixture, .schemas = &.{}, .prepare_fn = AuthFixture.prepare, .execute_fn = AuthFixture.execute }, bridge.host(), "");
    defer runtime.deinit();
    fixture.runtime = &runtime;
    var ui = fixtureUi(&bridge, &cancel);
    ui.connection = fixture.connection();
    defer ui.deinit();
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("/compact\r", sink);
    try std.testing.expectEqualStrings("No conversation to compact yet", ui.notice.text);
    try std.testing.expect(ui.future == null and !ui.busy);
    try std.testing.expectEqual(@as(usize, 0), fixture.calls);
    const old: [8192]u8 = @splat('a');
    const a = runtime.arena.allocator();
    try runtime.history.append(a, try p.textMessage(a, .user, &old));
    try runtime.history.append(a, try p.textMessage(a, .assistant, "old answer"));
    try runtime.history.append(a, try p.textMessage(a, .user, "latest goal"));
    try runtime.history.append(a, try p.textMessage(a, .assistant, "latest answer"));
    runtime.protected_index = 2;
    const host = bridge.host();
    try host.emit_fn(host.context, .{ .context_snapshot = .{ .tokens = 1, .limit = 100 } }, &cancel);
    try ui.parser.feed("/compact\r", sink);
    try std.testing.expectEqualStrings("Wait for sync, then use /compact.", ui.notice.text);
    try std.testing.expect(ui.future == null);
    var pending = bridge.pop().?;
    pending.deinit();
    try ui.parser.feed("/compact unexpected\r", sink);
    try std.testing.expectEqualStrings("Usage: /compact (no arguments)", ui.notice.text);
    try std.testing.expect(ui.future == null);
    try std.testing.expectEqualStrings("/compact unexpected", ui.editor.bytes.items);
    try ui.parser.feed("\x15/co", sink); // Edit the retained draft into a menu query.
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "/compact") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "Summarize older messages") != null);
    try ui.parser.feed("\r", sink); // Built but not ACKed: no action.
    try std.testing.expect(ui.future == null);
    ui.frame_offset = 1;
    try ui.parser.feed("\r", sink); // Partial output still has no authority.
    try std.testing.expect(ui.future == null);
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r", sink);
    try std.testing.expect(ui.busy and ui.future != null and ui.prompt == null);
    try std.testing.expectEqual(.compact, ui.job.kind);
    try ui.complete();
    try std.testing.expect(!ui.busy and ui.future == null);
    try std.testing.expectEqual(r.Status.success, ui.last_terminal.?.status);
    try std.testing.expectEqual(@as(usize, 1), fixture.summary_calls);
    try std.testing.expectEqual(@as(usize, 0), fixture.normal_calls);
    try std.testing.expectEqual(@as(usize, 0), ui.input_history.entries.items.len);
    for (runtime.messages()) |message| for (message.blocks) |block| {
        if (block == .text) try std.testing.expect(!std.mem.eql(u8, block.text, "/compact"));
    };
    try std.testing.expectEqual(p.Role.context, runtime.messages()[0].role);
    try std.testing.expect(!ui.last_terminal.?.context_snapshot.?.known);
}
test "bang commands use local job with zero main calls and reject unsafe submissions" {
    var config = core_config.Config{ .provider = .{ .base_url = "http://localhost/unused" }, .model = .{ .name = "fixture-model", .context_tokens = 32768, .protocol = .chat } };
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var fixture = AuthFixture{ .configured = true };
    var runtime = try r.Runtime.init(std.testing.allocator, std.testing.io, &config, .{ .context = &fixture, .call_fn = AuthFixture.call }, .{ .context = &fixture, .schemas = &.{}, .prepare_fn = AuthFixture.prepare, .execute_fn = AuthFixture.execute }, bridge.host(), "");
    defer runtime.deinit();
    fixture.runtime = &runtime;
    var ui = fixtureUi(&bridge, &cancel);
    ui.connection = fixture.connection();
    defer ui.deinit();
    const sink: input.Sink = .{ .context = &ui, .emit_fn = Ui.key };
    for (0..4) |case| {
        ui.wipeEditor();
        _ = try ui.editor.insert(if (case == 0) " ! \t" else "!echo fixture");
        ui.busy = case == 1;
        ui.poisoned = case == 2;
        ui.parser.escape_len = if (case == 3) 2 else 0;
        try ui.submit();
        try std.testing.expect(ui.future == null and ui.prompt == null);
        try std.testing.expectEqual(@as(usize, 0), fixture.calls);
        ui.busy = false;
        ui.poisoned = false;
        ui.parser.escape_len = 0;
    }
    ui.wipeEditor();
    try ui.parser.feed("\x1b[200~!echo pasted\x1b[201~\r", sink);
    try std.testing.expect(ui.future == null);
    try std.testing.expectEqualStrings("!echo pasted", ui.editor.bytes.items);
    try ui.parser.feed("\r", sink);
    try std.testing.expect(ui.busy and ui.future != null and ui.job.kind == .command);
    try std.testing.expectEqualStrings("!echo pasted", ui.job.prompt);
    try ui.complete();
    try std.testing.expectEqual(@as(usize, 1), ui.input_history.entries.items.len);
    try ui.parser.feed("  !echo fixture  ", sink);
    try ui.parser.feed("\r!echo batch-tail\r", sink);
    try std.testing.expect(ui.busy and ui.future != null);
    try std.testing.expectEqual(.command, ui.job.kind);
    try std.testing.expectEqualStrings("  !echo fixture  ", ui.job.prompt);
    try std.testing.expectEqual(.executing_tool, ui.mode);
    try std.testing.expectEqualStrings("Running command", ui.notice.text);
    try std.testing.expectEqual(@as(usize, 0), ui.editor.bytes.items.len);
    try ui.complete();
    try std.testing.expect(ui.future == null and !ui.busy);
    try std.testing.expectEqual(@as(usize, 0), fixture.calls);
    try std.testing.expectEqual(@as(usize, 2), ui.input_history.entries.items.len);
    fixture.runtime = null;
    fixture.configured = false;
    try ui.parser.feed("!echo unavailable\r", sink);
    try std.testing.expect(ui.future == null);
    try std.testing.expectEqual(@as(usize, 0), fixture.calls);

    fixture.runtime = &runtime;
    fixture.configured = true;
    ui.wipeEditor();
    try testExitEmptyComposer(&ui);
    _ = try ui.editor.insert("!echo after exit");
    try ui.submit();
    try std.testing.expect(ui.future == null and ui.prompt == null);
    try std.testing.expectEqual(@as(usize, 0), fixture.calls);
}
test "pasted session commands dispatch the exact operation once only on a new standalone CR" {
    const cases = [_]struct { command: []const u8, manage: ?std.meta.Tag(session_client.Manage) = null, task: ?session_client.TaskKind = null }{
        .{ .command = "/new", .manage = .new_session },
        .{ .command = "/resume", .manage = .saved_sessions },
        .{ .command = "/review", .task = .review },
        .{ .command = "/compact", .task = .compact },
        .{ .command = "/retry", .task = .retry },
    };
    for (cases) |case| {
        var fake: FakeRemote = .{};
        var harness: UiFixture = .{};
        var ui = harness.init(&fake);
        defer harness.deinit(&ui);
        try ui.feedInput("\x1b[200~");
        try ui.feedInput(case.command);
        try ui.feedInput("\x1b[201~\r");
        try ui.feedInput("\x1b\r"); // Alt-Enter is a separate read, but is not a standalone CR.
        try std.testing.expectEqualStrings(case.command, ui.editor.bytes.items);
        try std.testing.expect(fake.manages + fake.submits + fake.enqueues == 0 and ui.records.items.len == 0);
        try ui.feedInput("\r");
        try std.testing.expectEqual(@as(usize, 1), fake.manages + fake.submits);
        try std.testing.expectEqual(@as(usize, 0), fake.enqueues);
        try std.testing.expectEqual(case.manage, fake.last_manage);
        if (case.task) |kind| {
            try std.testing.expectEqual(@as(usize, 1), fake.submits);
            try std.testing.expectEqual(kind, fake.last_submit_kind);
            try std.testing.expectEqualStrings(if (kind == .review) review_prompt[0..fake.text.len] else "", fake.text[0..fake.text_len]);
        }
    }
}

test "pasted login opens private input only on a separate Enter" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    try ui.feedInput("\x1b[200~/login\x1b[201~\r");
    try std.testing.expect(!ui.secret_mode and ui.records.items.len == 0);
    try std.testing.expectEqualStrings("/login", ui.editor.bytes.items);
    try ui.feedInput("\r");
    try std.testing.expect(ui.secret_mode and ui.editor.bytes.items.len == 0);
    try std.testing.expect(ui.records.items.len == 1 and ui.input_history.entries.items.len == 0);
    try expectCommandInput(&ui.records.items[0], "/login");
}

test "pasted compact retains the busy or poisoned draft and checks configuration on fresh Enter" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    for ([_]bool{ true, false }) |busy| {
        ui.busy = busy;
        ui.poisoned = !busy;
        try ui.feedInput("\x1b[200~/compact\x1b[201~\r");
        try ui.feedInput("\r");
        try std.testing.expect(ui.future == null);
        try std.testing.expectEqualStrings(if (busy) "Only ordinary conversation text can be queued" else "Compaction requires an idle session", ui.notice.text);
        try std.testing.expectEqualStrings("/compact", ui.editor.bytes.items);
        if (busy) {
            ui.withdrawn_draft = try ui.allocator.dupe(u8, "parked follow-up");
            try ui.feedInput("\x1b");
            try ui.parser.expireEscape(.{ .context = &ui, .emit_fn = Ui.key });
            try std.testing.expectEqualStrings("/compact", ui.editor.bytes.items);
            try std.testing.expectEqualStrings("parked follow-up", ui.withdrawn_draft.?);
        }
        ui.wipeEditor();
        ui.busy = false;
        ui.poisoned = false;
    }
    try ui.feedInput("\x1b[200~/compact\x1b[201~");
    try ui.feedInput("\r");
    try std.testing.expectEqualStrings("Use /login to sign in to the selected provider.", ui.notice.text);
}
fn expectCommandInput(record: *const Record, caption: []const u8) !void {
    try std.testing.expectEqual(Kind.command_input, record.kind);
    try std.testing.expectEqualStrings(caption, record.body.items);
}

fn expectNoticeRow(record: *const Record, level: NoticeLevel, caption: []const u8) !void {
    try std.testing.expectEqual(Kind.notice, record.kind);
    try std.testing.expectEqual(level, record.notice_level);
    try std.testing.expectEqualStrings(caption, record.body.items);
}

test "unconfigured text and slash commands never create jobs or expose arguments" {
    try text.initLocale();
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("hello\r", sink);
    try std.testing.expectEqualStrings("Use /login to sign in to the selected provider.", ui.notice.text);
    try ui.parser.feed("/model first second\r", sink);
    try std.testing.expectEqualStrings("Usage: /model [exact-id | --refresh]", ui.notice.text);
    try ui.parser.feed("/login sk-accidental-secret", sink);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "sk-accidental-secret") == null);
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r", sink);
    for (ui.editor.bytes.allocatedSlice()) |b| try std.testing.expectEqual(@as(u8, 0), b);
    try std.testing.expectEqualStrings("Use /login without arguments", ui.notice.text);
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 2), ui.records.items.len);
    try expectNoticeRow(&ui.records.items[0], .failure, "Use /login to sign in to the selected provider.");
    try expectNoticeRow(&ui.records.items[1], .warning, "Usage: /model [exact-id | --refresh]");
    try ui.parser.feed("/unknown\r", sink);
    ui.observeAdvisories();
    ui.observeAdvisories();
    try std.testing.expect(ui.future == null and !ui.busy and ui.prompt == null);
    try std.testing.expectEqual(@as(usize, 3), ui.records.items.len);
    try expectNoticeRow(&ui.records.items[2], .warning, "Unknown command; use / to list commands");
    try std.testing.expectEqual(@as(usize, 0), ui.input_history.entries.items.len);
    try ui.parser.feed("/login\rdiscard-command-batch-tail", sink);
    try std.testing.expect(ui.secret_mode and ui.secret.len == 0);
    try std.testing.expectEqual(@as(usize, 0), ui.editor.bytes.items.len);
}
test "slash then space keeps the draft visible after the command menu closes" {
    try text.initLocale();
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("/", sink);
    try ui.draw();
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    for ([_][]const u8{ " ", " ", "　" }) |space| {
        try ui.parser.feed(space, sink);
        try ui.draw();
        try screen.replay(ui.frame);
        try std.testing.expect(!ui.commandMenuVisible());
        try std.testing.expect(std.mem.find(u8, ui.frame, "arguments hidden") == null);
        try std.testing.expectEqual(@as(usize, 0), screen.count("arguments hidden"));
        testAcknowledgeFullFrame(&ui);
    }
    try std.testing.expectEqualStrings("/  " ++ "　", ui.editor.bytes.items);
    // A visible character after the same whitespace is a real argument again.
    try ui.parser.feed("fakecredential", sink);
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expect(screen.visible("command arguments hidden"));
    try std.testing.expect(std.mem.find(u8, ui.frame, "fakecredential") == null);
    testAcknowledgeFullFrame(&ui);
}

test "slash composer frames keep model prefixes and hide credentials with command specific hints" {
    try text.initLocale();
    const cases = [_]struct { raw: []const u8, shown: []const u8, hidden: ?[]const u8 = null }{
        .{ .raw = "/model", .shown = "/model" },
        .{ .raw = "/model ", .shown = "/model " },
        .{ .raw = "/model\t", .shown = "/model    " },
        .{ .raw = "/model \t  ", .shown = "/model       " },
        .{ .raw = "/model provider/model-pre", .shown = "/model provider/model-pre" },
        .{ .raw = "/model first\nsecond", .shown = "/model [arguments hidden; use one model ID]", .hidden = "first" },
        .{ .raw = "/login fakecredential", .shown = "/login [arguments hidden; no key argument]", .hidden = "fakecredential" },
        .{ .raw = "/compact fakecredential", .shown = "/compact [arguments hidden; no arguments]", .hidden = "fakecredential" },
        .{ .raw = "/unknown fakecredential", .shown = "/ [command arguments hidden]", .hidden = "fakecredential" },
    };
    for (cases) |case| {
        var fixture = SelectionFixture{};
        defer fixture.deinit();
        var harness: UiFixture = .{};
        var ui = harness.initConnected(fixture.connection());
        defer harness.deinit(&ui);
        ui.connection.configure_provider_fn = SelectionFixture.configureProvider;
        // Insert literal bytes: a physical Tab is a completion key, not an argument.
        _ = try ui.editor.insert(case.raw);
        try ui.draw();
        var screen: @import("../tests/regular_screen.zig").Screen = .{};
        try screen.replay(ui.frame);
        try std.testing.expect(std.mem.find(u8, &screen.grid[screen.row], case.shown) != null);
        if (case.hidden) |hidden| {
            try std.testing.expect(std.mem.find(u8, ui.frame, hidden) == null);
            try std.testing.expectEqual(@as(usize, 0), screen.count(hidden));
        }
        if (!std.mem.startsWith(u8, case.raw, "/login")) {
            try std.testing.expect(std.mem.find(u8, &screen.grid[screen.row], "/login") == null);
        }
        try std.testing.expectEqualStrings(case.raw, ui.editor.bytes.items);
        testAcknowledgeFullFrame(&ui);
        const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
        try ui.parser.feed("\r", sink);
        try std.testing.expect(!ui.secret_mode and !ui.provider_open);
        try std.testing.expectEqual(@as(usize, 0), fixture.provider_saves);
    }
}
test "Unicode indented slash drafts never reach ordinary submission queue or history" {
    const private = "opaque-example-437";
    const ordinary = "\u{3000}正文 mentions /login\u{a0}  ";
    for ([_]bool{ false, true }) |busy| {
        var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .busy = busy, .control_epoch = 2 } };
        var harness: UiFixture = .{};
        var ui = harness.init(&fake);
        defer harness.deinit(&ui);
        ui.remote_kind = .prompt;
        var screen: @import("../tests/regular_screen.zig").Screen = .{};
        for ([_][]const u8{ "\u{3000}/login " ++ private, " \u{a0}/login\u{202f}" ++ private, "\u{85}/login " ++ private, "\u{2028}/model " ++ private, "\u{2029}/something " ++ private }) |raw| {
            for ([_][]const u8{ "\r", "\x1b\r" }) |enter| {
                try ui.feedInput(raw);
                try ui.draw();
                try screen.replay(ui.frame);
                try std.testing.expect(screen.visible("arguments hidden"));
                try std.testing.expect(std.mem.find(u8, ui.frame, private) == null and !screen.visible(private));
                testAcknowledgeFullFrame(&ui);
                try ui.feedInput(enter);
                try std.testing.expect(fake.submits == 0 and fake.enqueues == 0 and fake.manages == 0);
                try std.testing.expect(ui.input_history.entries.items.len == 0 and ui.deferred_submit == null and !ui.secret_mode);
                for (ui.records.items) |record| try std.testing.expect(std.mem.find(u8, record.body.items, private) == null);
                ui.wipeEditor();
            }
        }
        // Whitespace is not normalized for ordinary text on either route.
        try ui.feedInput(ordinary);
        try ui.feedInput("\r");
        try std.testing.expectEqual(@as(usize, @intFromBool(!busy)), fake.submits);
        try std.testing.expectEqual(@as(usize, @intFromBool(busy)), fake.enqueues);
        try std.testing.expectEqualStrings(ordinary, fake.text[0..fake.text_len]);
    }
}

test "command shaped saved inputs are not restored into input history" {
    const private = "\u{a0}/login opaque-example-437";
    const ordinary = "\u{3000}ordinary  ";
    var fake: FakeRemote = .{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.seedRemoteInputHistory(&.{ .input_history = &.{ private, ordinary } });
    try std.testing.expectEqual(@as(usize, 1), ui.input_history.entries.items.len);
    try std.testing.expectEqualStrings(ordinary, ui.input_history.entries.items[0]);
}

test "clipped command suggestion grants no Tab while ordinary suggestions still clip" {
    const suffix = " this proposal is deliberately longer than the available terminal columns";
    for ([_][]const u8{ "!printf", "/cd", "continue" }) |prefix| {
        var buf: [128]u8 = undefined;
        const proposal = try std.fmt.bufPrint(&buf, "{s}{s}", .{ prefix, suffix });
        var fake: FakeRemote = .{ .suggestion = .{ .generation = 1, .status = .ready, .text = .from(proposal) } };
        var harness: UiFixture = .{};
        var ui = harness.init(&fake);
        defer harness.deinit(&ui);
        ui.size.columns = 48;
        try ui.draw();
        const ordinary = std.mem.eql(u8, prefix, "continue");
        try std.testing.expectEqual(ordinary, ui.frame_suggestion != null);
        testAcknowledgeFullFrame(&ui);
        try ui.feedInput("\t");
        try std.testing.expectEqualStrings(if (ordinary) proposal else "    ", ui.editor.bytes.items);
    }
}

test "command suggestion Tab preserves editing data but not a split action shortcut" {
    var fake: FakeRemote = .{ .suggestion = .{ .generation = 1, .status = .ready, .text = .from("!printf") } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\t examplex\x7f\r\x1b");
    try ui.feedInput("\r"); // Alt-Enter began in the adoption read.
    try std.testing.expectEqualStrings("!printf example", ui.editor.bytes.items);
    try std.testing.expectEqual(@as(usize, 0), fake.submits);
    try ui.feedInput("\r");
    try std.testing.expectEqual(@as(usize, 1), fake.submits);
    try std.testing.expectEqualStrings("!printf example", fake.text[0..fake.text_len]);
}

test "suggestion placeholder accepts slash and bang drafts without running the Tab read's Enter" {
    for ([_][]const u8{ "/usage", "!echo next" }) |proposal| {
        var fake: FakeRemote = .{ .suggestion = .{ .generation = 1, .status = .ready, .text = .from(proposal) } };
        var harness: UiFixture = .{};
        var ui = harness.init(&fake);
        defer harness.deinit(&ui);
        try ui.draw();
        try std.testing.expect(ui.frame_suggestion != null and std.mem.find(u8, ui.frame, proposal) != null);
        testAcknowledgeFullFrame(&ui);
        try ui.feedInput("\t\r");
        try std.testing.expectEqualStrings(proposal, ui.editor.bytes.items);
        try std.testing.expect(ui.jobs == null and fake.submits + fake.enqueues + fake.manages == 0);
        try std.testing.expect(ui.records.items.len == 0 and ui.input_history.entries.items.len == 0);
        try ui.feedInput("\r");
        if (proposal[0] == '/') {
            try std.testing.expect(ui.jobs != null and ui.jobs.?.kind == .usage and fake.submits == 0);
        } else {
            try std.testing.expectEqual(@as(usize, 1), fake.submits);
            try std.testing.expectEqual(session_client.TaskKind.command, fake.last_submit_kind);
            try std.testing.expectEqualStrings(proposal, fake.text[0..fake.text_len]);
        }
    }
}

test "slash composer masks unknown and rejected arguments without submitting" {
    try text.initLocale();
    const masked = "/ [command arguments hidden]";
    const cases = [_]struct { raw: []const u8, shown: []const u8, hidden: []const []const u8 = &.{} }{
        .{ .raw = "/login　fakecredential", .shown = "/login [arguments hidden; no key argument]", .hidden = &.{"fakecredential"} },
        .{ .raw = "/model\nfakecredential", .shown = "/model [arguments hidden; use one model ID]", .hidden = &.{"fakecredential"} },
        .{ .raw = "/　fakecredential", .shown = masked, .hidden = &.{"fakecredential"} },
        .{ .raw = "/ \u{301}", .shown = masked, .hidden = &.{"\u{301}"} },
        .{ .raw = "/attach --takeover 0123456789abcdef0123456789abcdef", .shown = masked, .hidden = &.{ "--takeover", "0123456789abcdef" } },
        .{ .raw = "/close 0123456789abcdef0123456789abcdef --force", .shown = masked, .hidden = &.{ "--force", "0123456789abcdef" } },
        .{ .raw = "/detach   ", .shown = "/detach   " },
        .{ .raw = "/new  ", .shown = "/new  " },
        .{ .raw = "/cd ~/one two", .shown = "/cd ~/one two" },
        .{ .raw = "/cd invalid\nargument", .shown = masked, .hidden = &.{"invalid"} },
        .{ .raw = "/resume\t", .shown = "/resume    " },
        .{ .raw = "/new hello world", .shown = masked, .hidden = &.{ "hello", "world" } },
        .{ .raw = "/new /help me", .shown = masked, .hidden = &.{"/help"} },
        .{ .raw = "/resume 0123", .shown = masked, .hidden = &.{"0123"} },
        .{ .raw = "/new first\nsecond", .shown = masked, .hidden = &.{ "first", "second" } },
        .{ .raw = "/resume first\nsecond", .shown = masked, .hidden = &.{ "first", "second" } },
        .{ .raw = "/login ", .shown = "/login " },
        .{ .raw = "/compact\t", .shown = "/compact    " },
        .{ .raw = "/model one two", .shown = "/model one two" },
        .{ .raw = "/login openai-codex", .shown = "/login [arguments hidden; no key argument]", .hidden = &.{"openai-codex"} },
        .{ .raw = "/login openai-codex\nsecond", .shown = "/login [arguments hidden; no key argument]", .hidden = &.{ "openai-codex", "second" } },
        .{ .raw = "/unknown fakecredential", .shown = masked, .hidden = &.{"fakecredential"} },
    };
    for (cases) |case| {
        var fixture = SelectionFixture{};
        defer fixture.deinit();
        var harness: UiFixture = .{};
        var ui = harness.initConnected(fixture.connection());
        defer harness.deinit(&ui);
        ui.connection.configure_provider_fn = SelectionFixture.configureProvider;
        _ = try ui.editor.insert(case.raw);
        try ui.draw();
        var screen: @import("../tests/regular_screen.zig").Screen = .{};
        try screen.replay(ui.frame);
        try std.testing.expect(std.mem.find(u8, &screen.grid[screen.row], case.shown) != null);
        for (case.hidden) |hidden| {
            try std.testing.expect(std.mem.find(u8, ui.frame, hidden) == null);
            try std.testing.expectEqual(@as(usize, 0), screen.count(hidden));
        }
        // Drawing only: no command may run from a composer frame.
        try std.testing.expectEqualStrings(case.raw, ui.editor.bytes.items);
        try std.testing.expect(!ui.secret_mode and !ui.provider_open and ui.future == null and !ui.busy);
        try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);
        try std.testing.expectEqual(@as(usize, 0), fixture.provider_saves);
        discardFixtureFrame(&ui);
    }
}
test "settings proxy submenu toggles one acknowledged row and keeps parent draft" {
    try text.initLocale();
    const models = [_]core_config.Model{
        .{ .name = "fixture/one", .context_tokens = 32768 },
        // Unknown capacity remains selectable.
        .{ .name = "fixture/two", .protocol = .chat, .context_tokens = 0 },
        .{ .name = "unlogged/three", .context_tokens = 32768 },
    };
    var fixture: SelectionFixture = .{ .profiles_override = &models, .proxy_configured = true, .proxy_address = "10.0.0.1", .proxy_port = 8080 };
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    ui.openSettingsMenu();
    ui.settings_menu.selected = 4;
    // Settings-root draft: the child must never destroy it.
    _ = try ui.editor.insert("draft");
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "Proxy") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "Proxy models") == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "10.0.0.1:8080") != null);
    testAcknowledgeFullFrame(&ui);
    // Root Enter opens the second level; Address stays selected by default.
    try ui.parser.feed("\r", input.Sink{ .context = &ui, .emit_fn = Ui.key });
    try std.testing.expect(ui.proxy_sub_open and !ui.proxy_open and !ui.proxy_address_open);
    try std.testing.expect(ui.settings_model_picker == .none);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "> Address") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "10.0.0.1:8080") != null);
    testAcknowledgeFullFrame(&ui);
    // Down reaches Models, which opens the existing acknowledged picker.
    try ui.parser.feed("\x1b[B", input.Sink{ .context = &ui, .emit_fn = Ui.key });
    try ui.draw();
    try std.testing.expectEqual(@as(usize, 1), ui.settings_menu.selected);
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r", input.Sink{ .context = &ui, .emit_fn = Ui.key });
    try std.testing.expect(ui.proxy_open and ui.proxy_sub_open and !ui.proxy_address_open);
    try std.testing.expect(ui.settings_model_picker == .none);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "[ ] fixture/one") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "unlogged/three") == null);
    testAcknowledgeFullFrame(&ui);
    // Changing only the endpoint after display invalidates the toggle. Restoring
    // it cannot resurrect the consumed ACK; only a newly painted frame can.
    fixture.proxy_port = 8081;
    try ui.settingsKey(.enter);
    try std.testing.expectEqual(@as(usize, 0), fixture.proxy_saves);
    fixture.proxy_port = 8080;
    try ui.settingsKey(.enter);
    try std.testing.expectEqual(@as(usize, 0), fixture.proxy_saves);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    // One ACKed Enter saves exactly one model; the same batch cannot flip twice.
    try ui.settingsKey(.enter);
    try std.testing.expectEqual(@as(usize, 1), fixture.proxy_saves);
    try std.testing.expectEqualStrings("fixture/one", fixture.proxy_last.?);
    try std.testing.expect(fixture.proxy_last_enabled);
    try std.testing.expect(publishedNotice(&ui, "Saved proxy models"));
    try std.testing.expect(publishedNotice(&ui, "new session"));
    try ui.settingsKey(.enter);
    try std.testing.expectEqual(@as(usize, 1), fixture.proxy_saves);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "[x] fixture/one") != null);
    testAcknowledgeFullFrame(&ui);
    // A second model can be toggled without leaving the submenu.
    try ui.parser.feed("\x1b[B", input.Sink{ .context = &ui, .emit_fn = Ui.key });
    try ui.draw();
    try std.testing.expectEqual(@as(usize, 1), ui.settings_menu.selected);
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.enter);
    try std.testing.expectEqual(@as(usize, 2), fixture.proxy_saves);
    try std.testing.expectEqualStrings("fixture/two", fixture.proxy_last.?);
    try std.testing.expectEqual(@as(usize, 2), fixture.proxy_len);
    // Owner save failure keeps the checkbox and the query, and still consumes ACK.
    fixture.proxy_fail = true;
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.enter);
    try std.testing.expectEqual(@as(usize, 3), fixture.proxy_saves);
    try std.testing.expectEqual(@as(usize, 2), fixture.proxy_len);
    try std.testing.expectEqualStrings("Save settings (~/.thin/config.json): TestSelectionFailure", ui.notice.text);
    try std.testing.expect(ui.proxy_open);
    try ui.settingsKey(.enter);
    try std.testing.expectEqual(@as(usize, 3), fixture.proxy_saves);
    fixture.proxy_fail = false;
    // Search keeps the exact case and inner slashes of the saved name.
    try ui.feedInput("\x1b[200~TWO\x1b[201~\x03ignored\r");
    try std.testing.expectEqualStrings("TWO", ui.editor.bytes.items);
    try std.testing.expectEqual(@as(usize, 3), fixture.proxy_saves);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\r");
    try std.testing.expectEqual(@as(usize, 4), fixture.proxy_saves);
    try std.testing.expectEqualStrings("fixture/two", fixture.proxy_last.?);
    try std.testing.expect(!fixture.proxy_last_enabled);
    // Esc from the picker lands on the Models row and restores the parent draft.
    try ui.settingsKey(.escape);
    try std.testing.expect(!ui.proxy_open and ui.proxy_sub_open and ui.settings_open);
    try std.testing.expectEqual(@as(usize, 1), ui.settings_menu.selected);
    try std.testing.expectEqualStrings("draft", ui.editor.bytes.items);
    // Esc from the second level returns to the root Proxy row, draft intact.
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.escape);
    try std.testing.expect(!ui.proxy_sub_open and !ui.proxy_address_open and ui.settings_open);
    try std.testing.expectEqual(@as(usize, 4), ui.settings_menu.selected);
    try std.testing.expectEqualStrings("draft", ui.editor.bytes.items);
}
