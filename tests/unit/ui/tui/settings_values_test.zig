test "settings TUI custom seconds stages equivalent milliseconds" {
    try text.initLocale();
    var fixture: PreferenceFixture = .{};
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    ui.openSettingsMenu();
    ui.settings_menu.selected = 1;
    ui.openSettingsValue(.command_timeout_ms, fixture.state);
    ui.settings_menu.selected = try customPreferenceOption(ui.settings_value_picker.?);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.enter);
    try std.testing.expect(std.mem.find(u8, ui.notice.text, "seconds") != null);
    try ui.settingsKey(.{ .text = .{ .value = "123.456", .pasted = false } });
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.enter);
    try std.testing.expectEqual(@as(usize, 0), fixture.calls);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.enter);
    try std.testing.expectEqual(@as(u32, 123456), fixture.state.limits.command_timeout_ms);
    try std.testing.expectEqual(@as(usize, 1), fixture.calls);
}
test "legacy reported usage setting adds neither a footer nor a settings choice" {
    try text.initLocale();
    var fixture: PreferenceFixture = .{};
    fixture.state.available = true;
    fixture.state.initial_context = .{ .tokens = 48_300, .limit = 100_000, .estimated = 88_600 };
    fixture.state.limits.show_reported_usage = true;
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    const sink: input.Sink = .{ .context = &ui, .emit_fn = Ui.key };
    try ui.draw();
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try screen.replay(ui.frame);
    try std.testing.expect(screen.visible("unchanged-primary@?:89%> "));
    try std.testing.expect(!screen.visible("Context:") and !screen.visible("48.3%") and !screen.visible("88.6%"));
    testAcknowledgeFullFrame(&ui);
    ui.openSettingsMenu();
    try ui.parser.feed("\x1b[A", sink); // Wrap from the first entry to the last.
    try std.testing.expectEqual(@as(usize, 6), ui.settings_menu.selected);
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expect(screen.visible("Suggestion model") and screen.visible("Display"));
    try std.testing.expect(!screen.visible("Context") and !screen.visible("Reported usage"));
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\x1b[B", sink);
    try std.testing.expectEqual(@as(usize, 0), ui.settings_menu.selected);
    try std.testing.expectEqual(@as(usize, 0), fixture.calls);
}
test "settings numeric child consumes ACK before failed save and preserves parent" {
    try text.initLocale();
    var fixture: PreferenceFixture = .{};
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    const sink: input.Sink = .{ .context = &ui, .emit_fn = Ui.key };
    ui.openSettingsMenu();
    ui.settings_menu.selected = 0;
    try ui.draw();
    try ui.parser.feed("\r", sink);
    try std.testing.expectEqual(@as(usize, 0), fixture.calls);
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r\r", sink);
    try std.testing.expectEqual(@as(usize, 1), fixture.calls);
    try std.testing.expect(!fixture.state.limits.compaction_enabled);
    ui.settings_menu.selected = 1;
    ui.openSettingsValue(.command_timeout_ms, fixture.state);
    ui.settings_menu.selected = try preferenceOption(ui.settings_value_picker.?, 60000);
    try ui.draw();
    ui.frame_offset = 1;
    try ui.parser.feed("\r", sink);
    try std.testing.expectEqual(@as(usize, 1), fixture.calls);
    testAcknowledgeFullFrame(&ui);
    const size = ui.size;
    ui.resize(.{ .columns = 8, .rows = size.rows });
    ui.resize(size);
    try ui.parser.feed("\r", sink);
    try std.testing.expectEqual(@as(usize, 1), fixture.calls);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    fixture.fail = true;
    try ui.parser.feed("\r\r", sink);
    try std.testing.expectEqual(@as(usize, 2), fixture.calls);
    try std.testing.expectEqual(@as(u32, 300000), fixture.state.limits.command_timeout_ms);
    try ui.parser.feed("\r", sink);
    try std.testing.expectEqual(@as(usize, 2), fixture.calls);
    fixture.fail = false;
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r\r\x1b[B", sink);
    try std.testing.expectEqual(@as(usize, 3), fixture.calls);
    try std.testing.expectEqual(@as(u32, 60000), fixture.state.limits.command_timeout_ms);
    try std.testing.expect(ui.settings_value_picker == null and ui.settings_menu.selected == 1 and ui.settings_open);
    try std.testing.expectEqualStrings("unchanged-primary", fixture.state.model);
}
test "settings custom request timeout stages before a second fresh ACK and preserves parent" {
    try text.initLocale();
    var fixture: PreferenceFixture = .{};
    fixture.state.limits.request_timeout_ms = 1024;
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    const sink: input.Sink = .{ .context = &ui, .emit_fn = Ui.key };
    ui.openSettingsMenu();
    ui.settings_menu.selected = 2;
    ui.openSettingsValue(.request_timeout_ms, fixture.state);
    ui.settings_menu.selected = try customPreferenceOption(ui.settings_value_picker.?);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r\r", sink);
    try std.testing.expect(ui.settings_value_picker.?.editing);
    try ui.parser.feed("\x158.192\r", sink);
    try std.testing.expect(ui.settings_value_picker.?.editing);
    try std.testing.expectEqual(@as(usize, 0), fixture.calls);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r\r", sink);
    try std.testing.expect(!ui.settings_value_picker.?.editing);
    try std.testing.expectEqual(@as(usize, 0), fixture.calls);
    try std.testing.expectEqual(@as(u32, 1024), fixture.state.limits.request_timeout_ms);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r\r", sink);
    try std.testing.expectEqual(@as(usize, 1), fixture.calls);
    try std.testing.expectEqual(@as(u32, 8192), fixture.state.limits.request_timeout_ms);
    try std.testing.expect(ui.settings_value_picker == null and ui.settings_menu.selected == 2);
    ui.openSettingsValue(.request_timeout_ms, fixture.state);
    ui.settings_menu.selected = try preferenceOption(ui.settings_value_picker.?, 300000);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r", sink);
    try std.testing.expectEqual(@as(usize, 2), fixture.calls);
    try std.testing.expectEqual(@as(u32, 300000), fixture.state.limits.request_timeout_ms);
    try std.testing.expect(ui.settings_value_picker == null and ui.settings_menu.selected == 2);
}
test "settings shared request timeout edits pasted seconds and stages and saves with separate acknowledgements" {
    try text.initLocale();
    var fixture: PreferenceFixture = .{};
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    const sink: input.Sink = .{ .context = &ui, .emit_fn = Ui.key };
    ui.openSettingsMenu();
    ui.settings_menu.selected = 2;
    ui.openSettingsValue(.request_timeout_ms, fixture.state);
    ui.settings_menu.selected = try customPreferenceOption(ui.settings_value_picker.?);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r", sink);
    // Losing a rejected character must not silently turn 1x2 into 12 seconds.
    try ui.parser.feed("\x1b[200~1x2\x1b[201~", sink);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r", sink);
    try std.testing.expect(ui.settings_value_picker.?.editing and ui.settings_value_picker.?.paste_lossy);
    try std.testing.expectEqual(@as(usize, 0), fixture.calls);
    try ui.parser.feed("\x15\x1b[200~12.34", sink);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\x1b[201~\x1b[D\x03\x159\r", sink);
    const picker = &ui.settings_value_picker.?;
    try std.testing.expect(picker.editing);
    try std.testing.expectEqualStrings("12.34", picker.input[0..picker.input_len]);
    try ui.parser.feed("\x7f5\r", sink); // This new edit still needs its own ACK.
    try std.testing.expect(picker.editing);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r\r", sink);
    try std.testing.expect(!picker.editing);
    try std.testing.expectEqual(@as(usize, 0), fixture.calls);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r", sink);
    try std.testing.expectEqual(@as(usize, 1), fixture.calls);
    try std.testing.expectEqual(@as(u32, 12350), fixture.state.limits.request_timeout_ms);
    try std.testing.expect(ui.settings_value_picker == null and ui.settings_menu.selected == 2);
}
test "settings callbacks owner publication ACK batch and cursor" {
    try text.initLocale();
    const Fixture = struct {
        state: Connection.State = .{ .runtime = null, .model = "fixture", .base_url = "" },
        calls: usize = 0,
        fail: bool = false,
        fn current(raw: *anyopaque) Connection.State {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return self.state;
        }
        fn configure(_: *anyopaque, _: []const u8) !void {}
        fn save(raw: *anyopaque, key: preference.Key, value: ?u32) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            if (self.fail) return error.SaveFailed;
            try std.testing.expectEqual(preference.Key.compaction_enabled, key);
            self.state.limits.compaction_enabled = value.? != 0;
            self.state.initial_context = .{ .tokens = 42, .limit = 100 };
        }
    };
    var fixture: Fixture = .{};
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.connection = .{ .context = &fixture, .current_fn = Fixture.current, .configure_fn = Fixture.configure, .preference_fn = Fixture.save };
    const sink: input.Sink = .{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("/settings\r\r", sink);
    try std.testing.expect(ui.settings_open);
    try std.testing.expectEqual(@as(usize, 0), fixture.calls);
    try ui.draw();
    try ui.parser.feed("\r", sink); // No complete ACK.
    ui.frame_offset = 1;
    try ui.parser.feed("\r", sink);
    try std.testing.expectEqual(@as(usize, 0), fixture.calls);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try screen.replay(ui.frame);
    try std.testing.expectEqual(@as(usize, 10), screen.col);
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\x1b[200~\r\x1b[B\x1b[201~\x03\x15\r", sink);
    try std.testing.expect(ui.settings_open and ui.settings_menu.selected == 0 and fixture.calls == 0);
    try ui.parser.feed("\r", sink); // Opening the paste revoked even an unchanged row's ACK.
    try std.testing.expectEqual(@as(usize, 0), fixture.calls);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r\r\x1b[B", sink);
    try std.testing.expectEqual(@as(usize, 1), fixture.calls);
    try std.testing.expect(!fixture.state.limits.compaction_enabled and ui.settings_menu.selected == 0);
    try std.testing.expectEqual(@as(u32, 42), ui.display.context.?.tokens);
    try ui.parser.feed("\r", sink); // The consumed ACK cannot save twice.
    try std.testing.expectEqual(@as(usize, 1), fixture.calls);
    try ui.parser.feed("\x1b[D", sink);
    try std.testing.expect(!ui.settings_open);
    try std.testing.expectEqual(command_menu_module.Command.settings, ui.command_menu.choice(ui.command_matches).?);
}
test "menus stay above composer share colors and Left returns to acknowledged parent" {
    try text.initLocale();
    var fixture: SelectionFixture = .{};
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    ui.connection.configure_provider_fn = SelectionFixture.configureProvider;
    const sink: input.Sink = .{ .context = &ui, .emit_fn = Ui.key };
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    _ = try ui.add(.assistant, "menu-prior-answer");
    try ui.parser.feed("/", sink);
    try replayToolFrame(&ui, &screen);
    try ui.parser.feed("\x1b[B\r", sink); // Move to login, but no fresh ACK yet.
    try std.testing.expect(!ui.provider_open and !ui.secret_mode);
    try std.testing.expectEqual(command_menu_module.Command.auth, ui.command_menu.choice(ui.command_matches).?);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, theme.selection ++ "> /login") != null);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    const model_row = try rowStartingWith(&screen, "  /model");
    try std.testing.expect(std.mem.startsWith(u8, &screen.grid[model_row + 1], "> /login"));
    try std.testing.expect(std.mem.startsWith(u8, &screen.grid[model_row + 2], "  /logout"));
    try std.testing.expect(std.mem.startsWith(u8, &screen.grid[model_row + 3], "  /compact"));
    try std.testing.expectEqual(@as(usize, 1), screen.count("menu-prior-answer"));
    try ui.parser.feed("\r", sink);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, theme.selection ++ ">   Current endpoint") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, theme.muted ++ "    DeepSeek") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, theme.prompt_marker ++ "Provider> " ++ theme.reset) != null);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    const endpoint_row = try rowStartingWith(&screen, ">   Current endpoint");
    try std.testing.expect(std.mem.startsWith(u8, &screen.grid[endpoint_row + 3], "    OpenCode Go"));
    try std.testing.expect(std.mem.startsWith(u8, &screen.grid[screen.row], "Provider> "));
    try ui.parser.feed("\x1b[D\r", sink);
    try std.testing.expect(!ui.provider_open and !ui.secret_mode);
    try std.testing.expectEqual(command_menu_module.Command.auth, ui.command_menu.choice(ui.command_matches).?);
    try ui.parser.feed("\x1b[A", sink); // Return from login to model.
    try replayToolFrame(&ui, &screen);
    try ui.parser.feed("\r", sink);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, theme.success ++ "✓" ++ theme.selection ++ " fixture/fixture-old") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, theme.muted ++ "    fixture/fixture-next") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, theme.prompt_marker ++ "Search> " ++ theme.reset) != null);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    const selected_model_row = try rowStartingWith(&screen, "> ~ fixture/fixture-old");
    try std.testing.expect(std.mem.startsWith(u8, &screen.grid[selected_model_row + 1], "    fixture/fixture-next"));
    try std.testing.expect(std.mem.startsWith(u8, &screen.grid[screen.row], "Search> "));
    try ui.parser.feed("\t\x1b[5~\x1b[6~", sink);
    try std.testing.expectEqual(@as(usize, 0), ui.model_picker.?.selected);
    try std.testing.expectEqualStrings("", ui.model_picker.?.query.bytes.items);
    try ui.parser.feed("\x1b[D", sink);
    try std.testing.expect(ui.model_picker == null and ui.commandMenuVisible());
    try std.testing.expectEqual(command_menu_module.Command.model, ui.command_menu.choice(ui.command_matches).?);
    try std.testing.expectEqual(@as(usize, 0), fixture.selections);
}
test "model popup shows at most ten bottom rows and keeps the selected item visible" {
    try text.initLocale();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var profiles: [12]core_config.Model = undefined;
    for (&profiles, 0..) |*profile, index| profile.* = .{
        .name = try std.fmt.allocPrint(arena.allocator(), "fixture/menu-{d:0>2}", .{index}),
        .context_tokens = 32768,
    };
    var fixture: SelectionFixture = .{ .profiles_override = &profiles };
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    ui.openModelPicker();
    try ui.modelKey(.up);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, theme.selection ++ ">   fixture/menu-11") != null);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    var count: usize = 0;
    for (screen.grid) |line| if (std.mem.find(u8, &line, "menu-") != null) {
        count += 1;
    };
    try std.testing.expectEqual(@as(usize, 10), count);
    // Ten bottom-pinned rows end with the selection; the composer stays below.
    const selected_row = try rowStartingWith(&screen, ">   fixture/menu-11");
    try std.testing.expect(std.mem.startsWith(u8, &screen.grid[selected_row - 9], "    fixture/menu-02"));
    try std.testing.expect(std.mem.startsWith(u8, &screen.grid[screen.row], "Search> "));
}
test "secret Escape cancels and Left returns to provider without leaking paste tails" {
    try text.initLocale();
    var fixture: SelectionFixture = .{ .provider_hint = .deepseek };
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    ui.connection.configure_provider_fn = SelectionFixture.configureProvider;
    const sink: input.Sink = .{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("/login\r\x1b[B", sink);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r", sink);
    try ui.parser.feed("fake-ui-key", sink);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, theme.prompt_marker ++ "API key> " ++ theme.reset) != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "fake-ui-key") == null);
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\x1b[Ddiscard-tail", sink);
    try std.testing.expect(ui.provider_open and !ui.secret_mode and ui.secret.len == 0);
    try std.testing.expectEqual(core_config.providers.Id.opencode_zen, ui.provider_choices.items[ui.provider_picker.selected].provider);
    try std.testing.expectEqualStrings("", ui.editor.bytes.items);
    for (ui.secret.bytes) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
    try ui.parser.feed("\r", sink);
    try std.testing.expect(!ui.secret_mode); // Newly reopened parent needs ACK.
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r", sink);
    try ui.parser.feed("\x1b[200~fake-ui-key\x1b[201~\x1b[Ddiscard", sink);
    try std.testing.expect(ui.secret_mode and !ui.provider_open);
    try ui.parser.feed("\x1b", sink);
    try ui.parser.expireEscape(sink);
    try std.testing.expect(!ui.secret_mode and !ui.secret_quarantine and ui.secret.len == 0);
    try std.testing.expectEqualStrings("", ui.editor.bytes.items);
    try std.testing.expectEqual(@as(usize, 0), fixture.provider_saves);
    for (ui.secret.bytes) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
}
test "metadata refresh consumes owner generations once even when watch precedes a quiet probe" {
    const Event = @import("../core/metadata_refresh.zig").Event;
    const Fixture = struct {
        event: Event = .{},
        runtime: r.Runtime = undefined,
        fn current(raw: *anyopaque) Connection.State {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return .{ .runtime = &self.runtime, .model = "fixture", .base_url = "", .metadata_refresh = self.event };
        }
        fn refresh(raw: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.event = self.event.begin(.manual);
        }
        fn poll(_: *anyopaque, _: bool) bool {
            return false; // The watch already adopted the event before pollMetadata.
        }
    };
    var fixture: Fixture = .{};
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.connection.context = &fixture;
    ui.connection.current_fn = Fixture.current;
    ui.connection.poll_models_fn = Fixture.poll;
    ui.connection.refresh_models_fn = Fixture.refresh;
    try typeDraft(&ui, "/login private-test-argument");
    try ui.submit();
    try std.testing.expectEqualStrings("Use /login without arguments", try ui.hint(std.testing.allocator, ui.connection.current()));
    try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);
    try typeDraft(&ui, "/model --refresh");
    try ui.submit();
    try std.testing.expectEqual(@as(u64, 1), fixture.event.generation);
    try std.testing.expectEqual(@as(usize, 1), ui.records.items.len);
    try expectCommandInput(&ui.records.items[0], "/model --refresh");
    _ = try ui.editor.insert("kept draft");
    for (0..2) |i| {
        if (i != 0) fixture.event = fixture.event.begin(.manual);
        ui.pollMetadata();
        try std.testing.expectEqualStrings("Refreshing official model metadata...", try ui.hint(std.testing.allocator, ui.connection.current()));
        fixture.event.publish(.waiting_public, .official_updated);
        ui.pollMetadata();
        try std.testing.expectEqualStrings(fixture.event.message(), try ui.hint(std.testing.allocator, ui.connection.current()));
        const partial = fixture.event;
        fixture.event.publish(.finished, .official_updated);
        ui.pollMetadata();
        ui.pollMetadata();
        ui.observeRefresh(partial); // Older revision must not reopen the progress hint.
        try std.testing.expectEqual(i + 2, ui.records.items.len);
        try expectNoticeRow(&ui.records.items[i + 1], .plain, "Official model list refreshed");
        try std.testing.expectEqualStrings("", try ui.hint(std.testing.allocator, ui.connection.current()));
    }
    const old = fixture.event;
    fixture.event = fixture.event.begin(.manual);
    ui.pollMetadata();
    ui.observeRefresh(old); // Older generation cannot settle this one.
    try std.testing.expectEqualStrings(fixture.event.message(), try ui.hint(std.testing.allocator, ui.connection.current()));
    fixture.event.publish(.finished, .official_failed);
    ui.pollMetadata();
    try std.testing.expectEqual(@as(usize, 4), ui.records.items.len);
    try expectNoticeRow(&ui.records.items[3], .warning, fixture.event.message());
    fixture.event = fixture.event.begin(.automatic);
    ui.pollMetadata();
    fixture.event.publish(.finished, .official_failed);
    ui.pollMetadata();
    try std.testing.expectEqual(@as(usize, 4), ui.records.items.len);
    try std.testing.expectEqualStrings("kept draft", ui.editor.bytes.items);
    try std.testing.expectEqualStrings("", try ui.hint(std.testing.allocator, ui.connection.current()));
    // A control/watch can arrive after an approval has taken the foreground.
    try ui.applyEvent(.{ .permission = .{ .id = 1, .tool_name = "test", .description = "preview" } }, false, true);
    ui.permissionKey(.{ .text = .{ .value = "x", .pasted = false } });
    fixture.event = fixture.event.begin(.manual);
    ui.pollMetadata();
    try std.testing.expectEqualStrings("Arrows select · Enter confirms · Esc denies", try ui.hint(std.testing.allocator, ui.connection.current()));
    ui.clearPermission();
    try std.testing.expectEqualStrings(fixture.event.message(), try ui.hint(std.testing.allocator, ui.connection.current()));
    ui.observeAdvisories();
    try std.testing.expectEqual(@as(usize, 4), ui.records.items.len);
}

test "terminal features display changes persist without overwriting another terminal's settings" {
    try text.initLocale();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [4096]u8 = undefined;
    const home = buf[0..try tmp.dir.realPath(std.testing.io, &buf)];
    const prefs = @import("display_preferences.zig");
    var fixture: PreferenceFixture = .{};
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    ui.connection.home_dir = home;
    ui.openSettingsMenu();
    ui.settings_menu.selected = settings_menu_module.display_index;
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.enter);
    try std.testing.expect(ui.display_open);
    try prefs.save(std.testing.allocator, std.testing.io, home, 2, .{ .bell = false });
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.enter);
    try ui.settingsKey(.up);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.enter);
    const stored = try prefs.load(std.testing.allocator, std.testing.io, home);
    try std.testing.expect(stored.light and !stored.bell and stored.chinese);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "显示偏好") != null);
    testAcknowledgeFullFrame(&ui);
    try ui.settingsKey(.left);
    try std.testing.expect(!ui.display_open and ui.settings_open);
    try std.testing.expectEqual(@as(usize, 0), fixture.calls);
}
