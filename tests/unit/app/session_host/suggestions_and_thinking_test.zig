test "suggestion lifecycle late cancel RPC after a prompt preserves the ready proposal" {
    const a = std.testing.allocator;
    var fixture_host: TestHost = .{};
    const host = try fixture_host.open(.foreground);
    defer fixture_host.deinit();
    host.controller = .{ .epoch = 1, .connection = 7 };
    host.session.suggestion_view = .{ .generation = 3, .status = .ready, .text = .from("what next?") };
    const ready = host.session.suggestionView();
    const req = try std.fmt.allocPrint(a, "{{\"v\":{d},\"id\":1,\"op\":\"cancel\",\"epoch\":1}}", .{protocol.version});
    defer a.free(req);
    const frame = try dispatchJson(host, a, req, 7);
    defer a.free(frame);
    const doc = try std.json.parseFromSlice(std.json.Value, a, frame, .{});
    defer doc.deinit();
    try std.testing.expect(!doc.value.object.get("canceled").?.bool);
    try std.testing.expectEqualDeep(ready, host.session.suggestionView());
}

test "worker startup distinguishes malformed settings from a damaged checkpoint" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const home = sandbox.path();
    try std.testing.expectEqual(@as(c_int, 0), std.c.mkdirat(sandbox.tmp.dir.handle, ".thin", 0o700));
    try sandbox.tmp.dir.writeFile(io, .{ .sub_path = ".thin/config.json", .data = "{\"unknown\":true}" });
    const id = "abcdefabcdefabcdefabcdefabcdefab".*;
    const opts: Options = .{ .project = home, .id = id, .owner = .daemon, .auto_refresh_models = false };
    try std.testing.expectError(error.ConfigurationUnavailable, SessionHost.init(a, io, &sandbox.env, opts));
    try sandbox.tmp.dir.writeFile(io, .{ .sub_path = ".thin/sessions/" ++ id ++ ".session", .data = "not an archive even though it exceeds the frame header" });
    var resume_opts = opts;
    resume_opts.@"resume" = id;
    try std.testing.expectError(error.InvalidResumeMagic, SessionHost.init(a, io, &sandbox.env, resume_opts));
    try std.testing.expectEqual(error.InvalidCheckpoint, SessionHost.classifyStartup(.checkpoint_format, error.UnknownField));
    try std.testing.expectEqual(error.ConfigurationUnavailable, SessionHost.classifyStartup(.settings, error.UnknownField));
    try std.testing.expectEqual(error.AuthStoreBusy, SessionHost.classifyStartup(.settings, error.AuthStoreBusy));
    try std.testing.expectEqual(error.OutOfMemory, SessionHost.classifyStartup(.settings, error.OutOfMemory));
}

test "managed sessions owner projection observes controller, status and title without pumping" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const home = sandbox.path();
    const id = try ids.generate(io);
    const host = try SessionHost.init(a, io, &sandbox.env, .{ .project = home, .id = id, .owner = .daemon, .auto_refresh_models = false });
    defer host.deinit();
    const attach = std.fmt.comptimePrint("{{\"v\":{d},\"id\":2,\"op\":\"attach\"}}", .{protocol.version});
    const attached = try dispatchJson(host, a, attach, 7);
    defer a.free(attached);
    try std.testing.expect(host.controller.?.connection == 7);
    const producer = host.bridge.host();
    try producer.emit_fn(producer.context, .{ .text = "must not drain or expose" }, &host.cancel);
    const sequence = host.next_seq;
    const revision = host.view_revision;
    const wire = std.fmt.comptimePrint("{{\"v\":{d},\"id\":1,\"op\":\"snapshot\",\"managed_summary\":true}}", .{protocol.version});
    var request = try protocol.parseRequest(a, wire);
    defer request.deinit();
    const refused = try host.dispatch(a, &request, 42, false);
    defer a.free(refused);
    try std.testing.expect(std.mem.indexOf(u8, refused, "\"ok\":false") != null);
    const picker_wire = std.fmt.comptimePrint("{{\"v\":{d},\"id\":5,\"op\":\"snapshot\",\"managed_summary\":\"activity\"}}", .{protocol.version});
    var picker = try protocol.parseRequest(a, picker_wire);
    defer picker.deinit();
    const denied = try host.dispatch(a, &picker, 7, false); // Even the attached controller is not the parent.
    defer a.free(denied);
    const denial = try std.json.parseFromSlice(std.json.Value, a, denied, .{});
    defer denial.deinit();
    try std.testing.expect(!denial.value.object.get("ok").?.bool);
    try std.testing.expectEqualStrings("Unavailable", denial.value.object.get("name").?.string);
    try std.testing.expect(denial.value.object.get("state") == null);
    const ArchiveStats = struct {
        threadlocal var calls: usize = 0;
        fn stat(ctx: ?*anyopaque, file: std.Io.File) std.Io.File.StatError!std.Io.File.Stat {
            calls += 1;
            return std.testing.io.vtable.fileStat(ctx, file);
        }
    };
    var vtable = io.vtable.*;
    vtable.fileStat = ArchiveStats.stat;
    host.session.project_root.io.vtable = &vtable;
    defer host.session.project_root.io.vtable = io.vtable;
    for ([_]protocol.ManagedState{ .idle, .running, .waiting_approval, .unknown }, 0..) |expected, index| {
        if (index > 0) host.task = .{ .job = undefined, .future = undefined, .id = 1, .kind = .prompt, .prompt = undefined };
        defer host.task = null;
        if (index == 2) host.pending_permission = 17;
        defer host.pending_permission = null;
        if (index == 3) host.reset_failed = error.TestFailure;
        defer host.reset_failed = null;
        ArchiveStats.calls = 0;
        const reply = try host.dispatch(a, &request, 42, true);
        defer a.free(reply);
        const doc = try std.json.parseFromSlice(std.json.Value, a, reply, .{});
        defer doc.deinit();
        const obj = doc.value.object;
        try std.testing.expect(obj.get("ok").?.bool);
        try std.testing.expectEqual(@as(usize, 7), obj.count());
        try std.testing.expectEqual(index == 0, obj.get("attached").?.bool);
        try std.testing.expectEqualStrings(&id, obj.get("session").?.string);
        try std.testing.expectEqualStrings(@tagName(expected), obj.get("state").?.string);
        try std.testing.expectEqualStrings(if (index == 0) "" else "本会话标题", obj.get("title").?.string);
        if (index > 0) try std.testing.expect(ArchiveStats.calls > 0); // Summary read the real saved title.
        ArchiveStats.calls = 0;
        const status = try host.dispatch(a, &picker, 42, true);
        defer a.free(status);
        try std.testing.expectEqual(@as(usize, 0), ArchiveStats.calls);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, status, .{});
        defer parsed.deinit();
        const fields = parsed.value.object;
        try std.testing.expectEqual(@as(usize, 7), fields.count());
        try std.testing.expectEqual(@as(i64, protocol.version), fields.get("v").?.integer);
        try std.testing.expectEqual(@as(i64, 5), fields.get("id").?.integer);
        try std.testing.expect(fields.get("ok").?.bool and fields.get("title") == null);
        try std.testing.expectEqualStrings(&id, fields.get("session").?.string);
        try std.testing.expectEqualStrings(home, fields.get("project").?.string);
        try std.testing.expectEqualStrings(@tagName(expected), fields.get("state").?.string);
        try std.testing.expectEqual(index == 0, fields.get("attached").?.bool);
        if (index == 0) {
            host.disconnected(7);
            const dir = try @import("log_store.zig").openCheckpointDirectory(&host.session.project_root);
            defer fs.closeFd(dir);
            const owned: std.Io.Dir = .{ .handle = dir };
            var name: [64]u8 = undefined;
            try owned.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&name, "{s}.session", .{id}), .data = "not a decodable checkpoint" });
            try owned.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&name, "{s}.title", .{id}), .data = "本会话标题" });
        }
    }
    // Even with a published title, a rejected archive must reveal only live state.
    {
        try sandbox.tmp.dir.writeFile(io, .{ .sub_path = ".thin/sessions/.gitignore", .data = "invalid" });
        try std.testing.expectError(error.UnsafeLogIgnore, resume_store.summary(&host.session.project_root, id));
        host.pending_permission = 17;
        defer host.pending_permission = null;
        const frame = try host.dispatch(a, &request, 42, true);
        defer a.free(frame);
        const result = try std.json.parseFromSlice(std.json.Value, a, frame, .{});
        defer result.deinit();
        const obj = result.value.object;
        try std.testing.expect(obj.get("ok").?.bool);
        try std.testing.expectEqualStrings("waiting_approval", obj.get("state").?.string);
        try std.testing.expectEqualStrings("", obj.get("title").?.string);
    }
    const wrong_target = std.fmt.comptimePrint("{{\"v\":{d},\"id\":2,\"op\":\"managed_sessions\",\"page\":0}}", .{protocol.version});
    const reply = try dispatchJson(host, a, wrong_target, 42);
    defer a.free(reply);
    try std.testing.expect(std.mem.indexOf(u8, reply, "unsupported") != null);
    try std.testing.expectEqual(sequence, host.next_seq);
    try std.testing.expectEqual(revision, host.view_revision);
    try std.testing.expect(host.controller == null and host.session.app == null);
    // The same-account foreground projection is not a way to query a daemon
    // worker behind the supervisor. Neither branch pumps or takes a controller.
    const activity_frame = std.fmt.comptimePrint("{{\"v\":{d},\"id\":3,\"op\":\"foreground_activity\"}}", .{protocol.version});
    var query = try protocol.parseRequest(a, activity_frame);
    defer query.deinit();
    const unavailable = try host.dispatch(a, &query, 42, false);
    defer a.free(unavailable);
    try std.testing.expect(std.mem.indexOf(u8, unavailable, "unsupported") != null);
    host.owner = .foreground;
    defer host.owner = .daemon;
    const wrong_owner = try host.dispatch(a, &picker, 42, true);
    defer a.free(wrong_owner);
    const rejection = try std.json.parseFromSlice(std.json.Value, a, wrong_owner, .{});
    defer rejection.deinit();
    try std.testing.expect(!rejection.value.object.get("ok").?.bool);
    try std.testing.expectEqualStrings("Unavailable", rejection.value.object.get("name").?.string);
    try std.testing.expect(rejection.value.object.get("state") == null);
    const observed = try host.dispatch(a, &query, 42, false);
    defer a.free(observed);
    const report = try std.json.parseFromSlice(std.json.Value, a, observed, .{});
    defer report.deinit();
    const fields = report.value.object;
    try std.testing.expect(fields.get("ok").?.bool and !fields.get("attached").?.bool);
    try std.testing.expectEqualStrings(home, fields.get("project").?.string);
    try std.testing.expectEqualStrings("idle", fields.get("state").?.string);
    try std.testing.expectEqual(@as(usize, 7), fields.count());
    try std.testing.expectEqual(sequence, host.next_seq);
    try std.testing.expectEqual(revision, host.view_revision);
    try std.testing.expect(host.controller == null);
}

test "jobs read model host returns running captions without pumping, claiming or writing revision" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const home = sandbox.path();
    try sandbox.env.put("PATH", "/usr/bin:/bin");
    const host = try SessionHost.init(a, io, &sandbox.env, .{ .project = home, .id = try ids.generate(io), .owner = .foreground });
    defer host.deinit();
    try host.connection.configureProvider(.deepseek, "fixture-key");
    const app = host.session.app.?;
    const receipt = try app.background.start(a, .{ .command = "cd .; exec sleep 30", .startup_timeout_ms = 2000, .term_grace_ms = 100, .cleanup_timeout_ms = 2000 }, &host.cancel);
    defer a.free(receipt.text);
    const producer = host.bridge.host();
    try producer.emit_fn(producer.context, .{ .text = "not pumped by /jobs" }, &host.cancel);
    const revision = host.view_revision;
    const sequence = host.next_seq;
    const req = try std.fmt.allocPrint(a, "{{\"v\":{d},\"id\":1,\"op\":\"background_jobs\"}}", .{protocol.version});
    defer a.free(req);
    const frame = try dispatchJson(host, a, req, 42);
    defer a.free(frame);
    const doc = try std.json.parseFromSlice(std.json.Value, a, frame, .{});
    defer doc.deinit();
    const rows = doc.value.object.get("jobs").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    const job = try protocol.decodeJob(rows[0]);
    try std.testing.expectEqualStrings("cd .; exec sleep 30", job.command.slice());
    const direct = try host.connection.background_jobs_fn.?(host.connection.context, a);
    defer a.free(direct);
    try std.testing.expectEqual(@as(usize, 1), direct.len);
    try std.testing.expectEqualDeep(direct[0], job);
    try std.testing.expectEqual(@as(i64, 0), doc.value.object.get("next").?.integer);
    try std.testing.expectEqual(sequence, host.next_seq);
    try std.testing.expectEqual(revision, host.view_revision);
    try std.testing.expect(host.controller == null and host.task == null);
}

test "retired tasks request is rejected without pumping or claiming" {
    const a = std.testing.allocator;
    var fixture_host: TestHost = .{};
    const host = try fixture_host.open(.foreground);
    defer fixture_host.deinit();
    const producer = host.bridge.host();
    try producer.emit_fn(producer.context, .{ .text = "held until next pump" }, &host.cancel);
    const stamp = host.watchStamp();
    try std.testing.expectError(error.BadRequest, protocol.parseRequest(a, "{\"v\":21,\"id\":1,\"op\":\"tasks\"}"));
    try std.testing.expect(host.task == null and host.controller == null and host.session.app == null);
    try std.testing.expectEqual(stamp.sequence, host.watchStamp().sequence);
    try std.testing.expect(stamp.eql(host.watchStamp()));
}

test "host live thinking crosses two real task requests and merges only after join" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "thinking-fixture.txt", .data = "owned fixture" });
    var path: [4096]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(io, &path)];
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    var fake: ThinkingTaskFixture = .{ .io = io };
    const host = try SessionHost.init(a, io, &env, .{ .project = home, .id = try ids.generate(io), .owner = .foreground });
    defer host.deinit();
    defer fake.release.store(true, .release);
    try host.connection.configureProvider(.deepseek, "fake-thinking-key");
    const app = host.session.app.?;
    app.config.value.model.reasoning = .{ .map = .{ .low = "low", .high = "high" } };
    app.config.value.model.reasoning_effort = "low";
    app.runtime.model = .{ .context = &fake, .call_fn = ThinkingTaskFixture.call };
    host.refreshConnection();
    const attached = try dispatchJson(host, a, "{\"v\":21,\"id\":1,\"op\":\"attach\",\"write\":true}", 7);
    a.free(attached);
    _ = try host.startTask(.prompt, "read the fixture");
    try std.testing.expect(host.session.owner_task_active);
    try waitThinkingFlag(host, &fake.entered, true);
    const stale = try dispatchJson(host, a, "{\"v\":21,\"id\":2,\"op\":\"effort\",\"epoch\":2,\"value\":\"high\"}", 7);
    defer a.free(stale);
    try std.testing.expect(std.mem.indexOf(u8, stale, "stale_control") != null);
    const foreign = try dispatchJson(host, a, "{\"v\":21,\"id\":3,\"op\":\"cycle_effort\",\"epoch\":1}", 8);
    defer a.free(foreign);
    try std.testing.expect(std.mem.indexOf(u8, foreign, "stale_control") != null);
    try std.testing.expect(app.thinking_control.get() == null);
    const changed = try dispatchJson(host, a, "{\"v\":21,\"id\":4,\"op\":\"effort\",\"epoch\":1,\"value\":\"high\"}", 7);
    defer a.free(changed);
    try std.testing.expect(std.mem.indexOf(u8, changed, "\"ok\":true") != null);
    try std.testing.expectEqualStrings("high", app.thinking_control.get().?.reasoning_effort.?);
    try std.testing.expectEqualStrings("low", app.config.value.model.reasoning_effort.?);
    fake.release.store(true, .release);
    // Do not pump here: retain the genuine completed but unjoined task.
    try waitThinkingFlag(host, &host.task.?.job.done, false);
    try std.testing.expect(!app.runtime.busy.load(.acquire));
    try std.testing.expect(host.session.owner_task_active);
    try std.testing.expect(fake.old_after_release.load(.acquire));
    try std.testing.expect(fake.second_new.load(.acquire));
    try std.testing.expect(fake.read_ok.load(.acquire));
    try std.testing.expectEqual(@as(u32, 2), fake.calls.load(.acquire));
    // Hold publication after the real join, not via an artificial ring quota.
    host.task.?.future.await(io);
    host.task.?.joined = true;
    try std.testing.expect(host.task != null and host.task.?.joined);
    // dispatch pumps first and would finish this task. Exercise the effort
    // handler directly at the joined-but-not-finalized owner boundary instead.
    var late_request = try protocol.parseRequest(a, "{\"v\":21,\"id\":5,\"op\":\"effort\",\"epoch\":1,\"value\":\"high\"}");
    defer late_request.deinit();
    const late = try host.handleEffort(a, &late_request, 7);
    defer a.free(late);
    try std.testing.expect(host.session.owner_task_active);
    try std.testing.expect(host.task != null and host.task.?.joined);
    try std.testing.expect(std.mem.indexOf(u8, late, "\"ok\":true") != null);
    try std.testing.expectEqualStrings("low", app.config.value.model.reasoning_effort.?);
    try std.testing.expectEqualStrings("high", app.thinking_control.get().?.reasoning_effort.?);
    // Hold automatic dispatch without the removed queue pause state.
    host.dispatch_retry_at_ms = std.math.maxInt(u64);
    _ = try host.inbox.enqueue(a, .follow_up, "follow up");
    host.pump(0);
    try std.testing.expect(host.task == null and !host.session.owner_task_active);
    try std.testing.expect(app.thinking_control.get() == null);
    try std.testing.expectEqualStrings("high", app.config.value.model.reasoning_effort.?);
    try std.testing.expectEqual(@as(usize, 1), host.inbox.snapshot().follow_up);
    try host.ensureIdle();
    const bytes = try host.session.resume_lease.?.load(&host.session.project_root);
    defer a.free(bytes);
    const envelope = try @import("resume_codec.zig").inspect(a, bytes, host.session.session_id);
    try std.testing.expectEqual(@as(?@import("../presentation.zig").ReasoningEffort, .high), envelope.selection.effort);
}
test "host cancellation joins actual future and releases thinking owner" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var sandbox = try TempHome.init();
    defer sandbox.deinit();
    const home = sandbox.path();
    var fake: ThinkingTaskFixture = .{ .io = io };
    const host = try SessionHost.init(a, io, &sandbox.env, .{ .project = home, .id = try ids.generate(io), .owner = .foreground });
    defer host.deinit();
    defer fake.release.store(true, .release);
    try host.connection.configureProvider(.deepseek, "fake-cancel-key");
    const app = host.session.app.?;
    app.config.value.model.reasoning = .{ .map = .{ .low = "low", .high = "high" } };
    app.config.value.model.reasoning_effort = "low";
    app.runtime.model = .{ .context = &fake, .call_fn = ThinkingTaskFixture.call };
    _ = try host.startTask(.prompt, "cancel this request");
    try waitThinkingFlag(host, &fake.entered, true);
    try host.session.connection().setEffort(.high);
    host.cancel.cancel();
    try waitThinkingFlag(host, &host.task.?.job.done, false);
    host.pump(0);
    try std.testing.expect(host.task == null);
    try std.testing.expect(!host.session.owner_task_active);
    try std.testing.expect(app.thinking_control.get() == null);
    try std.testing.expectEqualStrings("high", app.config.value.model.reasoning_effort.?);
    try std.testing.expectEqual(@as(u32, 1), fake.calls.load(.acquire));
}
