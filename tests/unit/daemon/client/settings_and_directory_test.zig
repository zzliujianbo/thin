test "refused cancel clear refreshes and reports QueueChanged" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;

    // The host kept the barrier (`canceled:false`), so the caller must not see a
    // success; the following real snapshot is what proves the refusal moved the
    // queue revision instead of leaving a stale one behind.
    try pair.reply(1, "\"canceled\":false");
    try pair.reply(2, "\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":0,\"status\":\"idle\",\"text\":\"\"},\"tasks\":{\"revision\":0,\"rows\":[]},\"background\":{\"active_count\":0,\"latest\":null,\"rows\":[]},\"queue_revision\":10}");
    try testing.expectError(error.QueueChanged, Client.cancelClearFn(@ptrCast(client), 5, 9));

    const clear = try readFrameJson(&pair, a);
    defer clear.deinit();
    try testing.expectEqualStrings("cancel_clear", clear.value.object.get("op").?.string);
    try testing.expectEqual(@as(i64, 5), clear.value.object.get("epoch").?.integer);
    try testing.expectEqual(@as(i64, 9), clear.value.object.get("revision").?.integer);

    const refresh = try readFrameJson(&pair, a);
    defer refresh.deinit();
    try testing.expectEqualStrings("snapshot", refresh.value.object.get("op").?.string);
}
test "settings requests route to worker epoch or connect setup project" {
    const a = testing.allocator;
    const ops = [_]protocol.Op{
        .settings,
        .model_select,
        .effort,
        .cycle_effort,
        .login,
        .logout,
        .preference,
        .image_model,
        .suggestion_model,
        .proxy_model,
        .proxy_address,
        .refresh_models,
        .poll_metadata,
    };

    var worker = try pairOf(a);
    defer worker.deinit();
    for (ops) |op| {
        var req = (try worker.client.trySettingsRequest(op)).?;
        defer req.deinit();
        try std.testing.expectEqual(Request.Target.worker, req.target);
        const bytes = try req.out.finish();
        defer req.out.a.free(bytes);
        var doc = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
        defer doc.deinit();
        try std.testing.expectEqualStrings(@tagName(op), doc.value.object.get("op").?.string);
        try std.testing.expectEqual(@as(i64, 5), doc.value.object.get("epoch").?.integer);
        try std.testing.expect(doc.value.object.get("project") == null);
    }

    var connect_pair = try connectClientWithControl(a);
    defer connect_pair.deinit();
    for (ops) |op| {
        var req = (try connect_pair.client.trySettingsRequest(op)).?;
        defer req.deinit();
        try std.testing.expectEqual(Request.Target.control, req.target);
        const bytes = try req.out.finish();
        defer req.out.a.free(bytes);
        var doc = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
        defer doc.deinit();
        try std.testing.expectEqualStrings(@tagName(op), doc.value.object.get("op").?.string);
        try std.testing.expectEqualStrings(connect_pair.client.launcher, doc.value.object.get("project").?.string);
        try std.testing.expect(doc.value.object.get("epoch") == null);
    }
    try std.testing.expect(connect_pair.client.conn == null and connect_pair.client.workers == null);
}
test "connect create uses control and reads the session field" {
    const a = testing.allocator;
    const id = "0123456789abcdef0123456789abcdef";
    var pair = try connectClientWithControl(a);
    defer pair.deinit();
    const client = pair.client;

    // The envelope id is not the session identity: a reply without `session`
    // is rejected before any worker endpoint is dialled.
    try pair.reply(1, "\"endpoint\":\"/nonexistent/thin/worker.sock\"");
    try std.testing.expectError(error.ProtocolError, client.ensureSession());
    const create = try readFrameJson(&pair, a);
    defer create.deinit();
    try std.testing.expectEqualStrings("create", create.value.object.get("op").?.string);
    try std.testing.expectEqualStrings(client.launcher, create.value.object.get("project").?.string);
    try std.testing.expect(client.conn == null and client.session == null);

    // With the session field the request continues to the published endpoint.
    try pair.reply(2, "\"session\":\"" ++ id ++ "\",\"endpoint\":\"/nonexistent/thin/worker.sock\"");
    try std.testing.expectError(error.Transport, client.ensureSession());
    const second = try readFrameJson(&pair, a);
    defer second.deinit();
    try std.testing.expectEqualStrings("create", second.value.object.get("op").?.string);
    try std.testing.expect(client.conn == null and client.session == null);
}
test "new session creates on control and keeps the current view on failure" {
    const a = testing.allocator;
    const current: ids.Id = "0123456789abcdef0123456789abcdef".*;
    const fresh = "fedcba9876543210fedcba9876543210";
    var pair = try connectClientWithControl(a);
    defer pair.deinit();
    const client = pair.client;
    client.session = current;
    client.view_project = try a.dupe(u8, "/current/view project");

    // A malformed create reply stops before any endpoint is dialled.
    try pair.reply(1, "\"endpoint\":\"/nonexistent/thin/worker.sock\"");
    try std.testing.expectError(error.ProtocolError, client.manageNew(a));
    const first = try readFrameJson(&pair, a);
    defer first.deinit();
    try std.testing.expectEqualStrings("create", first.value.object.get("op").?.string);
    try std.testing.expectEqualStrings("/current/view project", first.value.object.get("project").?.string);
    try std.testing.expectEqual(current, client.session.?);

    // A valid identity still preserves the old view until the new worker joins.
    try pair.reply(2, "\"session\":\"" ++ fresh ++ "\",\"endpoint\":\"/nonexistent/thin/worker.sock\"");
    try std.testing.expectError(error.Transport, client.manageNew(a));
    const second = try readFrameJson(&pair, a);
    defer second.deinit();
    try std.testing.expectEqualStrings("create", second.value.object.get("op").?.string);
    try std.testing.expectEqual(current, client.session.?);
}
test "directory paths follow the selected project and remote HOME without shell expansion" {
    const a = testing.allocator;
    const io = testing.io;
    var fixture = try AttachEnv.init(a);
    defer fixture.deinit(a);
    const client = try Client.init(a, io, &fixture.env, .foreground, fixture.home, fixture.home);
    defer client.deinit();
    client.view_project = try a.dupe(u8, fixture.project);
    try fixture.tmp.dir.createDir(io, "project/ $HOME * ", .fromMode(0o700));
    try fixture.tmp.dir.symLink(io, "../project/ $HOME * ", "home/link", .{});
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "project/file", .data = "text" });
    for ([_][]const u8{ ".", "../project", "~/link/..", fixture.project }) |path| {
        const canonical = try client.directoryPath(a, path);
        defer a.free(canonical);
        try testing.expectEqualStrings(fixture.project, canonical);
    }
    const literal = try client.directoryPath(a, " $HOME * ");
    defer a.free(literal);
    try testing.expectEqualStrings(" $HOME * ", std.fs.path.basename(literal));
    for ([_][]const u8{ "~", "~/", "..//home" }) |path| {
        const home = try client.directoryPath(a, path);
        defer a.free(home);
        try testing.expectEqualStrings(fixture.home, home);
    }
    try testing.expectError(error.FileNotFound, client.directoryPath(a, "missing/.."));
    try testing.expectError(error.NotDir, client.directoryPath(a, "file"));
    for ([_][]const u8{ "", "x\x00y", "one\ntwo", "\xff" }) |invalid| try testing.expectError(error.InvalidPath, client.directoryPath(a, invalid));
    try testing.expect(client.workers == null and client.reg == null);
}
test "change directory rejects stale busy unsynchronized and pending approval; same project keeps the session" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    client.view_project = try a.dupe(u8, client.launcher);
    client.session = "0123456789abcdef0123456789abcdef".*;
    client.cache.valid = true;
    const action: remote_action.Action = .{ .manage = .{ .change_directory = "." } };
    try testing.expectError(error.StaleControl, client.perform(4, action));
    client.need_history = true;
    try testing.expectError(error.Unavailable, client.perform(5, action));
    client.need_history = false;
    client.cache.busy = true;
    try testing.expectError(error.Busy, client.perform(5, action));
    client.cache.busy = false;
    try expectNoFrame(&pair);
    for ([_][]const u8{
        "\"snapshot\":{\"epoch\":5,\"attached\":true,\"busy\":true,\"pending\":null}",
        "\"snapshot\":{\"epoch\":5,\"attached\":true,\"busy\":false,\"pending\":3}",
        "\"snapshot\":{\"epoch\":0,\"attached\":true,\"busy\":false,\"pending\":null}",
        "\"snapshot\":{\"epoch\":5,\"attached\":true,\"busy\":false,\"pending\":null,\"steering\":0,\"follow_up\":1}",
    }, [_]anyerror{ error.Busy, error.Busy, error.StaleControl, error.Busy }) |reply, expected| {
        try pair.reply(pair.nextId(), reply);
        try testing.expectError(expected, client.perform(5, action));
        const frame = try readFrameJson(&pair, a);
        defer frame.deinit();
        try testing.expectEqualStrings("snapshot", frame.value.object.get("op").?.string);
    }
    try pair.reply(pair.nextId(), "\"snapshot\":{\"epoch\":5,\"attached\":true,\"busy\":false,\"pending\":null,\"steering\":0,\"follow_up\":0}");
    var outcome = try client.perform(5, action);
    defer outcome.deinit(a);
    try testing.expect(!outcome.managed.switched);
    try testing.expectEqualStrings(client.view_project.?, outcome.managed.notice.?);
    try testing.expectEqual(@as(u64, 0), client.view_serial);
    try testing.expect(client.conn != null and client.workers == null and client.reg == null);
}
test "change directory preserves the old view and discards only its own first claim on a failed fresh candidate" {
    try expectDirectoryRollback(.failed_create_baseline, .{}); // first controller: non-forcing worker close
    try expectDirectoryRollback(.baseline, .{}); // prior controller: EOF only, no supervisor close
}
test "canceled incomplete candidate sends exactly one private close only for its first claim" {
    var first: p.Cancellation = .{};
    try expectDirectoryRollback(.failed_create_baseline, .{ .cancel = &first });
    var later: p.Cancellation = .{};
    try expectDirectoryRollback(.baseline, .{ .cancel = &later });
    var revoked: p.Cancellation = .{};
    try expectDirectoryRollback(.failed_create_baseline, .{ .cancel = &revoked, .taken_over = true });
}
fn expectDirectoryRollback(behavior: CandidatePeerCase, hooks: CandidatePeerHooks) !void {
    const a = testing.allocator;
    const io = testing.io;
    var fixture = try AttachEnv.init(a);
    defer fixture.deinit(a);
    var old = try pairOf(a);
    defer old.deinit();
    const client = old.client;
    client.mode = .connect;
    client.view_project = try a.dupe(u8, fixture.home);
    client.cache.valid = true;
    const current: ids.Id = "0123456789abcdef0123456789abcdef".*;
    client.session = current;
    const fd = client.conn.?.fd;
    const revision = client.publication_revision;
    const fresh: ids.Id = "fedcba9876543210fedcba9876543210".*;
    try client.pushEvent(.{ .string = "{\"t\":\"text\",\"v\":\"old history\"}" });
    var dir = try unix.Directory.resolveUnder(a, fixture.runtime, "workers", client.uid);
    defer dir.deinit();
    var listener = try unix.Listener.bind(a, &dir, "0123456789abcdef.sock", .{});
    defer listener.deinit();
    var control = try connectClientWithControl(a);
    defer control.deinit();
    client.control = control.client.control;
    control.client.control = null;
    try old.reply(1, "\"snapshot\":{\"epoch\":5,\"attached\":true,\"busy\":false,\"pending\":null,\"steering\":0,\"follow_up\":0}");
    var out = protocol.Out.init(a);
    defer out.deinit();
    try out.ok(2);
    try out.field("session", &fresh);
    try out.field("endpoint", listener.path);
    const reply = try out.finish();
    defer a.free(reply);
    try control.server.writeFrame(reply, .{ .io = io, .timeout_ms = 5_000 });
    client.wait_cancel = hooks.cancel;
    var task = try std.Io.concurrent(io, gatedCandidatePeer, .{ a, io, &listener, fresh, fixture.project, cli.WorkerOwner.daemon, behavior, hooks });
    var pending = true;
    defer if (pending) task.cancel(io) catch {};
    try testing.expectError(if (hooks.cancel != null) error.Canceled else error.Transport, client.manageChangeDirectory(a, "../project"));
    if (hooks.cancel) |token| try testing.expect(token.isRequested());
    const result = task.await(io);
    pending = false;
    try result;
    const create = try readFrameJson(&control, a);
    defer create.deinit();
    try testing.expectEqualStrings("create", create.value.object.get("op").?.string);
    try testing.expectEqualStrings(fixture.project, create.value.object.get("project").?.string);
    try testing.expect(create.value.object.get("resume") == null and create.value.object.get("restore_selection") == null);
    try testing.expectEqual(fd, client.conn.?.fd);
    try testing.expectEqual(current, client.session.?);
    try testing.expectEqualStrings(fixture.home, client.view_project.?);
    try testing.expectEqual(revision, client.publication_revision);
    try testing.expectEqual(@as(u64, 5), client.epoch);
    try testing.expectEqual(@as(usize, 1), client.pending.items.len); // old history was not cleared
    try expectNoFrame(&control);
}
test "directory commit refuses a candidate whose receiver saw EOF during the final old-owner snapshot" {
    const a = testing.allocator;
    const io = testing.io;
    var fixture = try AttachEnv.init(a);
    defer fixture.deinit(a);
    var old = try pairOf(a);
    defer old.deinit();
    const client = old.client;
    client.view_project = try a.dupe(u8, fixture.home);
    client.cache.valid = true;
    const current: ids.Id = "0123456789abcdef0123456789abcdef".*;
    client.session = current;
    client.cursor = 11;
    try client.pushEvent(.{ .string = "{\"t\":\"text\",\"v\":\"old history\"}" });
    const fd = client.conn.?.fd;
    const fresh: ids.Id = "fedcba9876543210fedcba9876543210".*;
    var dir = try unix.Directory.resolveUnder(a, fixture.runtime, "workers", client.uid);
    defer dir.deinit();
    var listener = try unix.Listener.bind(a, &dir, "0123456789abcdef.sock", .{});
    defer listener.deinit();
    var view: ?Client.Candidate = null;
    defer if (view) |*owned| owned.deinit(a);
    var gate = FinalSnapshotGate{ .old = &old };
    var task = try std.Io.concurrent(io, gatedCandidatePeer, .{ a, io, &listener, fresh, fixture.project, cli.WorkerOwner.foreground, CandidatePeerCase.good, CandidatePeerHooks{ .final_snapshot = &gate } });
    var pending = true;
    defer if (pending) task.cancel(io) catch {};
    const conn = try unix.connect(a, listener.path, client.uid, client.waitFor(join_timeout_ms));
    view = try client.openController(conn, fresh, null);
    try client.completeCandidate(&view.?, listener.path, fixture.project);
    gate.receiver.store(view.?.stream.?, .release);
    const commit = client.commitProject(&view.?, client.epoch);
    if (commit) |_| view = null else |_| {} // only adoption transfers controller ownership
    const result = task.await(io);
    pending = false;
    try result;
    try testing.expectError(error.ConnectionClosed, commit);
    try testing.expectEqual(fd, client.conn.?.fd);
    try testing.expectEqual(current, client.session.?);
    try testing.expectEqualStrings(fixture.home, client.view_project.?);
    try testing.expectEqual(@as(u64, 5), client.epoch);
    try testing.expectEqual(@as(u64, 11), client.cursor);
    try testing.expectEqual(@as(u64, 0), client.view_serial);
    try testing.expectEqual(@as(usize, 1), client.pending.items.len);
    try testing.expectEqualStrings("old history", client.pending.items[0].event.text);
}
test "standalone saved sessions and same-id resume follow the view project not launcher" {
    const a = testing.allocator;
    var fixture = try AttachEnv.init(a);
    defer fixture.deinit(a);
    const id: ids.Id = "abcdefabcdefabcdefabcdefabcdefab".*;
    try checkpointFor(&fixture, id);
    const client = try Client.init(a, testing.io, &fixture.env, .foreground, fixture.home, fixture.home);
    defer client.deinit();
    var none = try client.manageSavedSessions(a);
    defer none.deinit(a);
    try testing.expectEqual(@as(usize, 0), none.saved_sessions.?.len);
    client.view_project = try a.dupe(u8, fixture.project);
    var saved = try client.manageSavedSessions(a);
    defer saved.deinit(a);
    try testing.expectEqual(@as(usize, 1), saved.saved_sessions.?.len);
    try testing.expectEqual(id, saved.saved_sessions.?[0].id);
    var fds: [2]std.c.fd_t = undefined;
    if (testSocketPair(&fds) != 0) return error.SocketPairFailed;
    const creds: unix.Credentials = .{ .pid = 0, .uid = client.uid, .gid = @intCast(std.c.getgid()) };
    client.conn = unix.Connection.init(a, fds[0], creds);
    var peer = unix.Connection.init(a, fds[1], creds);
    defer peer.close();
    client.epoch = 2;
    client.session = id;
    var resumed = try client.manageResume(a, .{ .id = id });
    defer resumed.deinit(a);
    try testing.expect(!resumed.switched and client.reg == null and client.workers == null);
    try expectNoFrameOn(&peer);
}
test "connect settings stay on control and readiness comes from the owner" {
    const a = testing.allocator;
    var pair = try connectClientWithControl(a);
    defer pair.deinit();
    const client = pair.client;

    // login and its settings refresh both stay on control: no session is made.
    try pair.reply(1, "\"configured\":1");
    try pair.reply(2, "\"available\":true,\"model\":\"m2\",\"configured\":1");
    try Client.configureFn(@ptrCast(client), "test-key");

    const login = try readFrameJson(&pair, a);
    defer login.deinit();
    try std.testing.expectEqualStrings("login", login.value.object.get("op").?.string);
    try std.testing.expectEqualStrings(client.launcher, login.value.object.get("project").?.string);
    try std.testing.expect(login.value.object.get("epoch") == null);

    const settings = try readFrameJson(&pair, a);
    defer settings.deinit();
    try std.testing.expectEqualStrings("settings", settings.value.object.get("op").?.string);
    try std.testing.expectEqualStrings(client.launcher, settings.value.object.get("project").?.string);
    try std.testing.expect(settings.value.object.get("epoch") == null);

    try std.testing.expect(client.conn == null and client.workers == null);
    // Owner readiness enables the next explicit submit without pre-creating.
    try std.testing.expect(client.state.available);
    // A live control transport makes the launcher serve-able for its first
    // submit, but it is still not attached to any session.
    try std.testing.expect(client.snap.available);
    try std.testing.expect(!client.snap.attached);

    // A later projection without the field is fail-closed even on live control.
    // The failed snapshot refresh before it consumed envelope id 3 without a
    // frame, so this settings request is id 4.
    try pair.reply(4, "\"model\":\"m2\"");
    client.refreshSettings();
    client.rebuild();
    try std.testing.expect(!client.pubcfg.available);
    try std.testing.expect(!client.state.available);
    const refresh = try readFrameJson(&pair, a);
    defer refresh.deinit();
    try std.testing.expectEqualStrings("settings", refresh.value.object.get("op").?.string);

    // Metadata polling also uses the setup route and never creates a session.
    try pair.reply(5, "\"changed\":false");
    try std.testing.expect(!Client.pollModelsFn(@ptrCast(client), true));
    const poll = try readFrameJson(&pair, a);
    defer poll.deinit();
    try std.testing.expectEqualStrings("poll_metadata", poll.value.object.get("op").?.string);
    try std.testing.expectEqualStrings(client.launcher, poll.value.object.get("project").?.string);
    try std.testing.expect(poll.value.object.get("wait").?.bool);
    try std.testing.expect(client.conn == null and client.workers == null);
}
test "setup-only refresh gets progress on admission and completion on its existing metadata probe" {
    const a = testing.allocator;
    var pair = try connectClientWithControl(a);
    defer pair.deinit();
    const c = pair.client;
    try pair.reply(pair.nextId(), "\"metadata_refresh\":{\"generation\":4,\"revision\":1,\"origin\":\"manual\",\"phase\":\"started\",\"result\":\"pending\"}");
    try Client.refreshModelsFn(c);
    const start = try readFrameJson(&pair, a);
    defer start.deinit();
    try testing.expectEqualStrings("refresh_models", start.value.object.get("op").?.string);
    try testing.expectEqual(.started, c.state.metadata_refresh.phase);
    try expectNoFrame(&pair);
    const poll_id = pair.nextId();
    try pair.reply(poll_id, "\"changed\":true,\"metadata_refresh\":{\"generation\":4,\"revision\":2,\"origin\":\"manual\",\"phase\":\"finished\",\"result\":\"official_failed\"}");
    try pair.reply(poll_id + 1, "\"model\":\"unchanged\"");
    try testing.expect(Client.pollModelsFn(c, true));
    for ([_][]const u8{ "poll_metadata", "settings" }) |op| {
        const frame = try readFrameJson(&pair, a);
        defer frame.deinit();
        try testing.expectEqualStrings(op, frame.value.object.get("op").?.string);
    }
    try testing.expectEqual(.official_failed, c.state.metadata_refresh.result);
    try testing.expectEqual(.finished, c.state.metadata_refresh.phase);
    try testing.expect(c.conn == null and c.workers == null);
    try expectNoFrame(&pair);
}
