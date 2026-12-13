test "invalid or empty key environment does not block restored history and can login locally" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    const id = try fixture.saveHistory();
    for ([_][]const u8{ "", "bad\nkey" }) |value| {
        try writeSessionTestConfig(fixture.tmp.dir,
            \\{"llm":{"default":"archive/saved","providers":{"archive":{"base_url":"https://archive.invalid/v1","api_key_env":"ARCHIVE_TEST_KEY","models":{"saved":{"protocol":"chat","context_tokens":65536}}}}}}
        );
        try fixture.env.put("ARCHIVE_TEST_KEY", value);
        var resumed = try fixture.open(.{ .resume_session = id });
        defer resumed.deinit();
        try std.testing.expect(resumed.app == null);
        const advisory = resumed.settings_notice.?;
        try std.testing.expectEqual(SettingsNotice.Kind.login_required, advisory.kind);
        try std.testing.expect(advisory.event.id != 0);
        try std.testing.expectEqual(advisory.event, resumed.connection().current().settings_notice.?.event);
        try std.testing.expect(std.mem.find(u8, advisory.text, "/login") != null);
        try expectSessionTestHistory(&resumed);
        try resumed.connection().configure("fake-valid-replacement");
        try std.testing.expect(resumed.app != null);
        try expectSessionTestHistory(&resumed);
        try std.testing.expect(!resumed.read_only);
        try std.testing.expect(try resumed.saveOnExit());
    }
}
test "cold resume worker requires the original writable lease while a viewer can read" {
    const Host = @import("session_host.zig").SessionHost;
    const C = struct {
        extern "c" fn mkfifoat(c_int, [*:0]const u8, c_uint) c_int;
    };
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    const id = try fixture.saveHistory();
    const opts: @import("session_host.zig").Options = .{ .project = fixture.home, .id = id, .owner = .daemon, .@"resume" = id };
    {
        var writer = try fixture.open(.{ .resume_session = id });
        defer writer.deinit();
        try std.testing.expectError(error.SessionInUse, Host.init(std.testing.allocator, std.testing.io, &fixture.env, opts));
    }
    // No owner remains. A non-regular lock is not contention; the checkpoint itself is intact.
    var buf: [96]u8 = undefined;
    const lock = try std.fmt.bufPrintSentinel(&buf, ".thin/sessions/{s}.resume-lock", .{id}, 0);
    try fixture.tmp.dir.deleteFile(std.testing.io, lock);
    try std.testing.expectEqual(@as(c_int, 0), C.mkfifoat(fixture.tmp.dir.handle, lock, 0o600));
    try std.testing.expectError(error.UnsafeResumeFile, Host.init(std.testing.allocator, std.testing.io, &fixture.env, opts));
    var viewer = try fixture.open(.{ .resume_session = id });
    defer viewer.deinit();
    try std.testing.expect(viewer.read_only);
    try expectSessionTestHistory(&viewer);
}

test "concurrent checkpoint writer allows read only history without credentials" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    const id = try fixture.saveHistory();
    var writer = try fixture.open(.{ .resume_session = id });
    defer writer.deinit();
    try writeSessionTestConfig(fixture.tmp.dir, session_test_config);
    var reader = try fixture.open(.{ .resume_session = id });
    defer reader.deinit();
    try std.testing.expect(reader.read_only);
    try std.testing.expect(reader.app == null);
    try std.testing.expect(std.mem.find(u8, reader.settings_notice.?.text, "Read-only") != null);
    try expectSessionTestHistory(&reader);
    try std.testing.expect(!try reader.saveOnExit());
    try std.testing.expectError(error.ResumeReadOnly, reader.connection().configure("fake-not-published"));
}
test "changed credential and model window do not authenticate or reject checkpoint loading" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    const id = try fixture.saveHistory();
    try writeSessionTestConfig(fixture.tmp.dir,
        \\{"llm":{"default":"archive/saved","providers":{"archive":{"base_url":"https://archive.invalid/v1","api_key":"fake-rotated-key","models":{"saved":{"protocol":"responses","context_tokens":131072,"output_tokens":16384}}}}},"limits":{"command_timeout_ms":12000}}
    );
    var resumed = try fixture.open(.{ .resume_session = id });
    defer resumed.deinit();
    try expectSessionTestHistory(&resumed);
    try std.testing.expectEqualStrings("Bearer fake-rotated-key", resumed.app.?.client.authorization);
    const current_config = resumed.app.?.config.value;
    try std.testing.expectEqual(@as(u32, 131072), current_config.model.context_tokens);
    try std.testing.expectEqual(@as(?u32, 16384), current_config.model.output_tokens);
    try std.testing.expectEqual(@as(u32, 12000), current_config.limits.command_timeout_ms);
    try std.testing.expectEqual(@import("../core/protocol.zig").Protocol.responses, current_config.model.protocol);
    try std.testing.expect(!resumed.read_only);
    try std.testing.expect(try resumed.saveOnExit());
}
test "missing alias cannot borrow same model credential and preserves historical header" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    const id = try fixture.saveHistory();
    try writeSessionTestConfig(fixture.tmp.dir, session_test_missing_alias);
    try fixture.env.put("SESSION_TEST_KEY", "fake-unrelated-key");
    var resumed = try fixture.open(.{ .resume_session = id });
    defer resumed.deinit();
    try std.testing.expect(resumed.app == null);
    try std.testing.expect(resumed.pending.?.value.selection_pending);
    try std.testing.expect(resumed.connection().current().initial_context == null);
    try std.testing.expectEqualStrings("archive/saved", resumed.connection().current().selection_name.?);
    try std.testing.expectEqualStrings("saved", resumed.connection().current().model);
    try std.testing.expect(resumed.connection().current().provider == null);
    try expectSessionTestHistory(&resumed);
    try std.testing.expect(try resumed.saveOnExit());
    try resumed.connection().selectModel("other/saved");
    try expectSessionTestHistory(&resumed);
    try std.testing.expectEqualStrings("other/saved", resumed.global_config.?.value.registry.?.default);
}
test "removed alias rebinds only by an unambiguous exact endpoint" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    const id = try fixture.saveHistory();
    try writeSessionTestConfig(fixture.tmp.dir,
        \\{"llm":{"default":"renamed/saved","providers":{"renamed":{"base_url":"https://archive.invalid/v1","api_key":"fake-renamed","models":{"saved":{"protocol":"chat","context_tokens":32768}}}}}}
    );
    var resumed = try fixture.open(.{ .resume_session = id });
    defer resumed.deinit();
    try std.testing.expectEqualStrings("renamed/saved", resumed.connection().current().selection_name.?);
    try std.testing.expectEqualStrings("Bearer fake-renamed", resumed.app.?.client.authorization);
    try expectSessionTestHistory(&resumed);
}
test "repurposed saved alias yields to the renamed original endpoint" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    const id = try fixture.saveHistory();
    try writeSessionTestConfig(fixture.tmp.dir,
        \\{"llm":{"default":"archive/saved","providers":{"archive":{"base_url":"https://other.invalid/v1","api_key":"fake-other","models":{"saved":{"protocol":"chat","context_tokens":65536}}},"renamed":{"base_url":"https://archive.invalid/v1","api_key":"fake-original","models":{"saved":{"protocol":"chat","context_tokens":65536}}}}}}
    );
    var resumed = try fixture.open(.{ .resume_session = id });
    defer resumed.deinit();
    try std.testing.expectEqualStrings("renamed/saved", resumed.connection().current().selection_name.?);
    try std.testing.expectEqualStrings("Bearer fake-original", resumed.app.?.client.authorization);
    try expectSessionTestHistory(&resumed);
}
test "repurposed saved alias without matching endpoint is display only" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    const id = try fixture.saveHistory();
    try writeSessionTestConfig(fixture.tmp.dir,
        \\{"llm":{"default":"archive/saved","providers":{"archive":{"base_url":"https://other.invalid/v1","api_key":"fake-other","models":{"saved":{"protocol":"chat","context_tokens":65536}}}}}}
    );
    var resumed = try fixture.open(.{ .resume_session = id });
    defer resumed.deinit();
    const connection = resumed.connection();
    try std.testing.expectEqualStrings("archive/saved", connection.current().selection_name.?);
    try std.testing.expect(resumed.pending.?.value.selection_pending);
    try std.testing.expect(resumed.pending.?.value.selected_provider == null);
    try std.testing.expectError(error.UnknownProvider, connection.configure("fake-must-not-save"));
    try std.testing.expectError(error.UnknownProvider, connection.selectModel("saved"));
    try std.testing.expect(resumed.app == null);
    try expectSessionTestHistory(&resumed);
    // The same label becomes a route only after an explicit qualified choice.
    try connection.selectModel("archive/saved");
    try std.testing.expectEqualStrings("Bearer fake-other", resumed.app.?.client.authorization);
    try expectSessionTestHistory(&resumed);
}
test "unavailable model login saves credential without dropping history or changing default" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    const id = try fixture.saveHistory();
    try writeSessionTestConfig(fixture.tmp.dir, session_test_unavailable);
    var resumed = try fixture.open(.{ .resume_session = id });
    defer resumed.deinit();
    try std.testing.expect(resumed.app == null);
    try resumed.connection().configure("fake-unavailable-model-key");
    try std.testing.expect(resumed.app == null);
    try std.testing.expect(resumed.loaded_checkpoint != null);
    try expectSessionTestHistory(&resumed);
    try std.testing.expectEqualStrings("other/other", resumed.global_config.?.value.registry.?.default);
    try std.testing.expectEqualStrings("fake-unavailable-model-key", resumed.global_config.?.value.registry.?.find("archive").?.connection.api_key.?);
    try std.testing.expect(std.mem.find(u8, resumed.settings_notice.?.text, "/model") != null);
    try resumed.connection().selectModel("archive/next");
    try expectSessionTestHistory(&resumed);
    try std.testing.expect(resumed.loaded_checkpoint == null);
    try std.testing.expectEqualStrings("other/other", resumed.global_config.?.value.registry.?.default);
    try std.testing.expectEqualStrings("archive/next", resumed.connection().current().selection_name.?);
}
test "official provider login imports pending archive without switching global default" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    // The archive must originate at the official endpoint it will resume on.
    const original = try std.mem.replaceOwned(u8, std.testing.allocator, session_test_config, "https://archive.invalid/v1", "https://api.deepseek.com");
    defer std.testing.allocator.free(original);
    try writeSessionTestConfig(fixture.tmp.dir, original);
    const id = try fixture.saveHistory();
    try writeSessionTestConfig(fixture.tmp.dir,
        \\{"llm":{"default":"other/other","providers":{"archive":{"base_url":"https://api.deepseek.com","kind":"deepseek","models":{"saved":{"protocol":"chat","context_tokens":65536}}},"other":{"base_url":"https://other.invalid/v1","models":{"other":{"protocol":"chat","context_tokens":32768}}}}}}
    );
    var resumed = try fixture.open(.{ .resume_session = id });
    defer resumed.deinit();
    try std.testing.expect(resumed.app == null);
    try expectSessionTestHistory(&resumed);
    try std.testing.expect(!resumed.read_only);
    try std.testing.expect(try resumed.saveOnExit());
    try resumed.connection().configureProvider(.deepseek, "fake-official-login");
    try std.testing.expectEqualStrings("Bearer fake-official-login", resumed.app.?.client.authorization);
    try std.testing.expectEqualStrings("archive/saved", resumed.connection().current().selection_name.?);
    try std.testing.expectEqualStrings("other/other", resumed.global_config.?.value.registry.?.default);
    try std.testing.expect(resumed.loaded_checkpoint == null);
    try expectSessionTestHistory(&resumed);
}
test "missing config initializes latest defaults while retaining unconfigured archive" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    const id = try fixture.saveHistory();
    try fixture.tmp.dir.deleteFile(std.testing.io, ".thin/config.json");
    var resumed = try fixture.open(.{ .resume_session = id });
    defer resumed.deinit();
    try std.testing.expect(resumed.app == null);
    try std.testing.expectEqualStrings("archive/saved", resumed.connection().current().selection_name.?);
    try expectSessionTestHistory(&resumed);
    _ = try fixture.tmp.dir.statFile(std.testing.io, ".thin/config.json", .{});
    try std.testing.expect(!resumed.read_only);
    try std.testing.expect(try resumed.saveOnExit());
}
test "resume and selection-only restore both reject an invalid state inside a valid frame" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    const id = try fixture.saveHistory();
    const a = std.testing.allocator;
    var root = try fs.Root.open(a, std.testing.io, fixture.home);
    defer root.deinit();
    const bytes = try loadSelectionBytes(&root, id);
    defer a.free(bytes);
    const original = try resume_codec.inspect(a, bytes, id);
    const invalid = try resume_codec.encodeUnchecked(a, id, &original.selection, "{\"version\":0}");
    defer a.free(invalid);
    var path: [64]u8 = undefined;
    try fixture.tmp.dir.writeFile(std.testing.io, .{ .sub_path = try std.fmt.bufPrint(&path, ".thin/sessions/{s}.session", .{id}), .data = invalid });
    for ([_]Session.Options{ .{ .resume_session = id }, .{ .restore_selection = id } }) |options| {
        var unexpected = fixture.open(options) catch |err| {
            try std.testing.expectEqual(error.UnsupportedVersion, err);
            continue;
        };
        unexpected.deinit();
        return error.AcceptedInvalidCheckpoint;
    }
}
test "restore selection without key or model remains pending and never imports messages" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    const id = try fixture.saveHistory();
    try writeSessionTestConfig(fixture.tmp.dir, session_test_unavailable);
    var selected = try fixture.open(.{ .restore_selection = id });
    defer selected.deinit();
    try std.testing.expect(selected.app == null);
    try std.testing.expect(selected.loaded_checkpoint == null);
    try std.testing.expectEqual(@as(usize, 0), Session.initialHistory(&selected).len);
    try std.testing.expect(selected.pending.?.value.selection_pending);
    try std.testing.expect(!std.mem.eql(u8, &id, &selected.session_id));
    try std.testing.expect(!try selected.saveOnExit());
    try selected.connection().configure("fake-selection-only-key");
    try std.testing.expect(selected.app == null);
    try selected.connection().selectModel("archive/next");
    try std.testing.expectEqual(@as(usize, 0), selected.app.?.runtime.messages().len);
}
test "pending login save failure destroys candidate but retains source history" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    const id = try fixture.saveHistory();
    try writeSessionTestConfig(fixture.tmp.dir, session_test_config);
    var resumed = try fixture.open(.{ .resume_session = id });
    defer resumed.deinit();
    const original_history = Session.initialHistory(&resumed).ptr;
    // Another writer changes the config after Session captured its CAS baseline.
    try writeSessionTestConfig(fixture.tmp.dir, session_test_unavailable);
    try std.testing.expectError(error.AuthVersionConflict, resumed.connection().configure("fake-rejected-key"));
    try std.testing.expect(resumed.app == null);
    try std.testing.expect(resumed.loaded_checkpoint != null);
    try std.testing.expect(original_history == Session.initialHistory(&resumed).ptr);
    try expectSessionTestHistory(&resumed);
    try std.testing.expect(resumed.global_config.?.value.registry.?.find("archive").?.connection.api_key == null);
}
test "declared alias qualifies a selector even when it equals the active raw model ID" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    try writeSessionTestConfig(fixture.tmp.dir,
        \\{"llm":{"default":"gateway/openai/gpt-5.4","providers":{"gateway":{"base_url":"https://gateway.invalid/v1","api_key":"fake-gateway","models":{"openai/gpt-5.4":{"protocol":"responses","context_tokens":65536}}}}}}
    );
    var session = try fixture.open(.{});
    defer session.deinit();
    const connection = session.connection();
    // Without a declared openai alias the slash belongs to the raw ID.
    try connection.selectModel("openai/gpt-5.4");
    try std.testing.expectEqualStrings("gateway/openai/gpt-5.4", connection.current().selection_name.?);
    try connection.configureProvider(.openai, "fake-platform");
    try std.testing.expectEqualStrings("Bearer fake-gateway", session.app.?.client.authorization);
    try connection.selectModel("openai/gpt-5.4");
    try std.testing.expectEqualStrings("openai/gpt-5.4", connection.current().selection_name.?);
    try std.testing.expectEqualStrings("gpt-5.4", session.app.?.config.value.model.name);
    try std.testing.expectEqualStrings("Bearer fake-platform", session.app.?.client.authorization);
    try connection.selectModel("gateway/openai/gpt-5.4");
    try std.testing.expectEqualStrings("Bearer fake-gateway", session.app.?.client.authorization);
}
test "custom credential rotation activates only on explicit same model reselect" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    var session = try fixture.open(.{});
    defer session.deinit();
    try session.connection().configure("fake-custom-before");
    try seedSessionTestHistory(&session);
    const old_app = session.app.?;
    try session.connection().configure("fake-custom-after");
    try std.testing.expectEqual(old_app, session.app.?);
    try std.testing.expectEqualStrings("Bearer fake-custom-before", session.app.?.client.authorization);
    try std.testing.expectEqualStrings("fake-custom-after", session.global_config.?.value.registry.?.find("archive").?.connection.api_key.?);
    try session.connection().selectModel("archive/saved");
    try std.testing.expectEqualStrings("Bearer fake-custom-after", session.app.?.client.authorization);
    try expectSessionTestHistory(&session);
}
test "custom kind does not authorize official metadata or credential borrowing" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    try writeSessionTestConfig(fixture.tmp.dir,
        \\{"llm":{"default":"proxy/saved","providers":{"proxy":{"base_url":"https://proxy.invalid/v1","kind":"deepseek","api_key":"fake-proxy-only","models":{"saved":{"protocol":"chat","context_tokens":65536}}}}}}
    );
    var session = try fixture.open(.{});
    defer session.deinit();
    try std.testing.expectEqual(@as(u8, 0), session.configuredMask(session.global_config.?.value));
    try std.testing.expect(session.connection().current().provider == null);
    try std.testing.expect(!session.connection().current().allow_custom_models);
    // Real registry owners do not offer an inherited custom ID which the
    // resolver must reject. Declared custom profiles remain searchable.
    const state = session.connection().current();
    var picker = @import("../ui/model_picker.zig").Picker.init(std.testing.allocator);
    defer picker.deinit();
    picker.provider = state.provider;
    picker.allow_custom = state.allow_custom_models;
    _ = try picker.insert("never-declared");
    const unknown = try picker.choicesWithProviders(std.testing.allocator, state.selection_name.?, state.context_limit, state.models, state.model_disabled, state.model_providers);
    defer std.testing.allocator.free(unknown);
    try std.testing.expectEqual(@as(usize, 0), unknown.len);
    try std.testing.expectError(error.DefaultModelUnavailable, session.connection().selectModel("proxy/never-declared"));
    try std.testing.expectEqualStrings("saved", session.app.?.config.value.model.name);
    picker.clear();
    _ = try picker.insert("saved");
    const declared = try picker.choicesWithProviders(std.testing.allocator, state.selection_name.?, state.context_limit, state.models, state.model_disabled, state.model_providers);
    defer std.testing.allocator.free(declared);
    try std.testing.expectEqual(@as(usize, 1), declared.len);
    try std.testing.expect(!declared[0].inherited);
    try std.testing.expectEqualStrings("proxy/saved", declared[0].name);
    try std.testing.expectError(error.ApiKeyNotFound, session.keyFor(.deepseek));
    try std.testing.expectEqualStrings("Bearer fake-proxy-only", session.app.?.client.authorization);
}
test "custom kind pending resume login stays on the actual endpoint" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    const id = try fixture.saveHistory();
    try writeSessionTestConfig(fixture.tmp.dir,
        \\{"llm":{"default":"archive/saved","providers":{"archive":{"base_url":"https://archive.invalid/v1","kind":"opencode_zen","models":{"saved":{"protocol":"chat","context_tokens":65536,"output_tokens":4096}}}}}}
    );
    var session = try fixture.open(.{ .resume_session = id });
    defer session.deinit();
    try std.testing.expect(session.app == null);
    try std.testing.expect(session.connection().current().provider == null);
    try std.testing.expect(!session.connection().current().allow_custom_models);
    try expectSessionTestHistory(&session);
    try session.connection().configure("fake-proxy-resume-key");
    try expectSessionTestHistory(&session);
    try std.testing.expectEqualStrings("https://archive.invalid/v1", session.app.?.config.value.provider.base_url);
    try std.testing.expectEqualStrings("Bearer fake-proxy-resume-key", session.app.?.client.authorization);
    try std.testing.expectEqual(ProviderId.opencode_zen, session.app.?.config.value.provider.kind.?);
    try std.testing.expect(session.global_config.?.value.registry.?.find("opencode-zen") == null);
    try std.testing.expectEqual(@as(u8, 0), session.metadata_login_pending);
    try std.testing.expect(!session.app.?.journal.started);
}
test "pending model publication saves new archive selection without key" {
    var fixture = try SessionTestFixture.init();
    defer fixture.deinit();
    const id = try fixture.saveHistory();
    try writeSessionTestConfig(fixture.tmp.dir, session_test_config);
    {
        var resumed = try fixture.open(.{ .resume_session = id });
        defer resumed.deinit();
        try resumed.connection().selectModel("archive/next");
        try std.testing.expect(resumed.app == null);
        try std.testing.expectEqualStrings("archive/saved", resumed.global_config.?.value.registry.?.default);
        try std.testing.expect(try resumed.saveOnExit());
    }
    var reopened = try fixture.open(.{ .resume_session = id });
    defer reopened.deinit();
    try std.testing.expectEqualStrings("archive/next", reopened.connection().current().selection_name.?);
    try expectSessionTestHistory(&reopened);
}
test "Anthropic displayable session resume preserves signed replay and never executes tools" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const adapter = @import("../llm/anthropic.zig");
    const native = "{\"role\":\"assistant\",\"content\":[{\"type\":\"thinking\",\"thinking\":\"private plan\",\"signature\":\"signed fixture\"},{\"type\":\"redacted_thinking\",\"data\":\"opaque fixture\"},{\"type\":\"tool_use\",\"id\":\"saved-call\",\"name\":\"write_file\",\"input\":{\"path\":\"must-not-run.txt\",\"content\":\"no\"}}]}";
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const home = sandbox.path();
    try writeSessionTestConfig(sandbox.tmp.dir,
        \\{"llm":{"default":"opencode-go/claude-haiku-5-5","providers":{"opencode-go":{"base_url":"https://opencode.ai/zen/go/v1","kind":"opencode_go","models":{"claude-haiku-5-5":{"protocol":"anthropic","context_tokens":32768,"output_tokens":4096}}}}}}
    );
    var id: ids.Id = undefined;
    var expected: ?[]u8 = null;
    defer if (expected) |bytes| a.free(bytes);
    const Wire = struct {
        fn encode(allocator: std.mem.Allocator, session: *Session) ![]u8 {
            const app = session.app.?;
            // Wire-only replay fixture never sends; provide synthetic required capacity.
            return adapter.encode(allocator, .{
                .scope = .{ .connection = app.config.value.provider.base_url, .model = app.config.value.model.name, .protocol = .anthropic },
                .system = app.runtime.system,
                .messages = app.runtime.messages(),
                .tools = &.{},
                .model_output_tokens = app.config.value.model.output_tokens orelse 8192,
            });
        }
    };
    {
        var source = try Session.init(a, io, &sandbox.env, home, .{});
        defer source.deinit();
        try source.connection().configureProvider(.opencode_go, "fake-anthropic-resume");
        try source.connection().selectModel("opencode-go/claude-haiku-5-5");
        id = source.session_id;
        const state: checkpoint.State = .{
            .system = "frozen Anthropic system",
            .selector = .{ .configured = .anthropic, .selected = .anthropic, .initial_attempted = true },
            .estimator = .{ .per_mille = 1200 },
            .last_context_tokens = 77,
            .context_tokens = 32768,
            .permission_id = 19,
            .messages = &.{
                .{ .role = .user, .blocks = &.{.{ .text = "original question" }} },
                .{ .role = .assistant, .blocks = &.{
                    .{ .reasoning = "private plan" },
                    .{ .tool_call = .{ .id = "saved-call", .name = "write_file", .arguments = "{\"path\":\"must-not-run.txt\",\"content\":\"no\"}" } },
                }, .replay = .{ .scope = .{ .connection = ProviderId.opencode_go.baseUrl(), .model = "claude-haiku-5-5", .protocol = .anthropic }, .json = native } },
                .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "saved-call", .text = "prior result", .canceled = true, .is_error = true } }} },
                .{ .role = .assistant, .blocks = &.{.{ .text = "original answer" }} },
            },
        };
        try source.app.?.runtime.restoreCheckpoint(state);
        expected = try Wire.encode(a, &source);
        try std.testing.expect(try source.saveOnExit());
    }
    {
        var restored = try Session.initWithOptions(a, io, &sandbox.env, home, .{}, .{ .resume_session = id });
        defer restored.deinit();
        try std.testing.expectEqual(id, restored.session_id);
        try std.testing.expect(restored.app.?.runtime.selector.selected == .anthropic);
        try std.testing.expectEqualStrings("opencode-go/claude-haiku-5-5", restored.connection().current().selection_name.?);
        try std.testing.expectEqualStrings(native, restored.app.?.runtime.messages()[1].replay.?.json);
        const actual = try Wire.encode(a, &restored);
        defer a.free(actual);
        try std.testing.expectEqualStrings(expected.?, actual);
        try std.testing.expect(restored.resume_lease.?.writable);
        try std.testing.expect(!restored.read_only);
        try std.testing.expect(try restored.saveOnExit());
        try std.testing.expectError(error.FileNotFound, sandbox.tmp.dir.statFile(io, "must-not-run.txt", .{}));
    }
}
