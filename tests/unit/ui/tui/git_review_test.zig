test "jobs panel does not animate a hidden foreground indicator" {
    var fake = FakeRemote{};
    fake.snapshot.busy = true;
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.size.rows = 10;
    try drawJobsFixture(&ui);
    ui.clock_ms = 40;
    ui.dirty = false;
    ui.animate();
    try std.testing.expect(!ui.dirty);
    try ui.applyEvent(.{ .tool_started = .{ .id = 9, .name = "timed-tool" } }, false, true);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "timed-tool") == null);
    testAcknowledgeFullFrame(&ui);
    ui.clock_ms = 80;
    ui.dirty = false;
    ui.animate();
    try std.testing.expect(!ui.dirty and ui.fastInterval() == null);
    ui.resize(.{ .rows = 24, .columns = 80 });
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "timed-tool") != null);
    testAcknowledgeFullFrame(&ui);
    ui.clock_ms = 120;
    ui.dirty = false;
    ui.animate();
    try std.testing.expect(ui.dirty and ui.fastInterval() != null);
}

test "resume root Tab completion completes the remote command" {
    var fake: FakeRemote = .{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("/res", sink);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\t", sink);
    try std.testing.expectEqualStrings("/resume", ui.editor.bytes.items);
}
test "new starts a fresh session and resets the previous view" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .busy = true, .control_epoch = 6 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    _ = try ui.add(.notice, "old session row");
    fake.manage_switched = true;
    try typeDraft(&ui, "/new");
    try ui.submit();
    try std.testing.expectEqual(@as(usize, 1), fake.manages);
    try std.testing.expectEqual(@as(?std.meta.Tag(session_client.Manage), .new_session), fake.last_manage);
    try std.testing.expectEqual(@as(usize, 0), fake.enqueues);
    try std.testing.expectEqual(@as(usize, 0), fake.submits);
    try std.testing.expectEqual(@as(usize, 0), ui.editor.bytes.items.len);
    try std.testing.expectEqual(@as(u64, 7), ui.remote_epoch);
    try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);
    try std.testing.expect(ui.busy);
}
test "review slash command submits its instruction once but displays only the accepted command" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .control_epoch = 6 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    for ([_][]const u8{ "/review extra", "/review\nextra" }, 0..) |invalid, i| {
        try typeDraft(&ui, invalid);
        try ui.submit();
        ui.observeAdvisories();
        try std.testing.expectEqual(i + 1, ui.records.items.len);
        try expectNoticeRow(&ui.records.items[i], .warning, if (i == 0) "Usage: /review or /review git" else "Session commands are single-line");
        if (i == 1) try std.testing.expectEqualStrings(invalid, ui.editor.bytes.items);
        try ui.feedInput("\x15");
    }
    try ui.feedInput("\x1b[200~/review git\x1b[201~\r");
    try std.testing.expectEqualStrings("/review git", ui.editor.bytes.items);
    try std.testing.expect(ui.resume_picker == null and fake.submits == 0);
    try ui.feedInput("\r"); // The fixture has no project: reach the git handler, not a paste refusal.
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 3), ui.records.items.len);
    try expectNoticeRow(&ui.records.items[2], .warning, "Current project unavailable");
    try std.testing.expect(ui.resume_picker == null and fake.submits == 0);
    try ui.feedInput("\x15\x1b[200~/rev\x1b[201~\r");
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "Review changes") != null);
    try ui.feedInput("\r");
    try std.testing.expectEqual(@as(usize, 0), fake.submits);
    try std.testing.expectEqual(@as(usize, 3), ui.records.items.len);
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\r");
    try std.testing.expectEqual(@as(usize, 1), fake.submits);
    try std.testing.expectEqual(session_client.TaskKind.review, fake.last_submit_kind);
    try std.testing.expectEqual(@as(usize, 4), ui.records.items.len);
    try expectCommandInput(&ui.records.items[3], "/review");
    try std.testing.expectEqual(@as(usize, 0), ui.input_history.entries.items.len);
    try std.testing.expectEqualStrings(review_prompt[0..fake.text_len], fake.text[0..fake.text_len]);
}
test "ordinary user text identical to a generated review instruction remains visible and recallable" {
    var fake: FakeRemote = .{};
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    try typeDraft(&ui, review_prompt);
    try ui.submit();
    try std.testing.expectEqual(session_client.TaskKind.prompt, fake.last_submit_kind);
    try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
    try std.testing.expectEqual(Kind.user, ui.records.items[0].kind);
    try std.testing.expectEqualStrings(review_prompt, ui.records.items[0].body.items);
    try std.testing.expectEqualStrings(review_prompt, ui.input_history.entries.items[0]);
}
test "git review uses first parent or empty tree and never quotes commit subjects" {
    const a = std.testing.allocator;
    const id = "fefefefefefefefefefefefefefefefefefefefe";
    const parent = "acacacacacacacacacacacacacacacacacacacac";
    for ([_]?[]const u8{ null, parent }) |base| {
        const prompt = try gitReviewPrompt(a, .{ .id = id, .parent = base, .date = "2026-01-03", .subject = "untrusted-subject" });
        defer a.free(prompt);
        try std.testing.expect(std.mem.find(u8, prompt, id) != null);
        try std.testing.expect(std.mem.find(u8, prompt, base orelse "空树") != null);
        try std.testing.expect(std.mem.find(u8, prompt, "untrusted-subject") == null);
    }
    try std.testing.expect(!sensitiveArguments("/review", " gi"));
    try std.testing.expect(!sensitiveArguments("/review", " git"));
    try std.testing.expect(sensitiveArguments("/review", " private-text"));
}
// The history reader is not involved in these picker/receipt tests. Expose a
// mutable active project separately from the fake transport's session identity.
const GitPickerFixture = struct {
    const commits = [_]@import("git_review.zig").Commit{
        .{ .id = "1111111111111111111111111111111111111111", .parent = null, .date = "2026-01-01", .subject = "first" },
        .{ .id = "2222222222222222222222222222222222222222", .parent = "1111111111111111111111111111111111111111", .date = "2026-01-02", .subject = "selected" },
    };

    fn current(ctx: *anyopaque) Connection.State {
        var state = FakeRemote.current(ctx);
        state.project_dir = FakeRemote.from(ctx).snapshot.launcher_dir;
        return state;
    }

    fn mount(ui: *Ui) !void {
        ui.connection.current_fn = current;
        const state = ui.connection.current();
        ui.resume_serial += 1;
        ui.resume_picker = .{ .git = .{ .arena = .init(ui.allocator), .project = state.project_dir.?, .commits = &commits }, .selected = 1, .epoch = state.control_epoch, .session_id = state.session_id, .launcher = null, .generation = ui.resume_serial };
        try ui.draw();
        testAcknowledgeFullFrame(ui);
        try std.testing.expectEqual(if (ui.hasAsync(.submit)) @as(?u64, null) else ui.resume_serial, ui.displayed_resume_generation);
    }
};

test "git review sync refusal retains selected row for retry and acceptance leaves the next draft alone" {
    var fake = FakeRemote{ .submit_failure = error.Rejected };
    fake.snapshot.launcher_dir = "/project";
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    try typeDraft(&ui, "next draft"); // The editor restored by flushDeferredSubmit, not the review request.
    ui.editor.cursor = 2;
    try GitPickerFixture.mount(&ui);
    ui.resumeKey(.enter);
    try std.testing.expectEqual(@as(usize, 1), fake.submits);
    try std.testing.expectEqual(@as(usize, 1), ui.resume_picker.?.selected);
    try std.testing.expectEqual(@as(usize, 0), ui.input_history.entries.items.len);
    fake.submit_failure = null;
    ui.resumeKey(.enter); // No ACK of the retryable selection yet.
    try std.testing.expectEqual(@as(usize, 1), fake.submits);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    ui.resumeKey(.enter);
    try std.testing.expect(ui.resume_picker == null and ui.busy);
    try std.testing.expectEqual(@as(usize, 2), fake.submits);
    try std.testing.expectEqualStrings("next draft", ui.editor.bytes.items);
    try std.testing.expectEqual(@as(usize, 2), ui.editor.cursor);
    try std.testing.expectEqual(@as(usize, 0), ui.input_history.entries.items.len);
    try std.testing.expectEqual(session_client.TaskKind.review, fake.last_submit_kind);
}

test "git review async refusal unlocks the same selection and success consumes only its ticket" {
    var fake = FakeRemote{};
    fake.snapshot = .{ .available = true, .launcher_dir = "/project" }; // Launcher before first accepted request.
    var actions: FakeAsync = .{};
    defer actions.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initAsync(&fake, &actions);
    defer harness.deinit(&ui);
    try typeDraft(&ui, "unsent");
    try GitPickerFixture.mount(&ui);
    ui.resumeKey(.enter);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    ui.resumeKey(.down);
    ui.resumeKey(.escape);
    ui.resumeKey(.enter);
    try std.testing.expectEqual(@as(usize, 1), actions.next);
    try std.testing.expectEqual(@as(usize, 1), ui.resume_picker.?.selected);
    const prompt = try gitReviewPrompt(std.testing.allocator, GitPickerFixture.commits[1]);
    defer std.testing.allocator.free(prompt);
    try std.testing.expectEqualStrings(prompt, actions.requests[0].?.action.submit.text);
    actions.complete(.none, error.Rejected, false);
    ui.pumpAsync();
    try std.testing.expectEqualStrings("unsent", ui.editor.bytes.items);
    try std.testing.expectEqual(@as(usize, 1), ui.resume_picker.?.selected);
    try std.testing.expectEqual(@as(usize, 0), ui.input_history.entries.items.len);
    ui.resumeKey(.enter);
    try std.testing.expectEqual(@as(usize, 1), actions.next);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    ui.resumeKey(.enter);
    try std.testing.expectEqualStrings(prompt, actions.requests[1].?.action.submit.text);
    try std.testing.expectEqual(session_client.TaskKind.review, actions.requests[1].?.action.submit.kind);
    fake.snapshot.attached = true;
    fake.snapshot.control_epoch = 1;
    fake.snapshot.session_id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".*;
    ui.resumeKey(.escape); // Worker creation is visible before the receipt.
    try std.testing.expect(ui.resume_picker != null);
    actions.complete(.none, null, false);
    ui.pumpAsync();
    try std.testing.expect(ui.resume_picker == null and ui.busy and !ui.hasAsync(.submit));
    try std.testing.expectEqual(@as(usize, 0), ui.input_history.entries.items.len);
    try std.testing.expectEqualStrings("unsent", ui.editor.bytes.items);
}

test "git review stale or unconfirmed receipt cannot adopt history or close a replacement picker" {
    for (0..7) |change| {
        var fake = FakeRemote{};
        fake.snapshot.launcher_dir = "/one";
        fake.snapshot.session_id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".*;
        var actions: FakeAsync = .{};
        defer actions.deinit();
        var harness: UiFixture = .{};
        var ui = harness.initAsync(&fake, &actions);
        defer harness.deinit(&ui);
        try typeDraft(&ui, "draft");
        try GitPickerFixture.mount(&ui);
        ui.resumeKey(.enter);
        switch (change) {
            0 => fake.snapshot.launcher_dir = "/two",
            1 => fake.snapshot.session_id = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb".*,
            2 => fake.snapshot.control_epoch += 1,
            3, 5, 6 => {}, // Obsolete ticket, revoked control, or accepted but unpublished.
            4 => {
                ui.closeResumePicker();
                try GitPickerFixture.mount(&ui);
            },
            else => unreachable,
        }
        actions.complete(.none, switch (change) {
            5 => error.StaleControl,
            6 => error.PublicationUnavailable,
            else => null,
        }, change == 3);
        ui.pumpAsync();
        try std.testing.expectEqual(change == 4, ui.resume_picker != null);
        try std.testing.expect(!ui.busy and !ui.hasAsync(.submit));
        try std.testing.expectEqual(@as(usize, 0), ui.input_history.entries.items.len);
        try std.testing.expectEqualStrings("draft", ui.editor.bytes.items);
    }
}

test "git review unavailable cwd and path allocation failure leave the command editable" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    try typeDraft(&ui, "/review git");
    ui.io = .failing;
    try ui.submit();
    try std.testing.expectEqualStrings("Current project unavailable", ui.notice.text);
    ui.io = std.testing.io;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    ui.allocator = failing.allocator();
    defer ui.allocator = std.testing.allocator;
    try ui.submit();
    try std.testing.expectEqualStrings("Out of memory", ui.notice.text);
    try std.testing.expect(ui.resume_picker == null and !ui.busy);
    try std.testing.expectEqualStrings("/review git", ui.editor.bytes.items);
}
test "bare new switches sessions before a separately submitted prompt" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .control_epoch = 6 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    fake.manage_switched = true;
    try typeDraft(&ui, "/new");
    try ui.submit();
    try std.testing.expectEqual(@as(usize, 1), fake.manages);
    try std.testing.expectEqual(@as(?std.meta.Tag(session_client.Manage), .new_session), fake.last_manage);
    try std.testing.expectEqual(@as(usize, 0), fake.submits);
    try std.testing.expectEqual(@as(usize, 0), ui.input_history.entries.items.len);
    try typeDraft(&ui, "hello world");
    try ui.submit();
    try std.testing.expectEqual(@as(usize, 1), fake.submits);
    try std.testing.expectEqual(@as(u64, 7), fake.last_submit_epoch);
    try std.testing.expectEqual(session_client.TaskKind.prompt, fake.last_submit_kind);
    try std.testing.expectEqualStrings("hello world", fake.text[0..fake.text_len]);
    try std.testing.expectEqual(@as(usize, 0), fake.enqueues);
    try std.testing.expectEqual(@as(usize, 0), ui.editor.bytes.items.len);
    try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
    try std.testing.expectEqualStrings("hello world", ui.records.items[0].body.items);
    try std.testing.expectEqualStrings("hello world", ui.input_history.entries.items[0]);
    try std.testing.expect(ui.busy);
}
test "typed new and resume arguments trigger no synchronous or asynchronous action" {
    const cases = [_]struct { command: []const u8, notice: []const u8 }{
        .{ .command = "/new hello world", .notice = "Usage: /new" },
        .{ .command = "/new /help me", .notice = "Usage: /new" },
        .{ .command = "/new first\nsecond", .notice = "Session commands are single-line" },
        .{ .command = "/resume 0123456789abcdef0123456789abcdef", .notice = "Usage: /resume" },
        .{ .command = "/resume first\nsecond", .notice = "Session commands are single-line" },
    };
    for ([_]bool{ false, true }) |use_async| {
        for ([_]bool{ false, true }) |busy| {
            var actions: FakeAsync = .{};
            defer actions.deinit();
            var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .busy = busy, .control_epoch = 6 } };
            var harness: UiFixture = .{};
            var ui = harness.init(&fake);
            defer harness.deinit(&ui);
            if (use_async) ui.connection.async_actions = actions.channel();
            _ = try ui.add(.assistant, "old conversation");
            for (cases, 0..) |case, i| {
                try typeDraft(&ui, case.command);
                try ui.submit();
                try std.testing.expectEqualStrings(case.notice, ui.notice.text);
                const multiline = std.mem.indexOfScalar(u8, case.command, '\n') != null;
                try std.testing.expectEqualStrings(if (multiline) case.command else "", ui.editor.bytes.items);
                ui.wipeEditor(); // Next case is a new user action.
                try std.testing.expectEqual(@as(usize, 0), fake.manages);
                try std.testing.expectEqual(@as(usize, 0), fake.submits);
                try std.testing.expectEqual(@as(usize, 0), fake.enqueues);
                try std.testing.expectEqual(@as(usize, 0), actions.next);
                try std.testing.expect(ui.resume_pending == null and ui.resume_picker == null);
                try std.testing.expectEqual(@as(usize, 0), ui.input_history.entries.items.len);
                ui.observeAdvisories();
                // Busy views defer transcript publication; idle views publish one
                // rejection per action, including consecutive identical Usage notices.
                try std.testing.expectEqual(if (busy) @as(usize, 1) else i + 2, ui.records.items.len);
                try std.testing.expectEqual(Kind.assistant, ui.records.items[0].kind);
                try std.testing.expectEqualStrings("old conversation", ui.records.items[0].body.items);
                if (!busy) try expectNoticeRow(&ui.records.items[i + 1], .warning, case.notice);
            }
            if (busy) {
                // Keep a draft through terminal delivery: complete() replaces the
                // last foreground occurrence before releasing the stream.
                try ui.appendDraft(.assistant, "stream tail");
                fake.snapshot.busy = false;
                ui.bridge.terminal = .{ .status = .success };
                try ui.finishReadyTask();
                ui.observeAdvisories();
                ui.observeAdvisories();
                try std.testing.expectEqual(2 + cases.len, ui.records.items.len);
                try std.testing.expectEqualStrings("stream tail", ui.records.items[1].body.items);
                for (cases, ui.records.items[2..]) |case, *row| try expectNoticeRow(row, .warning, case.notice);
            }
        }
    }
}
test "bare cd shows the full view directory without creating a session or submitting" {
    var actions: FakeAsync = .{};
    defer actions.deinit();
    var fake: FakeRemote = .{ .snapshot = .{ .launcher_dir = "/different/launcher" }, .project_dir = "/one/two/中文 目录" };
    var harness: UiFixture = .{};
    var ui = harness.initAsync(&fake, &actions);
    defer harness.deinit(&ui);
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("/cd\r", sink); // Exact literal requires no menu ACK.
    try std.testing.expectEqual(@as(usize, 2), ui.records.items.len);
    try expectCommandInput(&ui.records.items[0], "/cd");
    try expectNoticeRow(&ui.records.items[1], .plain, fake.project_dir.?);
    fake.project_dir = "/one/\x1b]0;bad\x07\nfake";
    try ui.parser.feed("/cd\r", sink);
    try std.testing.expectEqual(@as(usize, 4), ui.records.items.len);
    try expectCommandInput(&ui.records.items[2], "/cd");
    try expectNoticeRow(&ui.records.items[3], .plain, "/one/\\x1b]0;bad\\x07\\x0afake");
    fake.project_dir = "/one/\\x1b]0;bad\\x07\\x0afake";
    try ui.parser.feed("/cd\r", sink);
    try std.testing.expectEqual(@as(usize, 6), ui.records.items.len);
    try expectCommandInput(&ui.records.items[4], "/cd");
    try expectNoticeRow(&ui.records.items[5], .plain, "/one/\\x5cx1b]0;bad\\x5cx07\\x5cx0afake");
    try std.testing.expectEqualStrings("", ui.editor.bytes.items);
    try std.testing.expect(actions.next == 0 and fake.manages == 0 and fake.submits == 0 and fake.enqueues == 0);
    try std.testing.expect(fake.snapshot.session_id == null and ui.input_history.entries.items.len == 0);
}

test "cd path after an acknowledged menu preserves spaces Unicode and tilde for the backend" {
    var fake: FakeRemote = .{ .manage_failure = error.FileNotFound };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    _ = try ui.add(.assistant, "old answer");
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("/cd", sink);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "Show or change project directory") != null);
    testAcknowledgeFullFrame(&ui);
    const path = "~/父/child  two ";
    try ui.parser.feed("    " ++ path ++ "\r", sink);
    try std.testing.expectEqualStrings("Directory not found", ui.notice.text);
    try std.testing.expectEqualStrings("old answer", ui.records.items[0].body.items);
    try std.testing.expectEqualStrings("/cd    " ++ path, ui.editor.bytes.items);
    try std.testing.expectEqual(@as(u64, 1), ui.remote_epoch);
    fake.manage_failure = null;
    fake.manage_switched = true;
    try ui.parser.feed("\rnot a prompt\r", sink);
    try std.testing.expectEqual(@as(?std.meta.Tag(session_client.Manage), .change_directory), fake.last_manage);
    try std.testing.expectEqualStrings(path, fake.text[0..fake.text_len]);
    try std.testing.expectEqual(@as(u64, 2), ui.remote_epoch);
    try std.testing.expect(fake.manages == 2 and fake.submits == 0 and fake.enqueues == 0);
    try std.testing.expect(ui.editor.bytes.items.len == 0 and ui.records.items.len == 0 and ui.input_history.entries.items.len == 0);
}
