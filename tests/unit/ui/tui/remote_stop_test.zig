test "remote idle fallback yields to a real terminal consumed by the normal path" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .busy = true, .control_epoch = 11 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    fake.item = try session_client.ownEvent(std.testing.allocator, 11, .{ .finished = (session_client.Terminal{ .status = .success }).toRuntime() });
    try ui.pumpRemote();
    try std.testing.expect(ui.bridge.terminal != null);
    // Idle samples while the terminal is pending must not synthesize a fallback.
    fake.snapshot.busy = false;
    try ui.pumpRemote();
    try ui.pumpRemote();
    try std.testing.expect(ui.busy);
    try std.testing.expect(ui.last_terminal == null);
    try ui.complete();
    try std.testing.expect(!ui.busy);
    try std.testing.expectEqual(r.Status.success, ui.last_terminal.?.status);
    try std.testing.expect(ui.bridge.terminal == null);
    try std.testing.expectEqualStrings("Ready", ui.notice.text);
}
test "remote finished terminal is consumed from an idle local view without a future" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .control_epoch = 12 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    // The previous task already returned the view to idle. The second task can
    // start and finish between two client snapshots, so no busy sample exists,
    // yet its real terminal is already waiting in the Bridge.
    try std.testing.expect(!ui.busy and ui.future == null);
    ui.mode = .calling_model;
    fake.item = try session_client.ownEvent(std.testing.allocator, 12, .{ .finished = (session_client.Terminal{ .status = .success }).toRuntime() });
    try ui.pumpRemote();
    try std.testing.expect(ui.bridge.terminal != null);
    try std.testing.expect(!ui.busy);
    try std.testing.expectEqual(@as(?r.State, .calling_model), ui.mode);
    // The loop's readiness helper, not a direct complete() call, must consume it.
    try ui.finishReadyTask();
    try std.testing.expectEqual(r.Status.success, ui.last_terminal.?.status);
    try std.testing.expect(ui.bridge.terminal == null);
    try std.testing.expect(ui.mode == null);
    try std.testing.expect(!ui.busy);
    try std.testing.expectEqualStrings("Ready", ui.notice.text);
    // Idempotent: no terminal is left to consume on a later tick.
    try ui.finishReadyTask();
    try std.testing.expectEqual(r.Status.success, ui.last_terminal.?.status);
}
test "remote paused failure text publishes once without queue footer" {
    var fake = FakeRemote{ .snapshot = .{
        .available = true,
        .attached = true,
        .control_epoch = 12,
    } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    var terminal: session_client.Terminal = .{ .status = .paused, .failure = .insufficient_compaction };
    const message = "context remained too large after compaction";
    @memcpy(terminal.failure_message[0..message.len], message);
    terminal.failure_message_len = message.len;
    fake.item = try session_client.ownEvent(std.testing.allocator, 12, .{ .finished = terminal.toRuntime() });
    // Owner-side reuse cannot mutate the delivered terminal copy.
    @memset(terminal.failure_message[0..message.len], 'x');
    try ui.pumpRemote();
    try ui.finishReadyTask();
    try std.testing.expectEqualStrings(message, ui.last_terminal.?.failureText());
    try std.testing.expectEqual(@as(?anyerror, error.InsufficientCompaction), ui.last_terminal.?.detail);
    try std.testing.expectEqual(@as(?u16, null), ui.last_terminal.?.http_status);
    try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
    try std.testing.expectEqual(Kind.notice, ui.records.items[0].kind);
    try std.testing.expectEqual(NoticeLevel.failure, ui.records.items[0].notice_level);
    try std.testing.expectEqualStrings("Paused: context remained too large after compaction", ui.records.items[0].body.items);
    ui.setNotice(.quiet, "Ready");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const line = try ui.hint(arena.allocator(), ui.connection.current());
    try std.testing.expectEqualStrings("", line);
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
    fake.snapshot.follow_up = 1;
    try std.testing.expectEqualStrings("", try ui.hint(arena.allocator(), ui.connection.current()));
}
test "handled remote terminal keeps the busy composer until ordered owner idle" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .busy = true, .mode = .calling_model, .control_epoch = 14 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    try std.testing.expect(ui.busy and ui.remote_observed_busy);
    fake.item = try session_client.ownEvent(std.testing.allocator, 14, .{ .finished = (session_client.Terminal{ .status = .canceled, .failure = .canceled }).toRuntime() });
    try ui.pumpRemote();
    try ui.finishReadyTask();
    // The terminal is handled while the owner still reports this task busy, so
    // no idle composer or settings-idle state is published and the result holds.
    try std.testing.expect(ui.busy);
    try std.testing.expect(ui.remote_terminal_wait);
    try std.testing.expect(!ui.settingsIdle());
    try std.testing.expect(ui.mode == null);
    try std.testing.expectEqual(r.Status.canceled, ui.last_terminal.?.status);
    try std.testing.expectEqual(error.Canceled, ui.last_terminal.?.detail.?);
    try std.testing.expectEqualStrings("Task canceled", ui.notice.text);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const held = try ui.prepareComposer(arena.allocator(), ui.connection.current(), 79);
    try std.testing.expectEqualStrings("fixture@?  --% ⠋ ", held.decoration.plain);
    // Ordered owner idle releases the held view without inventing a missing
    // terminal or discarding the real result and its exact failure detail.
    ui.dirty = false;
    fake.snapshot.busy = false;
    try ui.pumpRemote();
    try std.testing.expect(ui.busy and ui.remote_terminal_wait);
    try std.testing.expectEqualStrings("Task canceled", ui.notice.text);
    try ui.pumpRemote();
    try std.testing.expect(!ui.busy);
    try std.testing.expect(!ui.remote_terminal_wait);
    try std.testing.expect(ui.mode == null);
    try std.testing.expectEqual(@as(u8, 0), ui.remote_idle_ticks);
    try std.testing.expect(ui.dirty);
    try std.testing.expect(ui.settingsIdle());
    try std.testing.expectEqual(r.Status.canceled, ui.last_terminal.?.status);
    try std.testing.expectEqual(error.Canceled, ui.last_terminal.?.detail.?);
    try std.testing.expectEqualStrings("Task canceled", ui.notice.text);
}
test "one display batch settles a terminal before the next task state and text" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .busy = true, .mode = .calling_model, .control_epoch = 15 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    try std.testing.expect(ui.busy);
    var terminal = ui.terminal.*;
    terminal.remote = true;
    ui.terminal = &terminal;
    try ui.feedInput("\x04");
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try std.testing.expect(ui.disconnect.?.shown);
    var items: [3]session_client.Item = undefined;
    var initialized: usize = 0;
    defer for (items[fake.buffered_index..initialized]) |*item| item.deinit();
    items[0] = try session_client.ownEvent(std.testing.allocator, 15, .{ .finished = (session_client.Terminal{ .status = .canceled, .failure = .canceled }).toRuntime() });
    initialized += 1;
    items[1] = try session_client.ownEvent(std.testing.allocator, 15, .{ .state = .awaiting_permission });
    initialized += 1;
    items[2] = try session_client.ownEvent(std.testing.allocator, 15, .{ .text = "second task" });
    initialized += 1;
    fake.buffered_items = &items;
    fake.snapshot.task_kind = .command;
    // finished(task 1), state(task 2) and text(task 2) share one bounded batch:
    // the terminal must settle first, and the ordered state then adopts task 2.
    try ui.pumpDisplay();
    try std.testing.expectEqual(@as(usize, 3), fake.buffered_index);
    try std.testing.expect(!ui.remote_terminal_wait);
    try std.testing.expect(ui.last_terminal == null);
    try std.testing.expect(ui.busy);
    try std.testing.expectEqual(@as(?r.State, .awaiting_permission), ui.mode);
    try std.testing.expectEqual(session_client.TaskKind.command, ui.remote_kind);
    try std.testing.expectEqualStrings("Attached; task is running", ui.notice.text);
    // Task 1's acknowledged disconnect hint is not authority over task 2.
    try std.testing.expect(ui.disconnect == null);
    try ui.feedInput("\x04");
    try std.testing.expect(!ui.exitAuthorized() and !ui.disconnect.?.shown);
    // Task 2's body is live content, not task 1's interrupted residue.
    try std.testing.expect(ui.draft != null);
    try std.testing.expectEqualStrings("second task", ui.records.items[ui.draft.?].body.items);
    try std.testing.expect(!ui.records.items[ui.draft.?].interrupted);
}
test "one display batch starts a next task after a terminal when the owner already reports idle" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .control_epoch = 18 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    try std.testing.expect(!ui.busy);
    var items: [3]session_client.Item = undefined;
    var initialized: usize = 0;
    defer for (items[fake.buffered_index..initialized]) |*item| item.deinit();
    items[0] = try session_client.ownEvent(std.testing.allocator, 18, .{ .finished = (session_client.Terminal{ .status = .success }).toRuntime() });
    initialized += 1;
    items[1] = try session_client.ownEvent(std.testing.allocator, 18, .{ .state = .executing_tool });
    initialized += 1;
    items[2] = try session_client.ownEvent(std.testing.allocator, 18, .{ .text = "next task" });
    initialized += 1;
    fake.buffered_items = &items;
    fake.snapshot.task_kind = .command;
    // The terminal settles against an already-idle owner view, and the ordered
    // state in the same batch is still the next task, not task 1 residue.
    try ui.pumpDisplay();
    try std.testing.expectEqual(@as(usize, 3), fake.buffered_index);
    try std.testing.expect(ui.last_terminal == null);
    try std.testing.expect(ui.busy);
    try std.testing.expectEqual(@as(?r.State, .executing_tool), ui.mode);
    try std.testing.expectEqual(session_client.TaskKind.command, ui.remote_kind);
    try std.testing.expectEqualStrings("Attached; task is running", ui.notice.text);
    try std.testing.expect(!std.mem.eql(u8, ui.notice.text, "Task ended. Reconnect to check the result."));
    try std.testing.expect(ui.draft != null);
    try std.testing.expectEqualStrings("next task", ui.records.items[ui.draft.?].body.items);
    try std.testing.expect(!ui.records.items[ui.draft.?].interrupted);
}
test "late cancel acknowledgement cannot replace a result awaiting owner idle" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .busy = true, .mode = .calling_model, .control_epoch = 17 } };
    var actions: FakeAsync = .{};
    defer actions.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initAsync(&fake, &actions);
    defer harness.deinit(&ui);
    fake.item = try session_client.ownEvent(std.testing.allocator, 17, .{ .finished = (session_client.Terminal{ .status = .failed, .failure = .transport }).toRuntime() });
    try ui.pumpRemote();
    try ui.finishReadyTask();
    try std.testing.expect(ui.busy and ui.remote_terminal_wait);
    try std.testing.expectEqualStrings("Failed", ui.notice.text);
    // The user's late cancellation still travels to the owner, but its receipt
    // must not replace the handled result while ordered idle is still pending.
    try std.testing.expect(ui.beginAsync(.cancel, .cancel) != null);
    try std.testing.expectEqualStrings("Waiting for session...", ui.notice.text);
    actions.complete(.none, null, false);
    ui.pumpAsync();
    try std.testing.expectEqualStrings("Failed", ui.notice.text);
    try std.testing.expect(ui.busy and ui.remote_terminal_wait);
    try std.testing.expectEqual(r.Status.failed, ui.last_terminal.?.status);
    try std.testing.expectEqual(error.Transport, ui.last_terminal.?.detail.?);
    // Ordered idle then releases the view and keeps the same result.
    fake.snapshot.busy = false;
    try ui.pumpRemote();
    try ui.pumpRemote();
    try std.testing.expect(!ui.busy);
    try std.testing.expectEqualStrings("Failed", ui.notice.text);
    try std.testing.expectEqual(r.Status.failed, ui.last_terminal.?.status);
}
test "remote owner still busy keeps the handled result until ordered next-task state" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .busy = true, .mode = .calling_model, .control_epoch = 13 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    // Task 1: the owner stays busy while its terminal arrives, so the view keeps
    // the busy composer instead of painting an idle prompt it would re-busy.
    try std.testing.expect(ui.busy and ui.remote_observed_busy);
    fake.item = try session_client.ownEvent(std.testing.allocator, 13, .{ .finished = (session_client.Terminal{ .status = .success }).toRuntime() });
    try ui.pumpRemote();
    try ui.finishReadyTask();
    try std.testing.expect(ui.busy);
    try std.testing.expect(ui.remote_terminal_wait);
    try std.testing.expectEqual(r.Status.success, ui.last_terminal.?.status);
    try std.testing.expectEqualStrings("Ready", ui.notice.text);
    try std.testing.expect(ui.remote_observed_busy);
    // A bare busy snapshot proves neither ordering nor a next task.
    fake.snapshot.task_kind = .command;
    try ui.pumpRemote();
    try std.testing.expect(ui.remote_terminal_wait);
    try std.testing.expectEqual(r.Status.success, ui.last_terminal.?.status);
    try std.testing.expectEqualStrings("Ready", ui.notice.text);
    // An ordered state event is the next task: it ends the wait and adopts it
    // from the current owner snapshot rather than from a busy boolean edge.
    fake.item = try session_client.ownEvent(std.testing.allocator, 13, .{ .state = .calling_model });
    try ui.pumpRemote();
    try drainBridge(&ui);
    try std.testing.expect(!ui.remote_terminal_wait);
    try std.testing.expect(ui.last_terminal == null);
    try std.testing.expect(ui.busy);
    try std.testing.expectEqual(@as(?r.State, .calling_model), ui.mode);
    try std.testing.expectEqual(session_client.TaskKind.command, ui.remote_kind);
    try std.testing.expectEqualStrings("Attached; task is running", ui.notice.text);
}
test "startup attach restores a running partial stream and pending approval" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .busy = true, .mode = .awaiting_permission, .control_epoch = 3 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    try std.testing.expect(ui.busy);
    try std.testing.expectEqual(@as(?r.State, .awaiting_permission), ui.mode);
    fake.item = try session_client.ownEvent(std.testing.allocator, 3, .{ .text = "partial answer" });
    try ui.pumpRemote();
    try drainBridge(&ui);
    try std.testing.expect(ui.draft != null);
    try std.testing.expectEqualStrings("partial answer", ui.records.items[0].body.items);
    fake.item = try session_client.ownEvent(std.testing.allocator, 3, .{ .permission = .{ .id = 5, .tool_name = "bash", .description = "pending approval" } });
    try ui.pumpRemote();
    try std.testing.expect(ui.permission != null);
    try std.testing.expectEqual(@as(u64, 3), ui.permission.?.epoch);
    try std.testing.expectEqualStrings("pending approval", ui.permission.?.description);
}
test "deltas from a replaced control epoch are dropped before display" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .control_epoch = 6 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    fake.item = try session_client.ownEvent(std.testing.allocator, 5, .{ .text = "stale controller output" });
    try ui.pumpRemote();
    try drainBridge(&ui);
    try std.testing.expect(ui.draft == null);
    try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);
}
test "retired session commands never manage, steer, queue a follow-up or take over" {
    for ([_]bool{ false, true }) |busy| {
        var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .busy = busy, .control_epoch = 2 } };
        var harness: UiFixture = .{};
        var ui = harness.init(&fake);
        defer harness.deinit(&ui);
        ui.remote_kind = .prompt;
        for ([_][]const u8{ "/close", "/close --force abc", "/attach abc", "/attach --takeover abc", "/detach", "/sessions", "/list" }) |command| {
            try typeDraft(&ui, command);
            try Ui.key(&ui, .enter);
            if (busy) {
                try std.testing.expectEqualStrings(command, ui.editor.bytes.items);
                try Ui.key(&ui, .follow_up);
                try std.testing.expectEqualStrings(command, ui.editor.bytes.items);
                ui.wipeEditor();
            } else {
                try std.testing.expect(std.mem.startsWith(u8, ui.notice.text, "Unknown command"));
            }
            try std.testing.expect(!ui.stop_open and ui.resume_picker == null);
            try std.testing.expectEqual(@as(usize, 0), fake.manages);
            try std.testing.expectEqual(@as(usize, 0), fake.submits);
            try std.testing.expectEqual(@as(usize, 0), fake.enqueues);
            try std.testing.expectEqual(@as(usize, 0), fake.detaches);
            try std.testing.expectEqual(@as(u64, 2), ui.remote_epoch);
        }
    }
}
test "remote stop gates the owner first and authorizes the adopted queue revision" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .busy = true, .control_epoch = 5, .queue_revision = 11, .session_id = @splat(1) } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.remote_kind = .prompt;
    try std.testing.expectEqual(@as(u64, 11), ui.stopIdentity().revision);
    try Ui.key(&ui, .cancel);
    try std.testing.expect(ui.stop_open and !ui.stop_danger);
    // Exactly one owner request, before the modal exists, and the adopted
    // snapshot (revision 12) is what the identity authorizes against.
    try std.testing.expectEqual(@as(usize, 1), fake.confirmings);
    try std.testing.expect(fake.last_confirming_active);
    try std.testing.expectEqual(@as(u64, 5), fake.last_confirming_epoch);
    try std.testing.expectEqual(@as(u64, 12), fake.last_confirming_revision);
    try std.testing.expectEqual(@as(u64, 12), ui.stop_identity.?.revision);
    try std.testing.expect(ui.queueSnapshot().confirming);
    // Esc releases the barrier without asking the owner to clear the queue.
    try Ui.key(&ui, .escape);
    try std.testing.expectEqual(@as(usize, 2), fake.confirmings);
    try std.testing.expect(!fake.last_confirming_active);
    try std.testing.expectEqual(@as(usize, 0), fake.cancel_clears);
    try std.testing.expect(!ui.stop_open and ui.stop_identity == null);
}
test "remote stop requested for a replaced owner is never unbound by a late close" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .busy = true, .control_epoch = 5, .queue_revision = 3, .session_id = @splat(2) } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.remote_kind = .prompt;
    try Ui.key(&ui, .cancel);
    try std.testing.expectEqual(@as(usize, 1), fake.confirmings);
    // A takeover replaced the epoch and also ended the busy task: the revision
    // and busy changes alone must not stop Esc from releasing the old barrier.
    fake.snapshot.control_epoch = 6;
    fake.snapshot.busy = false;
    ui.remote_epoch = 6;
    ui.busy = false;
    try Ui.key(&ui, .escape);
    try std.testing.expectEqual(@as(usize, 1), fake.confirmings);
    try std.testing.expect(!ui.stop_open);

    // Opening a modal and losing the owner before Esc must also stay silent.
    fake.snapshot.busy = true;
    ui.busy = true;
    try Ui.key(&ui, .cancel);
    try std.testing.expectEqual(@as(usize, 2), fake.confirmings);
    fake.snapshot.control_epoch = 7;
    fake.snapshot.session_id = @splat(3);
    ui.remote_epoch = 7;
    try Ui.key(&ui, .escape);
    try std.testing.expectEqual(@as(usize, 2), fake.confirmings);
    try std.testing.expect(!ui.stop_open);
}
const test_codex_link = "https://auth.openai.com/oauth/authorize?state=synthetic";
const test_codex_callback = "http://localhost:1455/auth/callback?code=PRIVATE_SYNTHETIC&state=synthetic";

fn pendingCodexFixture(generation: u64) corecodex.View {
    var view = corecodex.View{ .generation = generation, .status = .pending, .url_len = test_codex_link.len };
    @memcpy(view.url[0..test_codex_link.len], test_codex_link);
    return view;
}

test "Codex browser login submits privately for its generation and publishes success once" {
    const Owner = struct {
        state: Connection.State = .{ .runtime = null, .model = "", .base_url = "" },
        starts: usize = 0,
        cancels: usize = 0,
        submits: usize = 0,
        canceled_generation: u64 = 0,
        fn current(raw: *anyopaque) Connection.State {
            return @as(*@This(), @ptrCast(@alignCast(raw))).state;
        }
        fn configure(_: *anyopaque, _: []const u8) !void {}
        fn login(raw: *anyopaque, action: corecodex.Action, generation: u64) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (action) {
                .start => {
                    self.starts += 1;
                    try std.testing.expectEqual(@as(u64, 0), generation);
                },
                .cancel => {
                    self.cancels += 1;
                    self.canceled_generation = generation;
                },
                .submit => |callback| {
                    try std.testing.expectEqual(@as(u64, 5), generation);
                    try std.testing.expectEqualStrings(test_codex_callback, callback);
                    self.submits += 1;
                },
            }
        }
    };
    var owner: Owner = .{};
    owner.state.codex_login = .{ .generation = 4, .status = .succeeded };
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    ui.connection = .{ .context = &owner, .current_fn = Owner.current, .configure_fn = Owner.configure, .codex_login_fn = Owner.login };
    ui.startCodexLogin();
    try std.testing.expect(ui.codex_open and ui.codex_generation == null and owner.starts == 1);
    ui.observeCodexLogin(); // Previous success cannot complete the new attempt.
    try std.testing.expect(ui.codex_open and ui.records.items.len == 0);
    owner.state.codex_login = pendingCodexFixture(5);
    ui.observeCodexLogin();
    try std.testing.expectEqual(@as(?u64, 5), ui.codex_generation);
    ui.dirty = false;
    ui.display_changed = false;
    ui.observeCodexLogin();
    try std.testing.expect(!ui.dirty and !ui.display_changed);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, test_codex_link) != null);
    const keys: input.Sink = .{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed(test_codex_callback ++ "\r", keys); // First frame not acknowledged.
    try std.testing.expect(owner.submits == 0 and ui.codex_callback.len == 0);
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\x1b[200~" ++ test_codex_callback ++ "\x1b[20", keys);
    try ui.parser.feed("1~\r\x03tail", keys); // A paste terminator is not confirmation or cancel.
    try std.testing.expect(owner.submits == 0 and owner.cancels == 0);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "PRIVATE_SYNTHETIC") == null);
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\rignored", keys);
    try ui.parser.feed("\r", keys);
    try std.testing.expect(owner.submits == 1 and ui.codex_submitted);
    try std.testing.expect(std.mem.allEqual(u8, &ui.codex_callback.bytes, 0));
    try std.testing.expect(ui.editor.bytes.items.len == 0 and ui.input_history.entries.items.len == 0 and ui.records.items.len == 0);
    owner.state.codex_login = .{ .generation = 4, .status = .succeeded };
    ui.observeCodexLogin();
    try std.testing.expect(ui.codex_open);
    owner.state.codex_login = .{ .generation = 5, .status = .succeeded };
    ui.observeCodexLogin();
    try std.testing.expect(!ui.codex_open and ui.records.items.len == 1);
    try std.testing.expectEqualStrings("OpenAI Codex connected", ui.records.items[0].body.items);
    ui.observeCodexLogin();
    try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
    ui.startCodexLogin();
    ui.cancelCodexLogin(); // Wait for the new generation before canceling.
    try std.testing.expectEqual(@as(usize, 0), owner.cancels);
    owner.state.codex_login = .{ .generation = 6, .status = .pending };
    ui.observeCodexLogin();
    try std.testing.expect(!ui.codex_open and owner.cancels == 1 and owner.canceled_generation == 6);

    // A delayed paste after cancellation remains private until explicit return.
    try ui.parser.feed(test_codex_callback ++ "\r", keys);
    try std.testing.expect(ui.codex_quarantine and ui.editor.bytes.items.len == 0);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\x1b", keys);
    try ui.parser.expireEscape(keys);
    try std.testing.expect(!ui.codex_quarantine);

    // Picker confirmation requires a completely acknowledged fresh frame.
    ui.openProviderPicker();
    for (ui.provider_choices.items[0..ui.provider_choices.len], 0..) |choice, index| {
        if (choice == .provider and choice.provider == .openai_codex) ui.provider_picker.selected = index;
    }
    try ui.providerKey(.enter);
    try std.testing.expectEqual(@as(usize, 2), owner.starts);
    try ui.parser.feed("\x1b[200~\r\x1b[201~\r", keys);
    try std.testing.expectEqual(@as(usize, 2), owner.starts);
    try ui.draw();
    try ui.parser.feed("\r", keys); // pending frame does not authorize
    try std.testing.expectEqual(@as(usize, 2), owner.starts);
    testAcknowledgeFullFrame(&ui);
    try ui.providerKey(.enter);
    try std.testing.expect(ui.codex_open and !ui.secret_mode and owner.starts == 3);
    owner.state.codex_login = .{ .generation = 7, .status = .pending };
    ui.observeCodexLogin();
    try Ui.key(&ui, .escape);
    try std.testing.expectEqual(@as(u64, 7), owner.canceled_generation);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\x1b", keys);
    try ui.parser.expireEscape(keys);
    _ = try ui.editor.insert("/login openai-codex");
    try ui.submit();
    try std.testing.expectEqualStrings("Use /login without arguments", ui.notice.text);
    try std.testing.expectEqual(@as(usize, 3), owner.starts);
    try std.testing.expectEqual(@as(usize, 2), owner.cancels);
    try std.testing.expect(!ui.codex_open and !ui.codex_opening and !ui.secret_mode and !ui.provider_open);
    try std.testing.expect(ui.future == null and !ui.busy and ui.prompt == null);
    try std.testing.expectEqual(@as(usize, 0), ui.editor.bytes.items.len);
}
