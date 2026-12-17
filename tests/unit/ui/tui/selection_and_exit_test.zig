test "slash menu appears after split paste close but not for arguments unknown tokens or busy sessions" {
    try text.initLocale();
    var fixture = SelectionFixture{};
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.feedInput("\x1b[200~/lg\x1b[20");
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try std.testing.expect(!ui.commandMenuVisible());
    ui.dirty = false;
    try ui.feedInput("1~"); // Terminator-only read must wake the completed token's menu.
    try std.testing.expectEqualStrings("/lg", ui.editor.bytes.items);
    try std.testing.expect(ui.dirty and !ui.provider_open);
    try ui.draw();
    try std.testing.expect(ui.commandMenuVisible());
    try ui.feedInput("\t"); // Not yet ACKed.
    try std.testing.expectEqualStrings("/lg", ui.editor.bytes.items);
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\t");
    try std.testing.expectEqualStrings("/login", ui.editor.bytes.items);
    try std.testing.expect(!ui.commandMenuVisible() and !ui.provider_open);
    try ui.feedInput(" argument");
    try std.testing.expect(!ui.commandMenuVisible());
    try ui.parser.feed("\x15/Z", sink);
    try std.testing.expect(!ui.commandMenuVisible());
    try ui.parser.feed("\r", sink);
    try ui.parser.feed("/", sink);
    try std.testing.expect(ui.commandMenuVisible());
    ui.busy = true;
    ui.refreshCommandMenu();
    try std.testing.expect(!ui.commandMenuVisible());
}
test "replacement menu fields reject paste text and terminator suffix owned by another window" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.openProviderPicker(); // No public text field in this window.
    try ui.feedInput("\x1b[200~private");
    ui.closeProviderPicker();
    ui.openModelPicker();
    try ui.feedInput("remainder\x1b[201~ignored\x03\r");
    try std.testing.expectEqualStrings("", ui.model_picker.?.query.bytes.items);
    try ui.feedInput("\x1b[200~owned");
    try std.testing.expectEqualStrings("owned", ui.model_picker.?.query.bytes.items);
    ui.openSettingsMenu();
    ui.beginProxyPicker();
    try ui.feedInput("remainder\x1b[201~ignored\x03\r\xe4");
    try ui.feedInput("\xb8\xad"); // Tail scalar started in the old paste read.
    try std.testing.expect(ui.proxy_open);
    try std.testing.expectEqualStrings("", ui.editor.bytes.items);
    try ui.feedInput("fresh");
    try std.testing.expectEqualStrings("fresh", ui.editor.bytes.items);
}
test "model picker confirms acknowledged epoch and revision preserving transcript and context" {
    try text.initLocale();
    var fixture = SelectionFixture{};
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    ui.size = .{ .columns = 80, .rows = 24 };
    _ = try ui.add(.user, "retained user");
    _ = try ui.add(.assistant, "retained answer");
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("/model\r\x1b[B\r", sink);
    try std.testing.expectEqual(@as(usize, 0), fixture.selections);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "Search> ") != null);
    try ui.parser.feed("\r", sink);
    try std.testing.expectEqual(@as(usize, 0), fixture.selections);
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r", sink);
    try std.testing.expectEqualStrings("fixture-next", fixture.name);
    try std.testing.expectEqual(@as(usize, 3), ui.records.items.len);
    try std.testing.expectEqual(Kind.user, ui.records.items[0].kind);
    try std.testing.expectEqualStrings("retained user", ui.records.items[0].body.items);
    try std.testing.expectEqual(Kind.assistant, ui.records.items[1].kind);
    try std.testing.expectEqualStrings("retained answer", ui.records.items[1].body.items);
    try expectCommandInput(&ui.records.items[2], "/model");
    try std.testing.expectEqual(@as(u32, 65536), ui.display.context.?.limit);
    try std.testing.expect(ui.model_picker == null);
    // An old in-flight menu may finish after close/reopen with revision 1.
    // Epoch acknowledgement prevents that frame authorizing the new menu.
    ui.openModelPicker();
    try ui.draw();
    try ui.modelKey(.cancel);
    ui.openModelPicker();
    testAcknowledgeFullFrame(&ui);
    try ui.modelKey(.enter);
    try std.testing.expectEqual(@as(usize, 1), fixture.selections);
    try ui.draw();
    ui.resize(.{ .columns = 40, .rows = 12 });
    testAcknowledgeFullFrame(&ui);
    try ui.modelKey(.enter);
    try std.testing.expectEqual(@as(usize, 1), fixture.selections);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.modelKey(.enter);
    try std.testing.expectEqual(@as(usize, 2), fixture.selections);
}
test "selection guards paste secret busy joined future poison and rollback" {
    var fixture = SelectionFixture{ .available = true };
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("\x1b[200~/model pasted-id\x1b[201~\r", sink);
    try std.testing.expectEqual(@as(usize, 0), fixture.selections);
    try std.testing.expectEqualStrings("/model pasted-id", ui.editor.bytes.items);
    try ui.parser.feed("\x15/model fixture-next\r", sink);
    try std.testing.expectEqualStrings("fixture-next", fixture.name);
    try ui.parser.feed("\x1b[Z", sink);
    try std.testing.expectEqual(shared.ReasoningEffort.minimal, fixture.effort);
    // The transient status owns confirmation; the editor prefix never changes.
    try ui.draw();
    var effort_screen: @import("../tests/regular_screen.zig").Screen = .{};
    try effort_screen.replay(ui.frame);
    try std.testing.expect(effort_screen.visible("Thinking: minimal"));
    try std.testing.expect(effort_screen.visible("fixture-next@?   2% > "));
    testAcknowledgeFullFrame(&ui);
    // After five seconds the status disappears without modifying the editor.
    ui.clock_ms = 5001;
    ui.expireEffortFlash();
    try ui.draw();
    try effort_screen.replay(ui.frame);
    try std.testing.expect(!effort_screen.visible("Thinking:"));
    try std.testing.expect(effort_screen.visible("fixture-next@?   2% > "));
    testAcknowledgeFullFrame(&ui);
    ui.busy = true;
    try ui.parser.feed("\x1b[Z/model busy-id\r", sink);
    try std.testing.expectEqual(@as(usize, 1), fixture.selections);
    try std.testing.expectError(error.Busy, ui.selectModel("busy-id"));
    try std.testing.expectEqual(@as(usize, 2), fixture.cycles);
    ui.busy = false;
    ui.future = ui.io.async(struct {
        fn noop() void {}
    }.noop, .{});
    ui.cycleEffort();
    try std.testing.expectEqual(@as(usize, 3), fixture.cycles);
    ui.future.?.await(ui.io);
    ui.future = null;
    ui.poisoned = true;
    try std.testing.expectError(error.Busy, ui.selectModel("poisoned"));
    ui.poisoned = false;
    fixture.fail = true;
    try std.testing.expectError(error.TestSelectionFailure, ui.selectModel("rejected"));
    try std.testing.expectEqualStrings("fixture-next", fixture.name);
    fixture.fail = false;
    ui.secret_quarantine = true;
    try ui.parser.feed("\x1b[Z", sink);
    try std.testing.expectEqual(@as(usize, 3), fixture.cycles);
    ui.secret_quarantine = false;
    ui.secret_mode = true;
    ui.parser.secretMode(true);
    try ui.parser.feed("\x1b[Z", sink);
    try std.testing.expectEqual(@as(usize, 3), fixture.cycles);
    ui.secret_mode = false;
    ui.parser.secretMode(false);
    ui.openModelPicker();
    try ui.feedInput("\x1b[200~fixture/fixture-next");
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\x1b[201~\x03\x1b[D\x15ignored\r");
    try std.testing.expectEqualStrings("fixture/fixture-next", ui.model_picker.?.query.bytes.items);
    try std.testing.expectEqual(@as(usize, 1), fixture.selections);
    try ui.feedInput("\r");
    try std.testing.expectEqual(@as(usize, 2), fixture.selections);
    try std.testing.expect(ui.model_picker == null);
}
test "effort shortcut waits for queued and borrowed bridge items" {
    for ([_]bool{ false, true }) |borrowed| {
        var cancel = p.Cancellation{};
        var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
        defer bridge.deinit();
        var fixture = SelectionFixture{};
        defer fixture.deinit();
        var ui = fixtureUi(&bridge, &cancel);
        defer ui.deinit();
        ui.connection = fixture.connection();
        const host = bridge.host();
        try host.emit_fn(host.context, .{ .context_snapshot = .{ .tokens = 12, .limit = 32768 } }, &cancel);
        var held = if (borrowed) bridge.pop() else null;
        defer if (held) |*item| item.deinit();
        const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
        try ui.parser.feed("\x1b[Z", sink);
        try std.testing.expectEqual(@as(usize, 0), fixture.cycles);
        try std.testing.expectEqual(shared.ReasoningEffort.off, fixture.effort);
        if (held) |*item| {
            item.deinit();
            held = null;
        } else {
            var item = bridge.pop().?;
            item.deinit();
        }
        try ui.parser.feed("\x1b[Z", sink);
        try std.testing.expectEqual(@as(usize, 1), fixture.cycles);
        try std.testing.expectEqual(shared.ReasoningEffort.minimal, fixture.effort);
    }
}
test "busy thinking shortcut keeps the running task and only queues the next level" {
    var cancel = p.Cancellation{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var fixture = SelectionFixture{ .available = true, .effort = .low, .levels = .{ .mask = 0x55 } };
    defer fixture.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    ui.connection = fixture.connection();
    ui.size = .{ .columns = 80, .rows = 24 };

    // A live request: running mode, a streaming body draft, a tool row, its own
    // notice and a queued bridge item that belongs to this request.
    const body = try ui.add(.assistant, "streaming body");
    _ = try ui.add(.tool, "");
    ui.draft = body;
    ui.busy = true;
    ui.mode = .calling_model;
    ui.setNotice(.warning, "Pause pending");
    const host = bridge.host();
    try host.emit_fn(host.context, .{ .context_snapshot = .{ .tokens = 12, .limit = 32768 } }, &cancel);
    const records = ui.records.items.len;

    ui.clock_ms = 1000;
    try ui.feedInput("\x1b[200~next question\x1b[201~\x1b[Z");
    try std.testing.expectEqual(@as(usize, 0), fixture.cycles);
    const revision = ui.editor_revision;
    try ui.feedInput("\x1b[Z");
    try std.testing.expectEqual(@as(usize, 1), fixture.cycles);
    try std.testing.expectEqual(shared.ReasoningEffort.high, fixture.effort);
    try std.testing.expect(ui.editor_pasted and ui.editor_revision == revision);
    try std.testing.expectEqualStrings("next question", ui.editor.bytes.items);
    // The running task itself is untouched: still busy, same mode, same draft,
    // same body rows and the same count of records.
    try std.testing.expect(ui.busy);
    try std.testing.expectEqual(@as(?r.State, .calling_model), ui.mode);
    try std.testing.expectEqual(@as(?usize, body), ui.draft);
    try std.testing.expectEqualStrings("streaming body", ui.records.items[body].body.items);
    try std.testing.expectEqual(records, ui.records.items.len);
    // Its notice is not replaced by an idle "Ready", and the bridge was neither
    // reset nor drained while the request still owns it.
    try std.testing.expectEqualStrings("Pause pending", ui.notice.text);
    var owned = bridge.pop().?;
    owned.deinit();
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(screen.visible("Thinking: high"));
    try std.testing.expect(std.mem.startsWith(u8, &screen.grid[screen.row], "fixture-old@?   3% ~ "));
    try std.testing.expectEqual(shared.ReasoningEffort.high, ui.effort_flash.?.level);
    try std.testing.expectEqual(@as(u64, 6000), ui.effort_flash.?.until_ms);

    // A completed paste is editable; sensitive interactions still take priority.
    ui.secret_mode = true;
    ui.cycleEffort();
    try std.testing.expectEqual(@as(usize, 1), fixture.cycles);
    try std.testing.expectEqualStrings("Finish the current interaction before changing thinking level.", ui.notice.text);
    ui.secret_mode = false;
    ui.stop_open = true;
    ui.cycleEffort();
    try std.testing.expectEqual(@as(usize, 1), fixture.cycles);
    ui.stop_open = false;
    ui.poisoned = true;
    ui.cycleEffort();
    try std.testing.expectEqual(@as(usize, 1), fixture.cycles);
    ui.poisoned = false;
    ui.parser.pasted = true;
    ui.cycleEffort();
    try std.testing.expectEqualStrings("Finish pasting, then press Shift+Tab.", ui.notice.text);
    try std.testing.expectEqual(@as(usize, 1), fixture.cycles);
    ui.parser.pasted = false;
    // None of those refusals touched the running task either.
    try std.testing.expect(ui.busy);
    try std.testing.expectEqual(@as(?usize, body), ui.draft);
    try std.testing.expectEqualStrings("streaming body", ui.records.items[body].body.items);
}
test "shutdown restores terminal and handles signals without announcing identity" {
    const c = std.c;
    const abi = @import("../platform/terminal_abi.zig");
    const Reader = struct {
        var terminal: *terminal_module.Terminal = undefined;
        var calls: usize = 0;
        var later: bool = false;
        fn read() u8 {
            std.debug.assert(terminal.restored and !terminal.active);
            calls += 1;
            return if (later and calls == 1) 0 else if (later) 2 else 15;
        }
    };
    for ([_]bool{ false, true }) |later| {
        var master: c_int = undefined;
        var slave: c_int = undefined;
        try std.testing.expectEqual(@as(c_int, 0), abi.openpty(&master, &slave, null, null, null));
        defer _ = c.close(master);
        defer _ = c.close(slave);
        const flags = c.fcntl(slave, c.F.GETFL);
        const master_flags = c.fcntl(master, c.F.GETFL);
        try std.testing.expect(master_flags >= 0);
        try std.testing.expect(c.fcntl(master, c.F.SETFL, master_flags | @as(c_int, @bitCast(c.O{ .NONBLOCK = true }))) >= 0);
        var terminal = try terminal_module.Terminal.fromFd(slave, false);
        defer terminal.deinit();
        Reader.terminal = &terminal;
        Reader.calls = 0;
        Reader.later = later;
        try std.testing.expectEqual(@as(u8, if (later) 130 else 143), try finishExit(&terminal, 0, .{}, Reader.read));
        const posix = @import("../platform/posix_terminal.zig");
        try std.testing.expectEqual(posix.configuredFileFlags(flags), posix.configuredFileFlags(c.fcntl(slave, c.F.GETFL)));
        var bytes: [4096]u8 = undefined;
        const n = c.read(master, &bytes, bytes.len);
        try std.testing.expect(n > 0);
        try std.testing.expect(std.mem.indexOf(u8, bytes[0..@intCast(n)], "Session ID:") == null);
        try std.testing.expect(std.mem.indexOf(u8, bytes[0..@intCast(n)], "Balance:") == null);
    }
}
test "cancellation alone cannot authorize exit but a parsed quit can" {
    var cancel = p.Cancellation{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    cancel.cancel();
    try std.testing.expect(cancel.isRequested() and !ui.exitAuthorized());
    try std.testing.expect(ui.settingsIdle());
    try testExitEmptyComposer(&ui);
    try std.testing.expect(!ui.settingsIdle());
}
test "Ctrl+D exits the empty idle composer on one press and discards subsequent input" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    const previous_notice = ui.notice.text;
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("\x04hello\r", sink);
    try std.testing.expect(ui.exitAuthorized());
    try std.testing.expectEqualStrings(previous_notice, ui.notice.text);
    try std.testing.expectEqual(@as(usize, 0), ui.editor.bytes.items.len);
    try std.testing.expect(ui.future == null and !ui.busy and ui.records.items.len == 0);
    try ui.parser.feed("another\r", sink);
    try std.testing.expect(ui.future == null and !ui.busy and ui.records.items.len == 0);
    try std.testing.expectEqualStrings(previous_notice, ui.notice.text);
    try std.testing.expectEqual(@as(usize, 0), ui.editor.bytes.items.len);
}
test "Ctrl+D cannot exit through an escape started in a paste batch" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("\x1b[200~\x1b[201~\x1b[", sink);
    try ui.parser.feed("\x04", sink);
    try std.testing.expect(!ui.exitAuthorized());
    try ui.parser.feed("\x04", sink);
    try std.testing.expect(ui.exitAuthorized());
}

test "Ctrl+D waits for the remote stop dialog release receipt" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .control_epoch = 6 } };
    var actions: FakeAsync = .{};
    defer actions.deinit();
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    ui.remote_epoch = 6;
    ui.connection.async_actions = actions.channel();
    try std.testing.expect(ui.beginAsync(.{ .confirming = false }, .release_stop) != null);
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("\x04", sink);
    try std.testing.expect(!ui.exitAuthorized());
    actions.complete(.none, null, false);
    ui.pumpAsync();
    try ui.parser.feed("\x04", sink);
    try std.testing.expect(ui.exitAuthorized());
}

test "Ctrl+D dismisses slash candidates without accepting a stale frame or consuming the draft" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var fixture: SelectionFixture = .{};
    defer fixture.deinit();
    ui.connection = fixture.connection();
    ui.connection.configure_provider_fn = SelectionFixture.configureProvider;
    try ui.feedInput("/mo");
    try ui.draw();
    try std.testing.expect(ui.frame.len > 1);
    ui.frame_offset = 1;
    try ui.feedInput("\x04\r");
    try std.testing.expect(!ui.commandMenuVisible() and !ui.exitAuthorized());
    try std.testing.expectEqualStrings("/mo", ui.editor.bytes.items);
    try ui.feedInput("d"); // New candidate generation before the old write finishes.
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\r");
    try std.testing.expect(ui.model_picker == null and ui.commandMenuVisible());
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\r");
    try std.testing.expect(ui.model_picker != null);
    try ui.feedInput("\x1b[200~\x04\x1b[201~\x04");
    try std.testing.expect(ui.model_picker != null);
    try ui.feedInput("\x04\x04"); // The second byte must not reach the empty composer.
    try std.testing.expect(ui.model_picker == null and !ui.exitAuthorized());
    try ui.feedInput("/login\r");
    try std.testing.expect(ui.provider_open);
    try ui.feedInput("\x04\r");
    try std.testing.expect(!ui.provider_open and !ui.secret_mode and !ui.exitAuthorized());
    try std.testing.expect(fixture.selections == 0 and fixture.provider_saves == 0);
    try ui.feedInput("\x04");
    try std.testing.expect(ui.exitAuthorized());
}

test "Ctrl+D returns from settings children without confirming a partially shown parent" {
    var fixture: SelectionFixture = .{};
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    try ui.feedInput("/settings\r");
    ui.settings_menu.selected = 4; // Proxy
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\r");
    try std.testing.expect(ui.proxy_sub_open);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\r"); // Address
    try std.testing.expect(ui.proxy_address_open);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\x04\r");
    try std.testing.expect(!ui.proxy_address_open and ui.proxy_sub_open);
    try std.testing.expectEqual(@as(usize, 0), ui.settings_menu.selected);
    try ui.draw();
    try std.testing.expect(ui.frame.len > 1);
    ui.frame_offset = 1;
    try ui.feedInput("\r");
    try std.testing.expect(!ui.proxy_address_open);
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\r");
    try std.testing.expect(ui.proxy_address_open);
    try ui.feedInput("\x04");
    try ui.feedInput("\x04");
    try std.testing.expect(ui.settings_open and !ui.proxy_sub_open);
    try std.testing.expectEqual(@as(usize, 4), ui.settings_menu.selected);
    try ui.feedInput("\x04\x04");
    try std.testing.expect(!ui.settings_open and !ui.exitAuthorized());
    try std.testing.expectEqual(@as(usize, 0), fixture.proxy_address_saves);
}

test "Ctrl+D leaves command mode, approval, stop and private input with their owners" {
    const Surface = enum { command_mode, permission, stop, secret, quarantine, callback_quarantine };
    for (std.meta.tags(Surface)) |surface| {
        var cancel = p.Cancellation{};
        var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
        defer bridge.deinit();
        var ui = fixtureUi(&bridge, &cancel);
        defer ui.deinit();
        const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
        switch (surface) {
            .command_mode => {
                try ui.parser.feed("!", sink);
                try std.testing.expect(ui.command_mode);
            },
            .permission => {
                ui.openProviderPicker();
                ui.permission = .{ .id = 42, .description = try ui.allocator.dupe(u8, "fixture approval"), .clipped = false };
                ui.displayed_permission = 42;
            },
            .stop => ui.stop_open = true,
            .secret => {
                ui.beginSecret(null);
                try ui.feedInput("fixture-key");
            },
            .quarantine => ui.secret_quarantine = true,
            .callback_quarantine => {
                ui.codex_quarantine = true;
                ui.codex_return_visible = true;
            },
        }
        for (0..2) |_| {
            try ui.parser.feed("\x04", sink);
            try std.testing.expect(!ui.exitAuthorized() and !cancel.isRequested());
            switch (surface) {
                .command_mode => try std.testing.expect(ui.command_mode),
                .permission => try std.testing.expect(ui.permission != null and ui.provider_open),
                .stop => try std.testing.expect(ui.stop_open),
                .secret => {
                    try std.testing.expect(ui.secret_mode);
                    try std.testing.expectEqualStrings("fixture-key", ui.secret.value().?);
                },
                .quarantine => try std.testing.expect(ui.secret_quarantine),
                .callback_quarantine => try std.testing.expect(ui.codex_quarantine),
            }
        }
    }
}
test "Ctrl+D deletes forward in ordinary input and does nothing at the end" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("abc\x04", sink);
    try std.testing.expectEqualStrings("abc", ui.editor.bytes.items);
    try std.testing.expectEqual(@as(usize, 3), ui.editor.cursor);
    try std.testing.expect(!ui.exitAuthorized());
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "again to exit") == null);
    try ui.parser.feed("\x1b[D\x1b[D\x04", sink);
    try std.testing.expectEqualStrings("ac", ui.editor.bytes.items);
    try std.testing.expectEqual(@as(usize, 1), ui.editor.cursor);
    try std.testing.expect(!ui.exitAuthorized());
}
test "Ctrl+D busy SSH detach requires a fresh hint and a second manual key within one second" {
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .busy = true } };
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var ui = remoteUi(&fake, &bridge, &cancel);
    defer ui.deinit();
    var terminal = ui.terminal.*;
    ui.terminal = &terminal;
    ui.busy = true;
    try ui.feedInput("\x04\x04"); // Ordinary daemon TUI, not embedded SSH.
    try std.testing.expect(ui.disconnect == null and !ui.exitAuthorized());
    terminal.remote = true;
    try ui.feedInput("\x04\x04");
    try std.testing.expect(ui.disconnect != null and !ui.exitAuthorized());
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, disconnect_hint) != null);
    ui.didWriteFrame(ui.frame.len - 1);
    try ui.feedInput("\x04");
    try std.testing.expect(!ui.exitAuthorized());
    ui.didWriteFrame(1);
    try std.testing.expect(ui.disconnect.?.shown);
    try ui.feedInput("\x1b[D"); // Even a cursor key in an empty editor disarms.
    try std.testing.expect(ui.disconnect == null);
    try ui.feedInput("\x04");
    try ui.draw();
    ui.didWriteFrame(ui.frame.len);
    ui.clock_ms += 1000;
    try ui.feedInput("\x04"); // Deadline expired: starts a new confirmation.
    try std.testing.expect(!ui.exitAuthorized() and !ui.disconnect.?.shown);
    try ui.feedInput("\x1b[200~\x1b[201~\x04");
    try std.testing.expect(ui.disconnect == null and !ui.exitAuthorized());
    try ui.feedInput("\x04");
    try ui.draw();
    ui.didWriteFrame(ui.frame.len);
    ui.clock_ms += 999;
    try ui.feedInput("\x04");
    try std.testing.expect(ui.exitAuthorized() and ui.busy and !cancel.isRequested());
}
