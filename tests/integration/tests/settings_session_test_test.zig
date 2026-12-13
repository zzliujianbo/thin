test "empty no-log selections persist global logical defaults and restart across projects" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var first = try fixture.session(fixture.project);
    defer first.deinit();
    try std.testing.expectEqual(effort.off, first.connection().current().reasoning_effort);
    try std.testing.expectEqual(effort.off, first.preferred_effort.?);
    try expectWire(activeConfig(&first).*, "none");
    // Merely clamping a missing preference must not initialize one on disk.
    try fixture.expectDefaults("local/first", null);
    try first.connection().setEffort(.low);
    try fixture.expectDefaults("local/first", "low");
    try std.testing.expectEqualStrings("low", first.global_config.?.value.registry.?.reasoning_effort.?);
    try std.testing.expectError(error.UnsupportedReasoningEffort, first.connection().setEffort(.medium));
    try std.testing.expectEqual(effort.low, first.connection().current().reasoning_effort);
    try first.connection().selectModel("local/second");
    try fixture.expectDefaults("local/second", "low");
    try first.connection().setEffort(.medium);
    try fixture.expectDefaults("local/second", "medium");
    try activate(&first);
    // Credential save must retain the independently updated defaults.
    try fixture.expectDefaults("local/second", "medium");
    for ([_][]const u8{ fixture.project, fixture.other }) |project| {
        var restarted = try fixture.session(project);
        defer restarted.deinit();
        try std.testing.expectEqualStrings("second", activeConfig(&restarted).model.name);
        try std.testing.expectEqual(effort.medium, restarted.connection().current().reasoning_effort);
        try std.testing.expectEqual(effort.medium, restarted.preferred_effort.?);
        try fixture.expectIdle(project);
    }
}
test "automatic thinking adjustment stays quiet until a manual model change" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.seed("local/first", "medium");
    try fixture.env.put("OWNED_SETTINGS_KEY", "fake-settings-key");
    const before = try fixture.bytes();
    defer a.free(before);
    var session = try fixture.session(fixture.other);
    defer session.deinit();
    const app = session.app.?;
    try std.testing.expectEqualStrings("high", app.config.value.model.reasoning_effort.?);
    try expectWire(app.config.value, "intensive");
    try std.testing.expectEqual(effort.medium, session.preferred_effort.?);
    try std.testing.expectEqual(effort.high, session.connection().current().reasoning_effort);
    try std.testing.expect(session.connection().current().settings_notice == null);
    const after = try fixture.bytes();
    defer a.free(after);
    try std.testing.expectEqualStrings(before, after);
    try fixture.expectDefaults("local/first", "medium");
    try fixture.expectIdle(fixture.other);
    try session.connection().selectModel("local/second");
    try std.testing.expect(session.connection().current().settings_notice == null);
    try expectWire(activeConfig(&session).*, "balanced");
    try session.connection().selectModel("local/first");
    try std.testing.expect(session.connection().current().settings_notice.?.controller_only);
    try expectWire(activeConfig(&session).*, "intensive");
    try fixture.expectDefaults("local/first", "medium");
}
test "missing global preference uses explicit model option before off fallback" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.seed("local/second", null);
    var session = try fixture.session(fixture.project);
    defer session.deinit();
    try std.testing.expectEqual(effort.low, session.preferred_effort.?);
    try std.testing.expectEqual(effort.low, session.connection().current().reasoning_effort);
    try expectWire(activeConfig(&session).*, "second-light");
    try fixture.expectDefaults("local/second", null);
}
test "unknown capabilities never turn global preference into a wire option" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.seed("local/unknown", "max");
    try fixture.env.put("OWNED_SETTINGS_KEY", "fake-unknown-key");
    var session = try fixture.session(fixture.project);
    defer session.deinit();
    try std.testing.expectEqual(effort.max, session.preferred_effort.?);
    try std.testing.expectEqual(@as(u8, 0), session.connection().current().effort_levels.mask);
    try std.testing.expect(activeConfig(&session).model.reasoning == null);
    try std.testing.expect(activeConfig(&session).model.reasoning_effort == null);
    try std.testing.expectError(error.UnsupportedReasoningEffort, session.connection().setEffort(.high));
    try expectWire(activeConfig(&session).*, null);
    try fixture.expectDefaults("local/unknown", "max");
}
test "context-only prefix remains an empty conversation for global selection defaults" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var session = try fixture.session(fixture.project);
    defer session.deinit();
    try activate(&session);
    const runtime = &session.app.?.runtime;
    try runtime.history.append(runtime.arena.allocator(), .{ .role = .context, .blocks = &.{.{ .text = "owned environment prefix" }} });
    try session.connection().setEffort(.low);
    try fixture.expectDefaults("local/first", "low");
    try session.connection().selectModel("local/second");
    try fixture.expectDefaults("local/second", "low");
    try std.testing.expectEqual(@as(usize, 1), runtime.messages().len);
    try std.testing.expectEqualStrings("owned environment prefix", runtime.messages()[0].blocks[0].text);
    try std.testing.expect(!try session.saveOnExit());
    try fixture.expectIdle(fixture.project);
}
test "successful or failed first user turn makes later effort and model choices session-local" {
    for ([_]bool{ false, true }) |fail| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        var session = try fixture.session(fixture.project);
        defer session.deinit();
        try session.connection().setEffort(.low);
        try activate(&session);
        var reply: Reply = .{ .fail = fail };
        reply.install(&session);
        var cancel: p.Cancellation = .{};
        const terminal = try session.app.?.runtime.run("owned first user", &cancel);
        try std.testing.expectEqual(if (fail) r.Status.failed else r.Status.success, terminal.status);
        try std.testing.expectEqual(@as(usize, 1), reply.calls);
        var users: usize = 0;
        for (session.app.?.runtime.messages()) |message| {
            if (message.role == .user) {
                users += 1;
                try std.testing.expectEqualStrings("owned first user", message.blocks[0].text);
            }
        }
        try std.testing.expectEqual(@as(usize, 1), users);
        const before = try fixture.bytes();
        defer a.free(before);
        try session.connection().setEffort(.max);
        try std.testing.expectEqual(effort.max, session.preferred_effort.?);
        try session.connection().selectModel("local/second");
        try session.connection().setEffort(.medium);
        try std.testing.expectEqual(effort.medium, session.connection().current().reasoning_effort);
        const after = try fixture.bytes();
        defer a.free(after);
        try std.testing.expectEqualStrings(before, after);
        try std.testing.expectEqualStrings("local/first", session.global_config.?.value.registry.?.default);
        try std.testing.expectEqualStrings("low", session.global_config.?.value.registry.?.reasoning_effort.?);
        // A subsequent credential save must not leak the conversation choices.
        try session.connection().configure("fake-history-credential-change");
        try fixture.expectDefaults("local/first", "low");
        var restarted = try fixture.session(fixture.other);
        defer restarted.deinit();
        try std.testing.expectEqualStrings("first", activeConfig(&restarted).model.name);
        try std.testing.expectEqual(effort.low, restarted.connection().current().reasoning_effort);
        try fixture.expectNoProjectSettings(fixture.project);
        _ = try session.saveOnExit();
        const name = try std.fmt.allocPrint(a, "{s}.session", .{session.session_id});
        defer a.free(name);
        const path = try std.fs.path.join(a, &.{ fixture.project, ".thin/sessions", name });
        defer a.free(path);
        const info = try fixture.tmp.dir.statFile(io, path, .{});
        try std.testing.expect(info.kind == .file and info.size > 0);
    }
}
test "global CAS conflicts roll back effort and model publication including maps" {
    for ([_]bool{ false, true }) |activated| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        var session = try fixture.session(fixture.project);
        defer session.deinit();
        try session.connection().setEffort(.low);
        if (activated) try activate(&session);
        const before_model = activeConfig(&session).model;
        // A separate cooperating writer advances disk beyond this Session's CAS.
        try fixture.seed("local/second", "medium");
        const winner = try fixture.bytes();
        defer a.free(winner);
        try std.testing.expectError(error.AuthVersionConflict, session.connection().setEffort(.max));
        try std.testing.expectEqual(effort.low, session.preferred_effort.?);
        try std.testing.expectEqualDeep(before_model, activeConfig(&session).model);
        try std.testing.expectEqualStrings("low", session.global_config.?.value.registry.?.reasoning_effort.?);
        try std.testing.expectError(error.AuthVersionConflict, session.connection().selectModel("local/second"));
        try std.testing.expectEqualDeep(before_model, activeConfig(&session).model);
        try std.testing.expectEqualStrings("local/first", session.global_config.?.value.registry.?.default);
        try expectWire(activeConfig(&session).*, "light");
        const after = try fixture.bytes();
        defer a.free(after);
        try std.testing.expectEqualStrings(winner, after);
    }
}
test "global save read errors cannot publish effort or a new model map" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var session = try fixture.session(fixture.project);
    defer session.deinit();
    try session.connection().setEffort(.low);
    const before = activeConfig(&session).model;
    // A directory at the config name produces a deterministic failure even as
    // root; chmod alone would not reliably simulate a denied write here.
    try std.testing.expectEqual(@as(c_int, 0), std.c.renameat(fixture.tmp.dir.handle, "home/.thin/config.json", fixture.tmp.dir.handle, "home/.thin/saved-config"));
    try std.testing.expectEqual(@as(c_int, 0), std.c.mkdirat(fixture.tmp.dir.handle, "home/.thin/config.json", 0o700));
    try std.testing.expectError(error.NotRegularFile, session.connection().setEffort(.max));
    try std.testing.expectEqual(effort.low, session.preferred_effort.?);
    try std.testing.expectEqualDeep(before, activeConfig(&session).model);
    try std.testing.expectError(error.NotRegularFile, session.connection().selectModel("local/second"));
    try std.testing.expectEqualDeep(before, activeConfig(&session).model);
    try std.testing.expectEqualStrings("local/first", session.global_config.?.value.registry.?.default);
    try std.testing.expectEqualStrings("low", session.global_config.?.value.registry.?.reasoning_effort.?);
}
test "legacy project settings malformed oversized and inaccessible are ignored and untouched" {
    const oversized = try a.alloc(u8, 1025); // Retired project settings had a 1024-byte bound.
    defer a.free(oversized);
    @memset(oversized, 'x');
    for ([_][]const u8{ "{broken settings", "{\"version\":1,\"reasoning_effort\":\"max\"}\n", oversized }) |legacy| {
        for ([_]std.c.mode_t{ 0o600, 0o000, 0o644 }) |mode| {
            var fixture = try Fixture.init();
            defer fixture.deinit();
            try fixture.seed("local/second", "medium");
            try fixture.env.put("OWNED_SETTINGS_KEY", "fake-legacy-settings-key");
            try std.testing.expectEqual(@as(c_int, 0), std.c.mkdirat(fixture.tmp.dir.handle, "project/.thin", 0o700));
            try fixture.tmp.dir.writeFile(io, .{ .sub_path = "project/.thin/settings.json", .data = legacy });
            const file = try fixture.tmp.dir.openFile(io, "project/.thin/settings.json", .{ .mode = .read_write });
            defer file.close(io);
            try std.testing.expectEqual(@as(c_int, 0), std.c.fchmod(file.handle, mode));
            var session = try fixture.session(fixture.project);
            defer session.deinit();
            try std.testing.expect(session.settings_error == null);
            try std.testing.expectEqual(effort.medium, session.connection().current().reasoning_effort);
            try session.connection().setEffort(.high);
            try session.connection().selectModel("local/first");
            var restarted = try fixture.session(fixture.project);
            defer restarted.deinit();
            try std.testing.expectEqualStrings("high", restarted.app.?.config.value.model.reasoning_effort.?);
            const stat = try fixture.tmp.dir.statFile(io, "project/.thin/settings.json", .{});
            try std.testing.expectEqual(@as(u32, @intCast(mode)), stat.permissions.toMode() & 0o777);
            try std.testing.expectEqual(@as(u64, @intCast(legacy.len)), stat.size);
            // Restore permissions for a non-root runner before checking bytes.
            try std.testing.expectEqual(@as(c_int, 0), std.c.fchmod(file.handle, 0o600));
            const bytes = try fixture.tmp.dir.readFileAlloc(io, "project/.thin/settings.json", a, .limited(legacy.len + 1));
            defer a.free(bytes);
            try std.testing.expectEqualStrings(legacy, bytes);
            try fixture.expectDefaults("local/first", "high");
        }
    }
}
test "pending activation and global saves keep the original project fd anchor" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var session = try fixture.session(fixture.project);
    defer session.deinit();
    try std.testing.expectEqual(@as(c_int, 0), std.c.renameat(fixture.tmp.dir.handle, "project", fixture.tmp.dir.handle, "original"));
    try std.testing.expectEqual(@as(c_int, 0), std.c.mkdirat(fixture.tmp.dir.handle, "project", 0o700));
    try session.connection().setEffort(.max);
    try activate(&session);
    try session.app.?.root.write("anchored.txt", "original only", false);
    const bytes = try fixture.tmp.dir.readFileAlloc(io, "original/anchored.txt", a, .limited(100));
    defer a.free(bytes);
    try std.testing.expectEqualStrings("original only", bytes);
    try std.testing.expectError(error.FileNotFound, fixture.tmp.dir.statFile(io, "project/anchored.txt", .{}));
    try std.testing.expectError(error.FileNotFound, fixture.tmp.dir.statFile(io, "original/.thin/settings.json", .{}));
    try fixture.expectDefaults("local/first", "max");
    try fixture.expectIdle(fixture.project);
}
test "same name idle selection republishes latest known or unknown actual context" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var session = try fixture.session(fixture.project);
    defer session.deinit();
    try activate(&session);
    var reply: Reply = .{};
    reply.install(&session);
    const runtime = &session.app.?.runtime;
    try std.testing.expectEqual(@as(u64, 0), session.connection().current().initial_context.?.tokens);
    for ([_]p.Usage{ .{ .total_tokens = 1000 }, .{} }) |usage| {
        reply.usage = usage;
        var cancel: p.Cancellation = .{};
        try std.testing.expectEqual(r.Status.success, (try runtime.run("owned context fixture", &cancel)).status);
        try session.connection().selectModel(session.connection().current().model);
        try std.testing.expectEqualDeep(runtime.contextSnapshot(), session.connection().current().initial_context.?);
        try std.testing.expectEqual(usage.total() != null, session.connection().current().initial_context.?.known);
        try std.testing.expectEqual(usage.total() orelse 0, session.connection().current().initial_context.?.tokens);
    }
    try std.testing.expectEqual(@as(usize, 2), reply.calls);
}
test "anchored auth protects original credentials after HOME and project path replacement" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.env.put("HOME", fixture.project);
    // This fixture intentionally colocates HOME and project; seed only that
    // owned directory, never consult process HOME or another user's config.
    {
        var store = try Store.open(a, io, fixture.project);
        defer store.deinit();
        try store.root.writeMode(cfg.file_name, document, false, 0o600);
    }
    var session = try fixture.session(fixture.project);
    defer session.deinit();
    try session.connection().setEffort(.low);
    try std.testing.expectEqual(@as(c_int, 0), std.c.renameat(fixture.tmp.dir.handle, "project", fixture.tmp.dir.handle, "original"));
    try std.testing.expectEqual(@as(c_int, 0), std.c.mkdirat(fixture.tmp.dir.handle, "project", 0o700));
    try std.testing.expectEqual(@as(c_int, 0), std.c.mkdirat(fixture.tmp.dir.handle, "project/.thin", 0o700));
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "home/decoy.json", .data = "owned unrelated fixture" });
    const foreign = try std.fs.path.join(a, &.{ fixture.home, "decoy.json" });
    defer a.free(foreign);
    const foreign_z = try a.dupeSentinel(u8, foreign, 0);
    defer a.free(foreign_z);
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlinkat(foreign_z, fixture.tmp.dir.handle, "project/.thin/config.json"));
    try activate(&session);
    const app = session.app.?;
    const expected_path = try std.fs.path.join(a, &.{ fixture.project, ".thin", cfg.file_name });
    defer a.free(expected_path);
    try std.testing.expectEqualStrings(expected_path, app.auth_path);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const executor = app.executor.executor();
    var cancel: p.Cancellation = .{};
    for ([_][]const u8{ ".thin/config.json", ".thin//./config.json", app.auth_path }) |path| {
        const arguments = try std.fmt.allocPrint(arena.allocator(), "{{\"path\":\"{s}\"}}", .{path});
        const prepared = try executor.prepare_fn(executor.context, arena.allocator(), .{ .id = "owned-auth-guard", .name = "read_file", .arguments = arguments });
        try std.testing.expectError(error.ProtectedAuthFile, executor.execute_fn(executor.context, arena.allocator(), prepared, &cancel));
        try std.testing.expectError(error.ProtectedAuthFile, app.executor.execute(arena.allocator(), .{ .read_file = .{ .path = path } }, &cancel));
        try std.testing.expectError(error.ProtectedAuthFile, app.executor.execute(arena.allocator(), .{ .write_file = .{ .path = path, .content = "not written", .overwrite = true } }, &cancel));
    }
    const original = try fixture.tmp.dir.readFileAlloc(io, "original/.thin/config.json", a, .unlimited);
    defer a.free(original);
    try std.testing.expect(std.mem.indexOf(u8, original, "fake-owned-settings-key") != null);
    const replacement = try fixture.tmp.dir.readFileAlloc(io, "home/decoy.json", a, .limited(100));
    defer a.free(replacement);
    try std.testing.expectEqualStrings("owned unrelated fixture", replacement);
}
