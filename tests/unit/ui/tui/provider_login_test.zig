test "notice severity colors conversation rows and never reaches the neutral footer" {
    try text.initLocale();
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    try ui.appendNotice(.plain, "plain-result");
    try ui.appendNotice(.warning, "warning-result");
    try ui.appendNotice(.failure, "failure-result");
    for (ui.records.items, 0..) |*record, index| {
        try record.layout(std.testing.allocator, 80);
        for (record.lines) |line| try std.testing.expect(std.mem.endsWith(u8, line, theme.reset));
        try std.testing.expectEqual(@as(usize, 1), record.lines.len);
        _ = index;
    }
    try std.testing.expect(std.mem.find(u8, ui.records.items[1].lines[0], "\x1b[38;5;186mwarning-result") != null);
    try std.testing.expect(std.mem.find(u8, ui.records.items[2].lines[0], theme.failure ++ "failure-result") != null);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expect(std.mem.indexOfScalar(u8, try ui.hint(arena.allocator(), ui.connection.current()), '\x1b') == null);
}
test "wrapped composer cursor is ACK owned across sparse redraws" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.size = .{ .columns = 30, .rows = 12 };
    const raw = "abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKL";
    _ = try ui.editor.insert(raw);
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .columns = 30, .rows = 12 };
    try ui.draw();
    try std.testing.expect(ui.frame_composer_rows > 1 and ui.frame_composer_rows <= composer_layout.max_rows);
    try std.testing.expectEqualStrings(raw, ui.editor.bytes.items);
    try screen.replay(ui.frame);
    // The composer occupies the tail; the notice sits directly above it and no
    // blank screen rows are written below the last composer row.
    try std.testing.expectEqual(ui.frame_composer_rows + 1, ui.frame_height);
    try std.testing.expectEqual(screen.rows - 1, screen.row);
    testAcknowledgeFullFrame(&ui);
    const rows = ui.tail_composer_rows;
    ui.editor.cursor = 0;
    try ui.draw();
    try std.testing.expectEqual(@as(usize, 0), ui.tail_cursor_rows_up);
    try std.testing.expect(ui.frame_cursor_rows_up > 0);
    try screen.replay(ui.frame);
    const up = ui.frame_cursor_rows_up;
    try std.testing.expectEqual(screen.rows - 1 - up, screen.row);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(up, ui.tail_cursor_rows_up);
    try std.testing.expectEqual(rows, ui.tail_composer_rows);
    ui.editor.cursor = ui.editor.bytes.items.len;
    try ui.draw();
    try std.testing.expect(ui.frame_sparse);
    try screen.replay(ui.frame);
    try std.testing.expectEqual(screen.rows - 1, screen.row);
    try std.testing.expectEqual(@as(usize, 1), screen.count("fixture@?> "));
    try std.testing.expectEqualStrings(raw, ui.editor.bytes.items);
    testAcknowledgeFullFrame(&ui);
}
test "closing approval reuses its footprint without erasing a multiline composer" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.size = .{ .columns = 30, .rows = 16 };
    _ = try ui.editor.insert("AAAABBBBCCCCDDDDEEEEFFFFGGGGHHHH");
    ui.editor.cursor = 0;
    ui.permission = .{ .id = 7, .description = try std.testing.allocator.dupe(u8, "approval one\napproval two\napproval three"), .clipped = false };
    var screen: @import("../tests/regular_screen.zig").Screen = .{ .columns = 30, .rows = 16 };
    try replayToolFrame(&ui, &screen);
    const before = ui.tail_height;
    try std.testing.expect(before >= 4); // three preview rows plus the choice row
    ui.clearPermission();
    try ui.draw();
    const after = ui.frame_height;
    try std.testing.expectEqual(before, after); // Reused owned rows keep the footer anchored.
    try std.testing.expect(ui.frame_composer_rows > 1);
    try std.testing.expect(ui.frame_cursor_rows_up > 0); // cursor on the first composer line
    const suffix = ui.frame_tail_snapshot.?.cursor_suffix;
    try std.testing.expect(std.mem.indexOfScalar(u8, suffix, '\n') == null);
    try std.testing.expect(std.mem.indexOf(u8, suffix, "\x1b[M") == null);
    try screen.replay(ui.frame);
    // Every prepared composer row survives; cleaning from the already-moved-up
    // cursor row would have erased the lower two. The HHHH marker wraps across
    // two rows, so compare each actual visible suffix and the whole raw text.
    var composer_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer composer_arena.deinit();
    const prepared = try ui.prepareComposer(composer_arena.allocator(), ui.connection.current(), ui.size.columns -| 1);
    try std.testing.expectEqual(ui.frame_composer_rows, prepared.layout.lines.len);
    const decoration_width = text.width(prepared.decoration.plain);
    const first_row = screen.row - prepared.layout.cursor_row;
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(std.testing.allocator);
    for (prepared.layout.lines, 0..) |line, index| {
        const start = if (index == 0) decoration_width else 0;
        const visible = std.mem.trimEnd(u8, screen.grid[first_row + index][start..], " ");
        try std.testing.expectEqualStrings(line, visible);
        try joined.appendSlice(std.testing.allocator, visible);
    }
    try std.testing.expectEqualStrings(ui.editor.bytes.items, joined.items);
    try std.testing.expectEqual(screen.rows - 1 - ui.frame_cursor_rows_up, screen.row);
    testAcknowledgeFullFrame(&ui);
}
test "wrapped composer idle LF debt first obtains a single row fresh ACK" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    ui.size = .{ .columns = 30, .rows = 12 };
    _ = try ui.editor.insert("abcdefghijklmnopqrstuvwxyz0123456789");
    ui.editor.cursor = 0;
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try std.testing.expect(ui.tail_composer_rows > 1 and ui.tail_cursor_rows_up > 0);
    ui.editor.clear();
    try Ui.key(&ui, .enter);
    try std.testing.expectEqual(@as(u16, 1), ui.idle_breaks);
    try ui.draw();
    try std.testing.expectEqual(@as(u16, 0), ui.frame_idle_breaks);
    try std.testing.expectEqual(@as(usize, 1), ui.frame_composer_rows);
    testAcknowledgeFullFrame(&ui);
    try ui.draw();
    try std.testing.expectEqual(@as(u16, 1), ui.frame_idle_breaks);
    testAcknowledgeFullFrame(&ui);
    try std.testing.expectEqual(@as(u16, 0), ui.idle_breaks);
    try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);
}
test "authentication terminal detail is red in conversation and absent from the footer" {
    var harness: UiFixture = .{};
    var ui = harness.init(null);
    defer harness.deinit(&ui);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var state = ui.connection.current();
    state.settings_notice = .init(.capability_pending, "Thinking setting not applied. Supported levels unknown.");
    ui.setNotice(.quiet, "Failed");
    for ([_]u16{ 401, 403 }) |code| {
        var result: r.Terminal = .{ .status = .failed, .detail = error.ModelRequestFailed, .model_failure = .authentication, .http_status = code };
        result.setFailureText(if (code == 401) "Incorrect API key provided: sk-test" else "permission_denied: model not allowed");
        ui.last_terminal = result;
        ui.queueTerminalNotice(result);
        const record = ui.records.items[ui.records.items.len - 1];
        try std.testing.expectEqual(NoticeLevel.failure, record.notice_level);
        try std.testing.expect(std.mem.startsWith(u8, record.body.items, if (code == 401) "\u{2717} [HTTP 401]" else "\u{2717} [HTTP 403]"));
        // The row shows the provider's own text, not a category or a next step.
        try std.testing.expect(std.mem.find(u8, record.body.items, if (code == 401) "Incorrect API key provided: sk-test" else "permission_denied: model not allowed") != null);
        try std.testing.expect(std.mem.find(u8, record.body.items, "authentication") == null);
        const hint = try ui.hint(arena.allocator(), state);
        try std.testing.expect(std.mem.find(u8, hint, "HTTP") == null);
        try std.testing.expect(std.mem.find(u8, hint, "authentication") == null);
        try std.testing.expect(std.mem.find(u8, hint, "Thinking setting not applied") != null);
        ui.removeRecord(ui.records.items.len - 1);
    }
    // Storage faults are not aggregated into this neutral footer.
    state.settings_error = error.TestSettingsFailure;
    try std.testing.expect(std.mem.find(u8, try ui.hint(arena.allocator(), state), "TestSettingsFailure") == null);
    state.settings_error = null;
    ui.last_terminal = null;
    ui.setNotice(.quiet, "Ready");
    try std.testing.expect(std.mem.find(u8, try ui.hint(arena.allocator(), state), "Thinking setting not applied") != null);
}
test "provider auth Go fresh Enter after pasted key restores ordinary drawn composer" {
    try text.initLocale();
    var fixture = SelectionFixture{};
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    ui.connection.configure_provider_fn = SelectionFixture.configureProvider;
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("/login\r", sink);
    try std.testing.expect(ui.provider_open and !ui.secret_mode);
    try ui.parser.feed("\x1b[B\x1b[B\x1b[B\r", sink);
    try std.testing.expect(!ui.secret_mode); // No unseen selection authority.
    try ui.draw();
    for ([_][]const u8{ "DeepSeek", "OpenCode Zen", ">   OpenCode Go", "Provider> " }) |label| try std.testing.expect(std.mem.find(u8, ui.frame, label) != null);
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r", sink);
    try std.testing.expect(ui.secret_mode and !ui.provider_open);
    try std.testing.expectEqual(core_config.providers.Id.opencode_go, ui.secret_provider.?);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try ui.parser.feed("\x1b[200~fake-ui-key\x1b[201~\r", sink);
    try std.testing.expect(ui.secret_mode and ui.secret.failed and fixture.provider_saves == 0);
    const before = ui.records.items.len;
    ui.observeAdvisories();
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expectEqual(@as(usize, 1), screen.count("Invalid key input. Ctrl+U to reset."));
    try std.testing.expect(std.mem.find(u8, ui.frame, "fake-ui-key") == null);
    try std.testing.expectEqual(before, ui.records.items.len);
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\x15", sink);
    try ui.parser.feed("\x1b[200~fake-ui-key\x1b[201~", sink);
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expect(std.mem.startsWith(u8, &screen.grid[screen.row], "API key> ***********"));
    try std.testing.expect(screen.visible("API key for OpenCode Go"));
    try std.testing.expect(screen.visible("https://opencode.ai/zen/go/v1"));
    try std.testing.expect(!screen.visible("Invalid key input."));
    try std.testing.expect(std.mem.find(u8, ui.frame, "fake-ui-key") == null);
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\rsame-read-secret-tail", sink);
    try std.testing.expect(!ui.secret_mode and !ui.secret_quarantine and !ui.parser.secret and ui.secret_provider == null and ui.secret.len == 0);
    try std.testing.expect(ui.parser.stop_feed and !ui.parser.secret_paste and !ui.parser.secret_batch_paste);
    try std.testing.expectEqualStrings("", ui.editor.bytes.items);
    for (ui.secret.bytes) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
    for (ui.parser.escape) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
    for (ui.parser.utf8) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
    try ui.draw();
    for ([_][]const u8{ "API key", "***", "fake-ui-key", "same-read-secret-tail" }) |hidden| {
        try std.testing.expect(std.mem.find(u8, ui.frame, hidden) == null);
    }
    try screen.replay(ui.frame);
    for ([_][]const u8{ "API key", "***", "fake-ui-key", "same-read-secret-tail" }) |hidden| try std.testing.expectEqual(@as(usize, 0), screen.count(hidden));
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("nexttext", sink);
    try std.testing.expectEqualStrings("nexttext", ui.editor.bytes.items);
    try ui.draw();
    try screen.replay(ui.frame);
    try std.testing.expect(std.mem.find(u8, &screen.grid[screen.row], "nexttext") != null);
    try std.testing.expectEqual(@as(usize, 0), screen.count("same-read-secret-tail"));
    testAcknowledgeFullFrame(&ui);
    try std.testing.expect(fixture.key_matched and fixture.provider_saves == 1);
    try std.testing.expectEqual(core_config.providers.Id.opencode_go, fixture.saved_provider.?);
    try std.testing.expect(publishedNotice(&ui, "saved locally"));
    try std.testing.expectEqualStrings("Ready", ui.notice.text);
}
test "OpenAI API picker opens the masked key prompt not Codex browser login" {
    try checkApiKeyPicker(.openai, "\x1b[A\x1b[A\x1b[A\r", "fake-ui-key");
}
test "OpenRouter picker wraps to a masked API key prompt and accepts a pasted key" {
    try checkApiKeyPicker(.openrouter, "\x1b[A\x1b[A\r", "\x1b[200~fake-ui-key\x1b[201~");
}
test "Bailian picker wraps to a masked DashScope API key prompt" {
    try checkApiKeyPicker(.bailian, "\x1b[A\r", "\x1b[200~fake-ui-key\x1b[201~");
}
fn checkApiKeyPicker(comptime id: core_config.providers.Id, navigation: []const u8, key_input: []const u8) !void {
    try text.initLocale();
    var cancel = p.Cancellation{};
    var bridge = bridge_module.Bridge.init(std.testing.allocator, std.testing.io, &cancel);
    defer bridge.deinit();
    var fixture = SelectionFixture{};
    defer fixture.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    ui.connection = fixture.connection();
    ui.connection.configure_provider_fn = SelectionFixture.configureProvider;
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("/login\r", sink);
    try ui.parser.feed(navigation, sink);
    try std.testing.expect(ui.provider_open and !ui.secret_mode); // Navigation alone cannot authorize Enter.
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, comptime ">   " ++ id.label()) != null);
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r", sink);
    try std.testing.expect(ui.secret_mode and ui.secret_provider == id and !ui.codex_open);
    if (id == .bailian) {
        try ui.draw();
        try std.testing.expect(std.mem.find(u8, ui.frame, "Workspace ID>") != null);
        testAcknowledgeFullFrame(&ui);
        try ui.parser.feed("\r", sink);
    }
    try ui.parser.feed(key_input, sink);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "fake-ui-key") == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, id.baseUrl()) != null);
    try std.testing.expectEqual(@as(usize, 0), fixture.provider_saves);
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r", sink);
    try std.testing.expect(fixture.key_matched and fixture.provider_saves == 1 and fixture.saved_provider == id);
    try std.testing.expect(!ui.secret_mode and ui.secret.len == 0 and ui.editor.bytes.items.len == 0 and !ui.busy);
}
test "provider auth denies partial stale resize reopen and pasted choices" {
    var fixture = SelectionFixture{};
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    ui.connection.configure_provider_fn = SelectionFixture.configureProvider;
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("/login\r", sink);
    try ui.draw();
    try ui.parser.feed("\r", sink);
    try std.testing.expect(!ui.secret_mode);
    try ui.parser.feed("\x1b[B", sink);
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r", sink);
    try std.testing.expect(!ui.secret_mode);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    ui.resize(.{ .columns = 81, .rows = 24 });
    ui.resize(.{ .columns = 80, .rows = 24 });
    try ui.parser.feed("\r", sink);
    try std.testing.expect(!ui.secret_mode);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\x1b", sink);
    try ui.parser.expireEscape(sink);
    try std.testing.expect(!ui.provider_open);
    try ui.parser.feed("/login\r\r", sink);
    try std.testing.expect(ui.provider_open and !ui.secret_mode);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    const selected = ui.provider_picker.selected;
    try ui.parser.feed("\x1b[200~fake-ui-key\x1b[B\r", sink);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "fake-ui-key") == null);
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\x1b[201~\x1b[B\x03\x04\r", sink);
    try std.testing.expect(ui.provider_open and !ui.secret_mode);
    try std.testing.expectEqual(selected, ui.provider_picker.selected);
    try std.testing.expectEqual(@as(usize, 0), fixture.provider_saves);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r", sink);
    try std.testing.expect(ui.secret_mode);
    try std.testing.expectEqual(@as(usize, 0), fixture.provider_saves);
}
test "provider auth requires a visible full label and save failure wipes the key" {
    var fixture: SelectionFixture = .{ .provider_hint = .opencode_go, .configured_providers = 4, .fail = true };
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    ui.connection.configure_provider_fn = SelectionFixture.configureProvider;
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("/login\r", sink);
    try std.testing.expectEqual(core_config.providers.Id.all.len, ui.provider_choices.len);
    ui.size = .{ .columns = 12, .rows = 9 };
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r", sink);
    try std.testing.expect(!ui.secret_mode);
    ui.resize(.{ .columns = 80, .rows = 24 });
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "DeepSeek") != null);
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\rfake-ui-key\r", sink);
    // Entering secret mode deliberately discards the rest of that read.
    try std.testing.expect(ui.secret_mode and ui.secret.len == 0);
    try ui.parser.feed("fake-ui-key\r", sink);
    try std.testing.expect(!ui.secret_mode and ui.secret.len == 0 and ui.secret_provider == null);
    try std.testing.expectEqual(@as(usize, 0), fixture.provider_saves);
    try std.testing.expectEqualStrings("Save credential (~/.thin/config.json): TestSelectionFailure", ui.notice.text);
}
test "first DeepSeek login initializes default and Shift Tab preserves budgets and atomic saves" {
    const Session = @import("../app/session.zig").Session;
    const metadata = @import("../app/model_metadata.zig");
    const Fetch = struct {
        fn official(a: std.mem.Allocator, _: metadata.Request, id: core_config.providers.Id, key: ?[]const u8) !metadata.Listing {
            try std.testing.expectEqual(core_config.providers.Id.deepseek, id);
            try std.testing.expectEqualStrings("fake-fresh-login", key.?);
            return metadata.parseListing(a,
                \\{"data":[{"id":"deepseek-flash","context_window":131072,"effort":{"supported_levels":["low","high","max"],"default_level":"high"}}]}
            , id);
        }
        fn public(_: std.mem.Allocator, _: metadata.Request) !metadata.Listing {
            return .{ .dev_done = true };
        }
    };
    try text.initLocale();
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const home = buffer[0..try tmp.dir.realPath(io, &buffer)];
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    var session = try Session.initWithOptions(a, io, &env, home, .{}, .{ .auto_refresh_models = true });
    defer session.deinit();
    session.metadata_fetch = Fetch.official;
    session.metadata_dev_fetch = Fetch.public;
    try std.testing.expect(session.app == null);
    try session.connection().configure("fake-fresh-login");
    const before = session.app.?.config.value.model;
    try std.testing.expect(before.reasoning == null);
    var cancel = p.Cancellation{};
    var bridge = bridge_module.Bridge.init(a, io, &cancel);
    defer bridge.deinit();
    var ui = fixtureUi(&bridge, &cancel);
    defer ui.deinit();
    ui.connection = session.connection();
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    try ui.parser.feed("\x1b[Z", sink);
    try std.testing.expect(std.mem.find(u8, ui.notice.text, "Loading thinking levels. Try again shortly.") != null);
    try std.testing.expect(session.app.?.config.value.model.reasoning == null);
    try std.testing.expect(session.metadata_job == null); // Shortcut itself never fetches.
    try std.testing.expect(session.connection().poll_models_fn.?(session.connection().context, true));
    const job = session.metadata_job.?;
    if (job.future) |*future| future.await(io);
    job.future = null;
    if (job.dev_future) |*future| future.await(io);
    job.dev_future = null;
    try std.testing.expect(session.connection().poll_models_fn.?(session.connection().context, true));
    // A fresh empty conversation initializes and persists off without cycling
    // or changing request budgets.
    try std.testing.expectEqual(@as(u8, 0x55), session.connection().current().effort_levels.mask);
    try std.testing.expectEqual(shared.ReasoningEffort.off, session.connection().current().reasoning_effort);
    try std.testing.expectEqual(shared.ReasoningEffort.off, shared.ReasoningEffort.fromName(session.global_config.?.value.registry.?.reasoning_effort.?));
    const off_wire = r.withReasoning(session.app.?.config.value, .{ .scope = .{ .connection = "https://api.deepseek.com", .model = "deepseek-flash", .protocol = .chat }, .system = "", .tools = &.{}, .messages = &.{} });
    try std.testing.expectEqual(@as(?[]const u8, null), off_wire.reasoning_effort);
    try std.testing.expectEqual(@as(?bool, false), off_wire.thinking);
    const saved_settings = try tmp.dir.readFileAlloc(io, ".thin/config.json", a, .limited(65536));
    defer a.free(saved_settings);
    try tmp.dir.writeFile(io, .{ .sub_path = ".thin/config.json", .data = "{}" });
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\x1b[Z", sink);
    try std.testing.expectEqualStrings("Settings changed; reload before retrying", ui.notice.text);
    try std.testing.expect(session.app.?.config.value.model.reasoning != null);
    try std.testing.expectEqual(shared.ReasoningEffort.off, session.connection().current().reasoning_effort);
    try tmp.dir.writeFile(io, .{ .sub_path = ".thin/config.json", .data = saved_settings });
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\x1b[Z", sink);
    try std.testing.expectEqualStrings("Ready", ui.notice.text);
    try std.testing.expectEqual(shared.ReasoningEffort.low, session.connection().current().reasoning_effort);
    try std.testing.expectEqual(before.context_tokens, session.app.?.config.value.model.context_tokens);
    try std.testing.expectEqual(before.output_tokens, session.app.?.config.value.model.output_tokens);
    try std.testing.expectEqual(before.protocol, session.app.?.config.value.model.protocol);
    // The adopted map must be owned, not borrowed from movable cache storage.
    session.metadata_cache.deinit(a);
    session.metadata_cache = .{};
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\x1b[Z", sink);
    try std.testing.expectEqual(shared.ReasoningEffort.high, session.connection().current().reasoning_effort);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\x1b[Z", sink);
    try std.testing.expectEqual(shared.ReasoningEffort.max, session.connection().current().reasoning_effort);
    try std.testing.expectEqual(shared.ReasoningEffort.max, shared.ReasoningEffort.fromName(session.global_config.?.value.registry.?.reasoning_effort));
    const wire = r.withReasoning(session.app.?.config.value, .{ .scope = .{ .connection = "https://api.deepseek.com", .model = "deepseek-flash", .protocol = .chat }, .system = "", .tools = &.{}, .messages = &.{} });
    try std.testing.expectEqualStrings("max", wire.reasoning_effort.?);
    try std.testing.expect(wire.thinking.?);
    var disk = try session.store.loadExisting();
    defer core_config.release(&disk);
    try std.testing.expect(disk.value.registry.?.find("deepseek").?.patchFor("deepseek-flash").?.reasoning == null);
    try std.testing.expect(!session.app.?.journal.started);
}
test "effort confirmation status uses the current level color on every redraw" {
    var fixture: SelectionFixture = .{ .available = true, .effort = .off };
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    inline for (.{ .off, .minimal, .low, .medium, .high, .xhigh, .max }) |tag| {
        const level: shared.ReasoningEffort = tag;
        ui.effort_flash = .{ .level = level, .until_ms = ui.clock_ms + 5000 };
        try ui.draw();
        const styled = (comptime theme.effortColor(level)) ++ "Thinking: " ++ @tagName(tag);
        try std.testing.expect(std.mem.indexOf(u8, ui.frame, styled) != null);
        testAcknowledgeFullFrame(&ui);
    }
}
test "effort confirmation expires after five seconds and repeated switches restart it" {
    var fixture: SelectionFixture = .{ .available = true, .effort = .low, .levels = .{ .mask = 0x55 } };
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try replayToolFrame(&ui, &screen);
    const prefix = "fixture-old@?:3%> ";
    try std.testing.expectEqualStrings(prefix, screen.grid[screen.row][0..screen.col]);
    try std.testing.expect(!screen.visible("Thinking:"));
    try std.testing.expect(ui.effort_flash == null);

    ui.clock_ms = 1000;
    try ui.parser.feed("\x1b[Z", .{ .context = &ui, .emit_fn = Ui.key }); // low -> high, expires at 6000.
    const context = ui.display.context;
    try std.testing.expectEqualStrings("Ready", ui.notice.text);
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqualStrings("Thinking: high", std.mem.trimEnd(u8, &screen.grid[screen.row - 1], " "));
    try std.testing.expectEqualDeep(context, ui.display.context);
    // The composer and its real notice occupy a short bottom tail.
    try std.testing.expectEqual(screen.rows - 1, screen.row);
    try std.testing.expectEqual(@as(usize, 2), ui.frame_height);
    try std.testing.expectEqualStrings(prefix, screen.grid[screen.row][0..screen.col]);

    ui.clock_ms = 2500;
    ui.cycleEffort(); // high -> max, now expires at 7500 instead.
    ui.dirty = false;
    ui.clock_ms = 6000;
    ui.expireEffortFlash();
    try std.testing.expect(!ui.dirty);
    fixture.fail = true;
    ui.cycleEffort(); // Failed save neither changes the level nor extends time.
    try std.testing.expectEqual(@as(u64, 7500), ui.effort_flash.?.until_ms);
    try std.testing.expectEqual(shared.ReasoningEffort.max, ui.effort_flash.?.level);
    ui.clock_ms = 7499;
    ui.dirty = false;
    ui.expireEffortFlash();
    try std.testing.expect(!ui.dirty);
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(screen.visible("Thinking: max"));
    try std.testing.expectEqualStrings(prefix, screen.grid[screen.row][0..screen.col]);

    ui.display.context = .{ .tokens = 2000, .limit = fixture.limit };
    ui.clock_ms = 7500;
    ui.expireEffortFlash(); // Idle expiry schedules a redraw without a keypress.
    try std.testing.expect(ui.dirty and ui.effort_flash == null);
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(!screen.visible("Thinking:"));
    try std.testing.expectEqualStrings("fixture-old@?:6%> ", screen.grid[screen.row][0..screen.col]);
    try std.testing.expectEqual(screen.rows - 1, screen.row);
    ui.cycleEffort();
    try std.testing.expect(ui.effort_flash == null);
    fixture.fail = false;
    ui.cycleEffort();
    try ui.selectModel("fixture-next");
    try std.testing.expectEqual(fixture.effort, ui.effort_flash.?.level);
    try std.testing.expectEqual(@as(u64, 12500), ui.effort_flash.?.until_ms);
}
test "idle Enter never commits transient thinking status to native prompt history" {
    var fixture: SelectionFixture = .{ .available = true, .effort = .low, .levels = .{ .mask = 0x55 } };
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    var screen: @import("../tests/regular_screen.zig").Screen = .{};
    try seedPriorBottom(&screen);
    try ui.parser.feed("\x1b[Z", .{ .context = &ui, .emit_fn = Ui.key });
    try replayToolFrame(&ui, &screen);
    try std.testing.expect(screen.visible("Thinking: high"));
    try Ui.key(&ui, .enter);
    try ui.draw(); // Remove the hint before the native LF is admitted.
    try std.testing.expectEqual(@as(u16, 0), ui.frame_idle_breaks);
    try screen.replay(ui.frame);
    testAcknowledgeFullFrame(&ui);
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(@as(u16, 0), ui.idle_breaks);
    ui.clock_ms = 5000;
    ui.expireEffortFlash();
    try replayToolFrame(&ui, &screen);
    try std.testing.expectEqual(@as(usize, 0), screen.count("Thinking: high"));
    try std.testing.expectEqual(@as(usize, 2), screen.count("fixture-old@?:3%> "));
    try std.testing.expectEqual(@as(usize, 0), ui.records.items.len);
}

test "effort shortcut follows declared levels and unknown or singleton sets never publish" {
    var fixture: SelectionFixture = .{ .effort = .off, .levels = .{} };
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    ui.cycleEffort();
    try std.testing.expectEqual(@as(usize, 0), fixture.cycles);
    try std.testing.expectEqual(shared.ReasoningEffort.off, fixture.effort);
    try std.testing.expect(std.mem.find(u8, ui.notice.text, "capabilities unknown") != null);
    fixture.levels = .{ .mask = 1 };
    ui.cycleEffort();
    try std.testing.expectEqual(@as(usize, 0), fixture.cycles);
    fixture.levels = .{ .mask = 0x55 }; // off / low / high / max, not a six-level cycle.
    for ([_]shared.ReasoningEffort{ .low, .high, .max, .off }) |expected| {
        ui.cycleEffort();
        try std.testing.expectEqual(expected, fixture.effort);
    }
    try std.testing.expectEqual(@as(usize, 4), fixture.cycles);
    // An external connection may still supply an unspecified current value.
    // Its first shortcut chooses a supported level, not capabilities unknown.
    fixture.effort = .unspecified;
    ui.cycleEffort();
    try std.testing.expectEqual(shared.ReasoningEffort.off, fixture.effort);
    try std.testing.expectEqual(@as(usize, 5), fixture.cycles);
}
test "slash menu shows model login compact with arguments and descriptions but no shortcut hints" {
    try text.initLocale();
    var fixture = SelectionFixture{};
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    ui.size = .{ .columns = 80, .rows = 24 };
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };

    // Typing `/` opens the menu without executing anything.
    try ui.parser.feed("/", sink);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "Commands") == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "/model") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "Sign in or save an API key") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "/model [exact-id|--refresh]") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "Select model") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, theme.selection ++ "> /model [exact-id|--refresh]" ++ theme.muted ++ "  Select model" ++ theme.reset) != null);
    // The description is never part of the accented command token.
    try std.testing.expect(std.mem.find(u8, ui.frame, theme.selection ++ "  Select model") == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "/compact") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "Summarize older messages") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "Type to filter; Tab complete") == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "Up/Down select; Enter run") == null);
    try std.testing.expectEqual(@as(usize, 0), fixture.selections);
    testAcknowledgeFullFrame(&ui);

    // Case-insensitive filtering keeps only the matching entry.
    try ui.parser.feed("LO", sink);
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "/login") != null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "/model") == null);
    testAcknowledgeFullFrame(&ui);

    // Esc dismisses until the token changes again.
    try ui.parser.feed("\x1b", sink);
    try ui.parser.expireEscape(sink);
    try std.testing.expect(!ui.commandMenuVisible());
    try ui.draw();
    try std.testing.expect(std.mem.find(u8, ui.frame, "Commands") == null);
    try std.testing.expect(std.mem.find(u8, ui.frame, "Sign in or save an API key") == null);
    // The independent setup hint remains; it is not a menu item.
    try std.testing.expect(std.mem.find(u8, ui.frame, "Use /login to sign in to the selected provider.") != null);
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("G", sink);
    try std.testing.expect(ui.commandMenuVisible());
    try ui.draw();
    testAcknowledgeFullFrame(&ui);

    // Enter runs the highlighted `/login`, which here means entering key entry.
    try ui.parser.feed("\r", sink);
    try std.testing.expect(ui.secret_mode);
    try std.testing.expect(!ui.commandMenuVisible());
}

test "Bailian workspace prompt rejects a key or host and isolates pasted input from the masked key" {
    const t = std.testing;
    try text.initLocale();
    var fixture = SelectionFixture{};
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    ui.connection.configure_provider_fn = SelectionFixture.configureProvider;
    const sink = input.Sink{ .context = &ui, .emit_fn = Ui.key };
    ui.beginSecret(.bailian);
    try ui.parser.feed("sk-should-not-be-a-host\r", sink);
    try t.expect(ui.enteringWorkspace() and ui.secret.failed);
    try ui.parser.feed("\x15abc.example\r", sink);
    try t.expect(ui.enteringWorkspace() and ui.secret.failed);
    try ui.parser.feed("\x15\x1b[200~llm-abc\x1b[201~", sink);
    try ui.parser.feed("\rignored-tail", sink);
    try t.expect(!ui.enteringWorkspace() and ui.secret.len == 0);
    try ui.parser.feed("fake-ui-key", sink);
    try ui.draw();
    try t.expect(std.mem.find(u8, ui.frame, "https://llm-abc.cn-beijing.maas.aliyuncs.com/compatible-mode/v1") != null);
    try t.expect(std.mem.find(u8, ui.frame, "fake-ui-key") == null);
    testAcknowledgeFullFrame(&ui);
    try ui.parser.feed("\r", sink);
    try t.expect(fixture.key_matched and fixture.provider_saves == 1);
    try t.expectEqualStrings("llm-abc", fixture.saved_workspace.id());
    try t.expect(!ui.secret_mode and ui.login_workspace == null);
}

test "logout picker defaults to the current alias and requires a visible confirmation" {
    const t = std.testing;
    const Owner = struct {
        fn logout(raw: *anyopaque, name: []const u8) !void {
            const fixture: *SelectionFixture = @ptrCast(@alignCast(raw));
            try t.expectEqualStrings("other", name);
            fixture.provider_saves += 1;
        }
    };
    var fixture = SelectionFixture{ .available = true, .model_providers = &.{ .{ .name = "other" }, .{ .name = "fixture" } } };
    defer fixture.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    ui.connection.logout_fn = Owner.logout;

    try ui.feedInput("/logout private-argument\r");
    try t.expectEqualStrings("Use /logout without arguments", ui.notice.text);
    try t.expect(!ui.provider_open and ui.records.items.len == 0);
    try ui.feedInput("/logout\r\r");
    try t.expect(ui.provider_open and !ui.secret_mode and fixture.provider_saves == 0);
    try expectCommandInput(&ui.records.items[0], "/logout");
    try ui.draw();
    try t.expect(std.mem.find(u8, ui.frame, "Sign out of> ") != null);
    try t.expect(std.mem.find(u8, ui.frame, ">   fixture") != null);
    testAcknowledgeFullFrame(&ui);
    try ui.providerKey(.escape);
    try t.expect(!ui.provider_open and fixture.provider_saves == 0);

    try ui.feedInput("/logout\r");
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\x1b[A\r");
    try t.expect(ui.provider_open and fixture.provider_saves == 0);
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\r");
    try t.expect(!ui.provider_open and fixture.provider_saves == 1);
    try t.expect(publishedNotice(&ui, "Signed out of other"));
    fixture.model_providers = &.{};
    try ui.feedInput("/logout\r");
    try t.expect(!ui.provider_open);
    try t.expectEqualStrings("No signed-in providers", ui.notice.text);
}

test "logout async receipt owns the displayed alias and reports success only after acceptance" {
    const t = std.testing;
    var fixture = SelectionFixture{ .available = true };
    defer fixture.deinit();
    var actions: FakeAsync = .{};
    defer actions.deinit();
    var harness: UiFixture = .{};
    var ui = harness.initConnected(fixture.connection());
    defer harness.deinit(&ui);
    ui.connection.async_actions = actions.channel();
    try ui.feedInput("/logout\r");
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    fixture.model_providers = &.{.{ .name = "new-alias" }};
    try ui.feedInput("\r");
    try t.expect(ui.hasAsync(.logout) and !ui.provider_open);
    try t.expectEqualStrings("fixture", actions.requests[0].?.action.logout);
    try t.expect(!publishedNotice(&ui, "Signed out"));
    actions.complete(.none, error.AuthVersionConflict, false);
    ui.pumpAsync();
    try t.expect(!publishedNotice(&ui, "Signed out"));
    try t.expect(publishedNotice(&ui, "Settings changed"));
    try ui.feedInput("/logout\r");
    try ui.draw();
    testAcknowledgeFullFrame(&ui);
    try ui.feedInput("\r");
    actions.complete(.none, null, false);
    ui.pumpAsync();
    try t.expect(publishedNotice(&ui, "Signed out of new-alias"));
}
