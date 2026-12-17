test "resolved route without credentials shows only login even with a hidden model ID" {
    var fixture: SelectionFixture = .{ .name = "", .model_providers = &.{}, .settings_notice = .init(.login_required, "History loaded. Use /login to sign in.") };
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    ui.observeAdvisories();
    try std.testing.expectEqualStrings("Use /login to sign in to the selected provider.", try ui.hint(arena.allocator(), ui.connection.current()));
    try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);
    try ui.parser.feed("hello\r", .{ .context = &ui, .emit_fn = Ui.key });
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
    try std.testing.expectEqual(NoticeLevel.failure, ui.records.items[0].notice_level);
    try std.testing.expectEqualStrings("Use /login to sign in to the selected provider.", ui.records.items[0].body.items);
    try std.testing.expectEqualStrings("", try ui.hint(arena.allocator(), ui.connection.current()));
    fixture.name = "stale-id";
    fixture.settings_notice = .init(.model_unavailable, "History loaded. Saved model unavailable. Choose another with /model.");
    try std.testing.expectEqualStrings("Model unavailable. Choose another with /model.", try ui.hint(arena.allocator(), ui.connection.current()));
}
test "unselected startup prompts login and model with no placeholder ID or budget" {
    const owner_default: Connection.State = .{ .runtime = null, .model = "fixture/hidden", .base_url = "" };
    try std.testing.expect(@TypeOf(owner_default.model_providers) == []const ModelProvider);
    try std.testing.expectEqual(@as(usize, 0), owner_default.model_providers.len);
    try text.initLocale();
    var fixture: SelectionFixture = .{ .name = "", .model_providers = &.{}, .settings_notice = .init(.capability_pending, "Thinking setting not applied") };
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "/login, then /model") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "deepseek-flash") == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "?%") == null);
    testAcknowledgeFullFrame(&ui);
    ui.openModelPicker();
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "Use /login first") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "fixture-next") == null);
    testAcknowledgeFullFrame(&ui);
    try ui.modelKey(.enter);
    try std.testing.expect(ui.model_picker != null);
    try std.testing.expectEqual(@as(usize, 0), fixture.selections);
}
test "model selection and late default completion flash the actual logical level" {
    try text.initLocale();
    var fixture: SelectionFixture = .{ .available = true, .effort = .medium };
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    ui.clock_ms = 123;
    try ui.selectModel("fixture-next");
    try std.testing.expectEqual(shared.ReasoningEffort.medium, ui.effort_flash.?.level);
    try std.testing.expectEqual(@as(u64, 5123), ui.effort_flash.?.until_ms);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expect(screen.visible("Thinking: medium") and screen.visible("fixture-next@?   2% > "));
    testAcknowledgeFullFrame(&ui);
    fixture.effort = .unspecified;
    fixture.levels = .{};
    fixture.pending_default = .high;
    try ui.selectModel("fixture-late");
    try std.testing.expect(ui.effort_flash == null);
    fixture.metadata_effort = .low; // The actual supported level can differ from the requested default.
    fixture.metadata_changed = true;
    ui.connection.poll_models_fn = SelectionFixture.pollMetadata;
    ui.clock_ms = 200;
    ui.pollMetadata();
    try std.testing.expectEqual(shared.ReasoningEffort.low, ui.effort_flash.?.level);
    try std.testing.expectEqual(@as(u64, 5200), ui.effort_flash.?.until_ms);
    try ui.draw();
    try std.testing.expectEqual(shared.ReasoningEffort.low, ui.display.reasoning_effort);
    try screen.replay(ui.frame);
    try std.testing.expect(screen.visible("Thinking: low") and screen.visible("fixture-late@?   2% > "));
    testAcknowledgeFullFrame(&ui);
    ui.clock_ms = 5199;
    ui.pollMetadata(); // No changed metadata must not restart the deadline.
    fixture.metadata_changed = true;
    ui.pollMetadata(); // Even a changed poll without a pending transition must not restart it.
    try ui.draw();
    try std.testing.expectEqual(@as(u64, 5200), ui.effort_flash.?.until_ms);
    try screen.replay(ui.frame);
    try std.testing.expect(screen.visible("Thinking: low") and screen.visible("fixture-late@?   2% > "));
    testAcknowledgeFullFrame(&ui);
    ui.clock_ms = 5200;
    ui.expireEffortFlash();
    try std.testing.expect(ui.effort_flash == null);
}
test "pending default thinking is explicit and never claims an effective wire option" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var fixture: SelectionFixture = .{ .effort = .unspecified };
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    var state = fixture.connection().current();
    state.runtime = @ptrFromInt(@alignOf(r.Runtime)); // Hint reads no Runtime memory.
    state.pending_default_effort = .medium;
    const hint_line = try ui.hint(std.testing.allocator, state);
    defer std.testing.allocator.free(hint_line);
    try std.testing.expect(std.mem.find(u8, hint_line, "Default thinking: medium") != null);
    try std.testing.expect(std.mem.find(u8, hint_line, "(pending)") != null);
    try std.testing.expectEqual(shared.ReasoningEffort.unspecified, state.reasoning_effort);
}
test "flat logged model list directly shows models and requires exact ACK" {
    try text.initLocale();
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    const profiles = [_]core_config.Model{
        .{ .name = "opencode-go/go-id", .context_tokens = 1000000 },
        .{ .name = "proxy/org/model", .context_tokens = 65536 },
        .{ .name = "not-logged/hidden-id", .context_tokens = 65536 },
    };
    const providers = [_]ModelProvider{ .{ .name = "opencode-go" }, .{ .name = "proxy", .allow_custom = true } };
    var fixture: SelectionFixture = .{ .name = "opencode-go/go-id", .profiles_override = &profiles, .model_providers = &providers };
    defer fixture.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    ui.connection = fixture.connection();
    ui.openModelPicker();
    try ui.modelKey(.enter);
    try std.testing.expectEqual(@as(usize, 0), fixture.selections);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "Search> ") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "Provider> ") == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "go-id") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "proxy/org/model") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "hidden-id") == null);
    testAcknowledgeFullFrame(&ui);
    try ui.modelKey(.left);
    try std.testing.expect(ui.model_picker == null and ui.commandMenuVisible());
    ui.openModelPicker();
    try ui.modelKey(.down);
    try ui.draw();
    try ui.modelKey(.enter); // A partial frame must not authorize the new row.
    try std.testing.expectEqual(@as(usize, 0), fixture.selections);
    testAcknowledgeFullFrame(&ui);
    try ui.modelKey(.enter);
    try std.testing.expectEqual(@as(usize, 1), fixture.selections);
    try std.testing.expectEqualStrings("proxy/org/model", fixture.name);
}
test "flat model confirmation rejects credential list replacement after ACK" {
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    const profiles = [_]core_config.Model{
        .{ .name = "first/model", .context_tokens = 65536 },
        .{ .name = "replacement/model", .context_tokens = 65536 },
    };
    var fixture: SelectionFixture = .{ .name = "first/model", .profiles_override = &profiles, .model_providers = &.{.{ .name = "first" }} };
    defer fixture.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    ui.connection = fixture.connection();
    ui.openModelPicker();
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    fixture.model_providers = &.{.{ .name = "replacement" }};
    try ui.modelKey(.enter);
    try std.testing.expectEqual(@as(usize, 0), fixture.selections);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.modelKey(.enter);
    try std.testing.expectEqualStrings("replacement/model", fixture.name);
}
test "model picker rejects disabled unknown protocol even after frame acknowledgement" {
    try text.initLocale();
    var fixture: SelectionFixture = .{ .disabled_models = &.{true} };
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    ui.size = .{ .columns = 100, .rows = 24 };
    ui.openModelPicker();
    try ui.modelKey(.down);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "API protocol unknown") != null);
    testAcknowledgeFullFrame(&ui);
    try ui.modelKey(.enter);
    try std.testing.expectEqual(@as(usize, 0), fixture.selections);
    try std.testing.expect(ui.model_picker != null);
    // Disabling a row after its acknowledged frame is also checked at Enter.
    fixture.disabled_models = &.{};
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    fixture.disabled_models = &.{true};
    try ui.modelKey(.enter);
    try std.testing.expectEqual(@as(usize, 0), fixture.selections);
}
test "model option parsing separates refresh from literal selectors without guessing unknown options" {
    var fixture: SelectionFixture = .{};
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    ui.connection.refresh_models_fn = SelectionFixture.refreshMetadata;
    try ui.feedInput("/model    --refresh\r");
    // Literal tab from the editor; physical Tab remains a completion key.
    try typeDraft(&ui, "/model\t \t--refresh \t");
    try ui.feedInput("\r");
    for ([_][]const u8{ "/model -refresh\r", "/model   --unknown\r", "/model --refresh extra\r" }) |invalid| {
        try ui.feedInput(invalid);
        try std.testing.expect(std.mem.startsWith(u8, ui.notice.text, "Usage: /model"));
    }
    try std.testing.expectEqual(@as(usize, 2), fixture.refreshes);
    try std.testing.expectEqual(@as(usize, 0), fixture.selections);
    for ([_][]const u8{ "model-v2", "provider/-raw", "-family/nested/id" }, 1..) |selector, count| {
        try ui.feedInput("/model ");
        try ui.feedInput(selector);
        try ui.feedInput("\r");
        try std.testing.expectEqual(count, fixture.selections);
        try std.testing.expectEqualStrings(selector, fixture.name);
    }
    try std.testing.expect(ui.input_history.entries.items.len == 0 and fixture.refreshes == 2);
}

test "metadata refresh command excludes paste and revokes picker confirmation after catalog changes" {
    try text.initLocale();
    var fixture: SelectionFixture = .{};
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    ui.connection.refresh_models_fn = SelectionFixture.refreshMetadata;
    ui.connection.poll_models_fn = SelectionFixture.pollMetadata;
    const sink: input.Sink = .{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("/model --refresh\r", sink);
    try std.testing.expectEqual(@as(usize, 1), fixture.refreshes);
    try std.testing.expectEqual(@as(usize, 0), fixture.selections);
    try std.testing.expectEqual(@as(usize, 0), ui.input_history.entries.items.len);
    try ui.parser.feed("\x1b[200~/model --refresh\x1b[201~\r", sink);
    try std.testing.expectEqual(@as(usize, 1), fixture.refreshes);
    ui.openModelPicker();
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    fixture.metadata_changed = true;
    ui.pollMetadata();
    try ui.parser.feed("\r", sink);
    try std.testing.expectEqual(@as(usize, 0), fixture.selections);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r", sink);
    try std.testing.expectEqual(@as(usize, 1), fixture.selections);
}
test "green checked candidates preserve full multibyte IDs and configured label spacing" {
    const a = std.testing.allocator;
    try text.initLocale();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const name = try a.alloc(u8, 510);
    defer a.free(name);
    for (0..170) |i| @memcpy(name[i * 3 ..][0..3], "模");
    const value = try std.fmt.allocPrint(a, "> ✓ {s}", .{name});
    defer a.free(value);
    try putCandidateLine(&out.writer, a, 1, value, 400, theme.selection, true, null);
    try std.testing.expect(std.mem.find(u8, out.written(), name) != null);
    try std.testing.expect(std.mem.find(u8, out.written(), theme.success ++ "✓" ++ theme.selection) != null);
    var cancel: p.Cancellation = .{};
    var bridge = bridge_module.Bridge.init(a, std.testing.io, &cancel);
    defer bridge.deinit();
    var fixture: SelectionFixture = .{ .provider_hint = .deepseek, .configured_providers = 1 };
    defer fixture.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    ui.connection = fixture.connection();
    ui.openProviderPicker();
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, theme.success ++ "✓" ++ theme.selection ++ " DeepSeek") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "configured locally") == null);
}
test "Suggestion model uses its own candidates callback and current-task reset with fresh ACK and preserved draft" {
    try text.initLocale();
    const models = [_]core_config.Model{.{ .name = "login/follow-up", .context_tokens = 16384 }};
    var fixture: ImageModelFixture = .{};
    fixture.state.suggestion_models = &models;
    fixture.state.image_enabled = true;
    fixture.state.image_model = ImageModelFixture.profiles[0].name;
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    _ = try ui.editor.insert("parent draft");
    ui.editor.cursor = 3;
    ui.openSettingsMenu();
    ui.settings_menu.selected = 5;
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.enter);
    try std.testing.expect(ui.settings_model_picker == .suggestion and ui.settings_menu.selected == 0);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "Use current task model") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "login/follow-up") != null);
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\x1b[200~FOLLOW\x1b[201~ignored\x15\r");
    try std.testing.expectEqualStrings("FOLLOW", ui.editor.bytes.items);
    try ui.feedInput("\r"); // Search has not been painted.
    try std.testing.expectEqual(@as(usize, 0), fixture.suggestion_calls);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    fixture.state.suggestion_models = &.{};
    try ui.settingsKey(.enter); // The acknowledged catalog is no longer current.
    try std.testing.expectEqual(@as(usize, 0), fixture.suggestion_calls);
    fixture.state.suggestion_models = &models;
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.enter);
    try std.testing.expectEqualStrings(models[0].name, fixture.state.suggestion_model.?);
    try std.testing.expectEqual(@as(usize, 1), fixture.suggestion_calls);
    try std.testing.expectEqualStrings("parent draft", ui.editor.bytes.items);
    try std.testing.expectEqual(@as(usize, 3), ui.editor.cursor);
    try std.testing.expect(ui.settings_menu.selected == 5 and ui.settings_model_picker == .none);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.enter);
    try std.testing.expectEqual(@as(usize, 1), ui.settings_menu.selected);
    try ui.settingsKey(.{ .text = .{ .value = "current task", .pasted = false } });
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.enter);
    try std.testing.expect(fixture.state.suggestion_model == null and fixture.suggestion_calls == 2);
    try std.testing.expectEqual(@as(usize, 0), fixture.calls);
    try std.testing.expectEqualStrings("login/deepseek-flash", fixture.state.image_model.?);
    try std.testing.expectEqualStrings("primary", fixture.state.model);

    var actions: FakeAsync = .{};
    defer actions.deinit();
    ui.connection.async_actions = actions.channel();
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.enter);
    try ui.settingsKey(.down);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.enter);
    try std.testing.expect(actions.requests[0].?.action == .suggestion_model);
    try std.testing.expectEqualStrings(models[0].name, actions.requests[0].?.action.suggestion_model.model);
    try ui.settingsKey(.left); // A late save receipt cannot take this editor back.
    actions.complete(.none, null, false);
    ui.pumpAsync();
    try std.testing.expect(ui.settings_menu.selected == 5 and ui.settings_model_picker == .none);
    try std.testing.expectEqualStrings("parent draft", ui.editor.bytes.items);
    try std.testing.expectEqual(@as(usize, 2), fixture.suggestion_calls);
}

test "Image settings default Off isolated callbacks search Back and explicit Off" {
    try text.initLocale();
    var fixture: ImageModelFixture = .{};
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    const sink: input.Sink = .{ .context = &ui, .emit_fn = Ui.key };
    try std.testing.expect(!fixture.state.image_enabled);
    try std.testing.expect((Connection.State{ .runtime = null, .model = "", .base_url = "" }).image_models.len == 0);
    ui.openSettingsMenu();
    ui.settings_menu.selected = 3;
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r\r", sink);
    try std.testing.expect(ui.settings_model_picker == .image and ui.settings_menu.selected == 0);
    try std.testing.expectEqual(@as(usize, 0), fixture.calls);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "login/deepseek-flash") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "unlogged/deepseek-flash") == null);
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("no-match", sink);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "No matching models") != null);
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r", sink);
    try std.testing.expectEqual(@as(usize, 0), fixture.calls);
    try Ui.key(&ui, .clear);
    try ui.parser.feed("FLASH login", sink);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r\r", sink);
    try std.testing.expectEqual(@as(usize, 1), fixture.calls);
    try std.testing.expect(fixture.state.image_enabled and ui.settings_model_picker != .image and ui.settings_menu.selected == 3);
    try std.testing.expectEqual(@as(usize, 0), ui.editor.bytes.items.len);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r", sink);
    try std.testing.expect(ui.settings_model_picker == .image and ui.settings_menu.selected == 1);
    try ui.parser.feed("\x1b[A", sink);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r", sink);
    try std.testing.expect(!fixture.state.image_enabled and ui.settings_menu.selected == 3);
    try std.testing.expectEqual(@as(usize, 2), fixture.calls);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\rquery\x1b[D\r", sink); // Root open discards the entire tail.
    try std.testing.expect(ui.settings_model_picker == .image and ui.editor.bytes.items.len == 0);
    try ui.parser.feed("query\x1b[D\r", sink);
    try std.testing.expect(ui.settings_model_picker != .image and ui.settings_menu.selected == 3 and ui.editor.bytes.items.len == 0);
}

test "welcome identifies an unavailable default when another model can be selected" {
    var fixture: SelectionFixture = .{ .name = "", .settings_notice = .init(.model_unavailable, "Unavailable") };
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    ui.welcome_enabled = true;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("Model unavailable. Choose another with /model.", try ui.hint(arena.allocator(), ui.connection.current()));
    fixture.model_providers = &.{};
    try std.testing.expectEqualStrings("Start with /login, then /model", try ui.hint(arena.allocator(), ui.connection.current()));
}
