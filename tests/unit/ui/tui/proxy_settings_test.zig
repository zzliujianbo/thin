test "proxy picker owns its query while the parent submenu stays marked" {
    try text.initLocale();
    const models = [_]core_config.Model{
        .{ .name = "fixture/one", .context_tokens = 32768 },
        .{ .name = "fixture/two", .context_tokens = 32768 },
    };
    var fixture: SelectionFixture = .{ .profiles_override = &models, .proxy_configured = true, .proxy_address = "10.0.0.1", .proxy_port = 8080 };
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    ui.openSettingsMenu();
    ui.settings_menu.selected = 4;
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.enter);
    try ui.settingsKey(.down);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    // Models opens the picker while the parent marker stays set.
    try ui.settingsKey(.enter);
    try std.testing.expect(ui.proxy_open and ui.proxy_sub_open and !ui.proxy_address_open);
    // The query reaches the picker editor and filters its rows.
    try ui.settingsKey(.{ .text = .{ .value = "two", .pasted = false } });
    try std.testing.expectEqualStrings("two", ui.editor.bytes.items);
    try std.testing.expect(ui.proxy_open and ui.proxy_sub_open);
    try std.testing.expectEqual(@as(usize, 1), proxy_picker_module.count(SelectionFixture.current(&fixture).models, SelectionFixture.current(&fixture).model_providers, ui.editor.bytes.items));
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "[ ] fixture/two") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "fixture/one") == null);
    testAcknowledgeFullFrame(&ui);
    // A complete ACKed Enter toggles the filtered row instead of Address.
    try ui.settingsKey(.enter);
    try std.testing.expectEqual(@as(usize, 1), fixture.proxy_saves);
    try std.testing.expectEqualStrings("fixture/two", fixture.proxy_last.?);
    try std.testing.expect(fixture.proxy_last_enabled);
    try std.testing.expectEqual(@as(usize, 0), fixture.proxy_address_saves);
    try std.testing.expect(ui.proxy_open and !ui.proxy_address_open);
    try std.testing.expectEqualStrings("two", ui.editor.bytes.items);
    try std.testing.expect(publishedNotice(&ui, "Saved proxy models"));
    // Esc still returns to the parent Models row, keeping the submenu.
    try ui.settingsKey(.escape);
    try std.testing.expect(!ui.proxy_open and ui.proxy_sub_open and !ui.proxy_address_open and ui.settings_open);
    try std.testing.expectEqual(@as(usize, 1), ui.settings_menu.selected);
}
test "settings proxy submenu reports a missing endpoint instead of stalling" {
    try text.initLocale();
    const models = [_]core_config.Model{.{ .name = "fixture/one", .context_tokens = 32768 }};
    var fixture: SelectionFixture = .{ .profiles_override = &models };
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    ui.openSettingsMenu();
    ui.settings_menu.selected = 4;
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.enter);
    try std.testing.expect(ui.proxy_sub_open and !ui.proxy_open);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "Not configured") != null);
    testAcknowledgeFullFrame(&ui);
    // Models opens without an endpoint and states the blocker up front.
    try ui.parser.feed("\x1b[B", input.Sink{ .context = &ui, .emit_fn = Ui.key });
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.enter);
    try std.testing.expect(ui.proxy_open);
    try ui.draw();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, ui.frame, "Set Proxy → Address first. Esc goes back."));
    try std.testing.expect(std.mem.find(u8, ui.frame, "Enter toggle") == null);
    testAcknowledgeFullFrame(&ui);
    // An acknowledged Enter still refuses to guess an endpoint or save a model.
    try ui.settingsKey(.enter);
    try std.testing.expectEqual(@as(usize, 0), fixture.proxy_saves);
    try std.testing.expectEqual(@as(usize, 0), fixture.proxy_address_saves);
    try std.testing.expect(ui.displayed_menu.settings.proxy == null and ui.proxy_open);
    // Address opens with an empty prefill and an invalid value never lands.
    try ui.settingsKey(.escape);
    try ui.settingsKey(.up);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.enter);
    try std.testing.expect(ui.proxy_address_open and ui.proxy_sub_open and !ui.proxy_open);
    try std.testing.expectEqualStrings("", ui.editor.bytes.items);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "Address> ") != null);
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.{ .text = .{ .value = "fixture", .pasted = false } });
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.enter);
    try std.testing.expectEqual(@as(usize, 0), fixture.proxy_address_saves);
    try std.testing.expect(std.mem.find(u8, ui.notice.text, "Invalid proxy address") != null);
    try std.testing.expect(ui.proxy_address_open and !fixture.proxy_configured);
    try std.testing.expect(ui.input_history.entries.items.len == 0);
    // The owner guard also refuses directly once settings became unavailable.
    const saves = fixture.proxy_address_saves;
    ui.saveProxyAddress(.{ .runtime = null, .model = "", .base_url = "", .global_settings_available = false });
    try std.testing.expectEqual(saves, fixture.proxy_address_saves);
    try std.testing.expect(std.mem.find(u8, ui.notice.text, "Global settings unavailable") != null);
    try std.testing.expect(ui.proxy_address_open);
}
test "proxy address enables model toggles and empty removes proxy configuration" {
    try text.initLocale();
    const models = [_]core_config.Model{.{ .name = "fixture/one", .context_tokens = 32768 }};
    var fixture: SelectionFixture = .{ .profiles_override = &models };
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    ui.openSettingsMenu();
    ui.settings_menu.selected = 4;
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    // Proxy -> Address, prefilled empty when nothing is set.
    try ui.settingsKey(.enter);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.enter);
    try std.testing.expect(ui.proxy_address_open and ui.editor.bytes.items.len == 0);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("127.0.0.1:8888", input.Sink{ .context = &ui, .emit_fn = Ui.key });
    try std.testing.expectEqual(@as(usize, 0), fixture.proxy_address_saves);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.enter);
    try std.testing.expectEqual(@as(usize, 1), fixture.proxy_address_saves);
    try std.testing.expectEqualStrings("127.0.0.1:8888", fixture.proxy_endpoint[0..fixture.proxy_endpoint_len]);
    try std.testing.expectEqualStrings("127.0.0.1", fixture.proxy_address.?);
    try std.testing.expectEqual(@as(u16, 8888), fixture.proxy_port);
    try std.testing.expect(fixture.proxy_configured);
    // A saved address returns to the second level, never to the editor.
    try std.testing.expect(!ui.proxy_address_open and ui.proxy_sub_open and !ui.proxy_open);
    try std.testing.expectEqual(@as(usize, 0), ui.settings_menu.selected);
    try std.testing.expect(publishedNotice(&ui, "Saved proxy address"));
    try std.testing.expect(publishedNotice(&ui, "new session"));
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "127.0.0.1:8888") != null);
    testAcknowledgeFullFrame(&ui);
    // Models now accepts one acknowledged toggle.
    try ui.settingsKey(.down);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.enter);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.enter);
    try std.testing.expectEqual(@as(usize, 1), fixture.proxy_saves);
    try std.testing.expectEqualStrings("fixture/one", fixture.proxy_last.?);
    try std.testing.expectEqual(@as(usize, 1), fixture.proxy_len);
    // Changing the address keeps the existing members.
    try ui.settingsKey(.escape);
    try ui.settingsKey(.up);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.enter);
    try std.testing.expectEqualStrings("127.0.0.1:8888", ui.editor.bytes.items);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.clear);
    try ui.settingsKey(.{ .text = .{ .value = "10.0.0.1:3128", .pasted = false } });
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.enter);
    try std.testing.expectEqual(@as(usize, 2), fixture.proxy_address_saves);
    try std.testing.expectEqualStrings("10.0.0.1", fixture.proxy_address.?);
    try std.testing.expectEqual(@as(u16, 3128), fixture.proxy_port);
    try std.testing.expectEqual(@as(usize, 1), fixture.proxy_len);
    // Empty input removes the whole proxy through the same callback, dropping
    // the member list as the backend does; nothing survives the disable.
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.enter);
    try std.testing.expect(ui.proxy_address_open);
    try std.testing.expectEqualStrings("10.0.0.1:3128", ui.editor.bytes.items);
    try ui.settingsKey(.clear);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.enter);
    try std.testing.expectEqual(@as(usize, 3), fixture.proxy_address_saves);
    try std.testing.expectEqual(@as(usize, 0), fixture.proxy_endpoint_len);
    try std.testing.expect(fixture.proxy_address == null and fixture.proxy_port == 0);
    try std.testing.expect(!fixture.proxy_configured);
    try std.testing.expectEqual(@as(usize, 0), fixture.proxy_len);
    try std.testing.expectEqual(@as(usize, 0), SelectionFixture.current(&fixture).proxy_models.len);
    try std.testing.expectEqual(@as(usize, 1), fixture.proxy_saves);
    try std.testing.expect(publishedNotice(&ui, "new sessions use system settings"));
    try std.testing.expect(!ui.proxy_address_open and ui.proxy_sub_open);
}
test "proxy address saves only when the endpoint fits the reserved columns" {
    try text.initLocale();
    const models = [_]core_config.Model{.{ .name = "fixture/one", .context_tokens = 32768 }};
    var fixture: SelectionFixture = .{ .profiles_override = &models };
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    ui.openSettingsMenu();
    ui.settings_menu.selected = 4;
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.enter);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.enter);
    try std.testing.expect(ui.proxy_address_open);
    // 63+1+2 host plus ":8888" is 71 bytes; with the 9-byte prompt it needs
    // exactly the 80 reserved columns of an 81-column terminal.
    const endpoint = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.aa:8888";
    try std.testing.expectEqual(@as(usize, 71), endpoint.len);
    try ui.parser.feed(endpoint, input.Sink{ .context = &ui, .emit_fn = Ui.key });
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    // At 80 columns the row keeps one spare column, so the text is not fully
    // visible: the save is refused with a reason instead of silently failing.
    try ui.settingsKey(.enter);
    try std.testing.expectEqual(@as(usize, 0), fixture.proxy_address_saves);
    try std.testing.expect(std.mem.find(u8, ui.notice.text, "Widen window") != null);
    try std.testing.expect(ui.proxy_address_open);
    // One wider column authorizes the same text after a fresh complete frame.
    ui.resize(.{ .columns = 81, .rows = 24 });
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.enter);
    try std.testing.expectEqual(@as(usize, 1), fixture.proxy_address_saves);
    try std.testing.expectEqualStrings(endpoint, fixture.proxy_endpoint[0..fixture.proxy_endpoint_len]);
    try std.testing.expectEqual(@as(usize, 66), fixture.proxy_address.?.len);
    try std.testing.expectEqual(@as(u16, 8888), fixture.proxy_port);
    try std.testing.expect(!ui.proxy_address_open and ui.proxy_sub_open);
}
test "proxy address refuses invalid, canceled, pasted and unacknowledged saves" {
    try text.initLocale();
    const models = [_]core_config.Model{.{ .name = "fixture/one", .context_tokens = 32768 }};
    var fixture: SelectionFixture = .{ .profiles_override = &models, .proxy_configured = true, .proxy_address = "10.0.0.1", .proxy_port = 8080 };
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    ui.openSettingsMenu();
    ui.settings_menu.selected = 4;
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.enter);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.enter);
    try std.testing.expect(ui.proxy_address_open);
    try std.testing.expectEqualStrings("10.0.0.1:8080", ui.editor.bytes.items);
    // An invalid endpoint is refused explicitly and never lands.
    try ui.settingsKey(.clear);
    try ui.settingsKey(.{ .text = .{ .value = "10.0.0.1:0", .pasted = false } });
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.enter);
    try std.testing.expectEqual(@as(usize, 0), fixture.proxy_address_saves);
    try std.testing.expect(std.mem.find(u8, ui.notice.text, "Invalid proxy address") != null);
    try std.testing.expectEqualStrings("10.0.0.1", fixture.proxy_address.?);
    try std.testing.expect(ui.proxy_address_open);
    // Esc cancels without writing and the saved endpoint is still shown.
    try ui.settingsKey(.escape);
    try std.testing.expect(!ui.proxy_address_open and ui.proxy_sub_open);
    try std.testing.expectEqual(@as(usize, 0), fixture.proxy_address_saves);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "10.0.0.1:8080") != null);
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.enter);
    try std.testing.expectEqualStrings("10.0.0.1:8080", ui.editor.bytes.items);
    // Text and Enter in one read batch cannot save: the edit revoked the ACK.
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("9\r", input.Sink{ .context = &ui, .emit_fn = Ui.key });
    try std.testing.expectEqual(@as(usize, 0), fixture.proxy_address_saves);
    try std.testing.expect(ui.proxy_address_open);
    // Pasting only edits the buffer; the same batch Enter is refused too.
    try ui.settingsKey(.clear);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    // A dropped control cannot join two address fragments into a saveable endpoint.
    try ui.feedInput("\x1b[200~10.0.0.\x079:3128\x1b[201~");
    try std.testing.expect(ui.editor.paste_lossy);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\r");
    try std.testing.expect(ui.proxy_address_open and fixture.proxy_address_saves == 0);
    try ui.feedInput("\x15\x1b[200~10.0.0.9:3128\x1b[201~\x1b[D\x03\x15ignored\r");
    try std.testing.expectEqualStrings("10.0.0.9:3128", ui.editor.bytes.items);
    try std.testing.expectEqual(@as(usize, 0), fixture.proxy_address_saves);
    try std.testing.expect(std.mem.find(u8, ui.notice.text, "Review the full address") != null);
    try std.testing.expect(ui.proxy_address_open);
    // An owner save failure keeps the previous endpoint and consumes the ACK.
    // The paste batch taints Enter for the rest of its read, so the attempt
    // arrives as a fresh read of its own after a complete frame.
    fixture.proxy_address_fail = true;
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r", input.Sink{ .context = &ui, .emit_fn = Ui.key });
    try std.testing.expectEqual(@as(usize, 1), fixture.proxy_address_saves);
    try std.testing.expectEqualStrings("10.0.0.1", fixture.proxy_address.?);
    try std.testing.expectEqual(@as(u16, 8080), fixture.proxy_port);
    try std.testing.expect(std.mem.find(u8, ui.notice.text, "TestSelectionFailure") != null);
    try std.testing.expect(ui.proxy_address_open);
    try ui.settingsKey(.enter);
    try std.testing.expectEqual(@as(usize, 1), fixture.proxy_address_saves);
    fixture.proxy_address_fail = false;
    // A fresh complete frame after the same edit does save it, and the retry
    // is again a new read rather than a byte of the previous one.
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r", input.Sink{ .context = &ui, .emit_fn = Ui.key });
    try std.testing.expectEqual(@as(usize, 2), fixture.proxy_address_saves);
    try std.testing.expectEqualStrings("10.0.0.9", fixture.proxy_address.?);
    try std.testing.expectEqual(@as(u16, 3128), fixture.proxy_port);
    try std.testing.expect(!ui.proxy_address_open and ui.proxy_sub_open);
}
test "remote history replay seeds input history without touching the editor" {
    try text.initLocale();
    const a = std.testing.allocator;
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .control_epoch = 5 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    try typeDraft(&ui, "my draft");
    fake.item = try session_client.ownEvent(a, 5, .{ .user_committed = .{ .id = 1, .text = "first" } });
    fake.item.?.history_replay = true;
    fake.item.?.history_reset = true;
    try ui.pumpRemote();
    try drainBridge(&ui);
    try std.testing.expectEqual(@as(usize, 1), ui.input_history.entries.items.len);
    try std.testing.expectEqualStrings("first", ui.input_history.entries.items[0]);
    try std.testing.expectEqualStrings("my draft", ui.editor.bytes.items);
    fake.item = try session_client.ownEvent(a, 5, .{ .user_committed = .{ .id = 2, .text = "second" } });
    fake.item.?.history_replay = true;
    try ui.pumpRemote();
    try drainBridge(&ui);
    try std.testing.expectEqual(@as(usize, 2), ui.input_history.entries.items.len);
    try std.testing.expectEqualStrings("second", ui.input_history.entries.items[1]);
    // Live and queued events carry no replay marker and never duplicate history.
    fake.item = try session_client.ownEvent(a, 5, .{ .user_committed = .{ .id = 3, .text = "live" } });
    try ui.pumpRemote();
    try drainBridge(&ui);
    try std.testing.expectEqual(@as(usize, 2), ui.input_history.entries.items.len);
    // Truncated, incomplete, blank and slash-replayed text is skipped.
    fake.item = try session_client.ownEvent(a, 5, .{ .user_committed = .{ .id = 4, .text = "truncated" } });
    fake.item.?.history_replay = true;
    fake.item.?.display_truncated = true;
    try ui.pumpRemote();
    try drainBridge(&ui);
    fake.item = try session_client.ownEvent(a, 5, .{ .user_committed = .{ .id = 5, .text = "incomplete" } });
    fake.item.?.history_replay = true;
    fake.item.?.canonical_complete = false;
    try ui.pumpRemote();
    try drainBridge(&ui);
    for ([_][]const u8{ "   ", "  /secret command" }) |skipped| {
        fake.item = try session_client.ownEvent(a, 5, .{ .user_committed = .{ .id = 6, .text = skipped } });
        fake.item.?.history_replay = true;
        try ui.pumpRemote();
        try drainBridge(&ui);
    }
    try std.testing.expectEqual(@as(usize, 2), ui.input_history.entries.items.len);
    // Up/Down browse the replayed prompts and restore the unsent draft.
    ui.editor.cursor = 0;
    try Ui.key(&ui, .up);
    try std.testing.expectEqualStrings("second", ui.editor.bytes.items);
    try Ui.key(&ui, .down);
    try std.testing.expectEqualStrings("my draft", ui.editor.bytes.items);
    // A stale epoch item is discarded by the poll epoch check before any reset.
    fake.snapshot.control_epoch = 6;
    fake.item = try session_client.ownEvent(a, 5, .{ .user_committed = .{ .id = 7, .text = "stale" } });
    fake.item.?.history_replay = true;
    fake.item.?.history_reset = true;
    try ui.pumpRemote();
    try drainBridge(&ui);
    try std.testing.expectEqual(@as(usize, 0), ui.input_history.entries.items.len);
}
test "remote snapshot seeds input history independently of display replay" {
    try text.initLocale();
    const a = std.testing.allocator;
    const seeded = [_][]const u8{ "checkpoint one", "checkpoint two" };
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .control_epoch = 5, .input_history = &seeded } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    try std.testing.expectEqual(@as(usize, 2), ui.input_history.entries.items.len);
    try std.testing.expectEqualStrings("checkpoint one", ui.input_history.entries.items[0]);
    // A replay of the same prompt must not duplicate the seeded entry.
    fake.item = try session_client.ownEvent(a, 5, .{ .user_committed = .{ .id = 1, .text = "checkpoint two" } });
    fake.item.?.history_replay = true;
    fake.item.?.history_reset = true;
    try ui.pumpRemote();
    try drainBridge(&ui);
    try std.testing.expectEqual(@as(usize, 2), ui.input_history.entries.items.len);
    ui.editor.cursor = 0;
    try Ui.key(&ui, .up);
    try std.testing.expectEqualStrings("checkpoint two", ui.editor.bytes.items);
}

test "remote history reset while browsing returns the unsent draft to the editor" {
    try text.initLocale();
    const a = std.testing.allocator;
    var fake = FakeRemote{ .snapshot = .{ .available = true, .attached = true, .control_epoch = 5 } };
    var harness: UiFixture = .{};
    var ui = harness.init(&fake);
    defer harness.deinit(&ui);
    for ([_][]const u8{ "old-one", "old-two" }) |message|
        ui.input_history.commit(a, try ui.input_history.prepare(a, message));
    try typeDraft(&ui, "unsent draft");
    ui.editor_pasted = true;
    // Browsing only starts at the exact raw origin, so the parked draft carries
    // cursor 0 and its pasted provenance; Up then shows the newest prompt.
    ui.editor.cursor = 0;
    try Ui.key(&ui, .up);
    try std.testing.expectEqualStrings("old-two", ui.editor.bytes.items);
    try std.testing.expect(ui.input_history.index != null and ui.history_draft != null and ui.history_draft_pasted);
    const parked = ui.history_draft.?.bytes.items.ptr;
    const parked_cursor = ui.history_draft.?.cursor;
    // A same-epoch replay reset replaces the list instead of dropping the form.
    fake.item = try session_client.ownEvent(a, 5, .{ .user_committed = .{ .id = 9, .text = "replayed" } });
    fake.item.?.history_replay = true;
    fake.item.?.history_reset = true;
    try ui.pumpRemote();
    try drainBridge(&ui);
    try std.testing.expectEqual(@as(usize, 1), ui.input_history.entries.items.len);
    try std.testing.expectEqualStrings("replayed", ui.input_history.entries.items[0]);
    try std.testing.expectEqualStrings("unsent draft", ui.editor.bytes.items);
    try std.testing.expectEqual(parked_cursor, ui.editor.cursor);
    try std.testing.expectEqual(parked, ui.editor.bytes.items.ptr); // moved owner, no copy
    try std.testing.expect(ui.editor_pasted);
    try std.testing.expect(ui.input_history.index == null and ui.history_draft == null and !ui.history_draft_pasted);
    // Down from the restored origin is not browsing: nothing is lost.
    try Ui.key(&ui, .down);
    try std.testing.expectEqualStrings("unsent draft", ui.editor.bytes.items);
    try std.testing.expectEqual(parked, ui.editor.bytes.items.ptr);
    try std.testing.expect(ui.editor_pasted and ui.history_draft == null and ui.input_history.index == null);
}
test "secret prompt masks keys shows destination and erases cancel error and paste tails" {
    try text.initLocale();
    var cancel = p.Cancellation{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var fixture = AuthFixture{ .fail = true };
    var ui = fixtureUi(&bridge, &cancel);
    ui.connection = fixture.connection();
    defer ui.deinit();
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("/login\r", sink);
    try ui.parser.feed("sk-fixture-secret", sink);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "sk-fixture-secret") == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "API key") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "http://localhost/fixture") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "fixture-model") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "*****") != null);
    try ui.parser.feed("\rsecret-error-tail", sink);
    try std.testing.expect(!ui.secret_mode and !fixture.configured);
    try std.testing.expectEqual(@as(usize, 0), ui.editor.bytes.items.len);
    for (ui.secret.bytes) |b| try std.testing.expectEqual(@as(u8, 0), b);
    try ui.parser.feed("/login\r", sink);
    try ui.parser.feed("erase\x7f\x1b[3~", sink);
    try std.testing.expectEqualStrings("era", ui.secret.value().?);
    try ui.parser.feed("\x15", sink);
    try std.testing.expectEqual(@as(usize, 0), ui.secret.len);
    try ui.parser.feed("\x1b[200~pasted\nkey\x1b[201~", sink);
    try std.testing.expect(ui.secret.failed);
    try ui.parser.feed("\r", sink);
    try std.testing.expect(ui.secret_mode);
    try ui.parser.feed("\x03trailing-key", sink);
    try ui.parser.feed("more-tail\x1b[201~\r", sink);
    try std.testing.expect(!ui.secret_mode and ui.secret_quarantine);
    try std.testing.expectEqual(@as(usize, 3), ui.records.items.len);
    try expectCommandInput(&ui.records.items[0], "/login");
    try expectNoticeRow(&ui.records.items[1], .failure, "Save credential (~/.thin/config.json): FixtureSaveFailed");
    try expectCommandInput(&ui.records.items[2], "/login");
    for ([_][]const u8{ "sk-fixture-secret", "secret-error-tail", "pasted", "trailing-key", "more-tail" }) |sensitive| {
        for (ui.records.items) |record| try std.testing.expect(std.mem.find(u8, record.body.items, sensitive) == null);
        try std.testing.expect(std.mem.find(u8, ui.frame, sensitive) == null);
    }
    try std.testing.expectEqual(@as(usize, 0), ui.input_history.entries.items.len);
    try std.testing.expectEqual(@as(usize, 0), ui.editor.bytes.items.len);
    for (ui.secret.bytes) |b| try std.testing.expectEqual(@as(u8, 0), b);
    try ui.parser.feed("\x15", sink);
    try std.testing.expect(!ui.secret_quarantine);
    try ui.parser.feed("/login\r", sink);
    try std.testing.expect(ui.secret_mode);
    try std.testing.expectEqual(@as(usize, 4), ui.records.items.len);
    try expectCommandInput(&ui.records.items[3], "/login");
    try ui.parser.feed("key\x04exit-tail", sink);
    try std.testing.expect(!ui.exitAuthorized() and !fixture.configured);
    try std.testing.expectEqual(@as(usize, 0), ui.editor.bytes.items.len);
    try std.testing.expectEqual(@as(usize, 0), ui.input_history.entries.items.len);
    try ui.parser.feed("\x1b", sink);
    try ui.parser.expireEscape(sink);
    try std.testing.expect(!ui.secret_mode and !ui.exitAuthorized());
    for (ui.secret.bytes) |b| try std.testing.expectEqual(@as(u8, 0), b);
}
