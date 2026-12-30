test "resuming the attached session is a no-op with a caller-owned notice" {
    const a = testing.allocator;
    const session_id: ids.Id = "0123456789abcdef0123456789abcdef".*;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    client.session = session_id;
    client.view_project = try a.dupe(u8, client.launcher);
    const revision = client.publication_revision;
    var caller = testing.FailingAllocator.init(a, .{});
    {
        var outcome = try Client.manageFn(@ptrCast(client), caller.allocator(), .{ .@"resume" = .{ .id = session_id } });
        defer outcome.deinit(caller.allocator());
        try testing.expectEqualStrings("Already attached", outcome.notice.?);
        try testing.expect(!outcome.switched);
        try testing.expectEqual(@as(usize, 1), caller.allocations);
        try testing.expectEqual(@as(usize, "Already attached".len), caller.allocated_bytes);
    }
    try testing.expectEqual(caller.allocated_bytes, caller.freed_bytes);
    try testing.expect(client.conn != null);
    try testing.expectEqualDeep(@as(?ids.Id, session_id), client.session);
    try testing.expectEqual(@as(u64, 5), client.epoch);
    try testing.expectEqual(revision, client.publication_revision);
    try testing.expect(client.workers == null and client.reg == null and client.control == null);
    try expectNoFrame(&pair);
}
test "resume notice allocation failure precedes local restore and daemon create" {
    const a = testing.allocator;
    const current_id: ids.Id = "fedcbafedcbafedcbafedcbafedcbafe".*;
    const requested_id: ids.Id = "0123456789abcdef0123456789abcdef".*;
    for ([_]bool{ false, true }) |daemon| {
        var pair = if (daemon) try connectClientWithControl(a) else try pairOf(a);
        defer pair.deinit();
        const client = pair.client;
        if (!daemon) client.session = current_id;
        const session = client.session;
        const epoch = client.epoch;
        const revision = client.publication_revision;
        // A regression may reach the stub control socket, but must never
        // start a process or wait for a real daemon/API response.
        if (daemon) try pair.replyError(1, "busy");
        var caller = testing.FailingAllocator.init(a, .{ .fail_index = 0 });
        try testing.expectError(error.SessionNotFound, client.manageResume(caller.allocator(), .{ .id = @splat('g'), .project = if (daemon) client.launcher else null }));
        try testing.expect(!caller.has_induced_failure);
        try testing.expectError(error.OutOfMemory, Client.manageFn(@ptrCast(client), caller.allocator(), .{ .@"resume" = .{ .id = requested_id, .project = if (daemon) client.launcher else null } }));
        try testing.expect(caller.has_induced_failure);
        try testing.expectEqual(caller.allocated_bytes, caller.freed_bytes);
        try testing.expectEqualDeep(session, client.session);
        try testing.expectEqual(epoch, client.epoch);
        try testing.expectEqual(revision, client.publication_revision);
        try testing.expectEqual(!daemon, client.conn != null);
        try testing.expectEqual(daemon, client.control != null);
        try testing.expect(client.workers == null and client.reg == null);
        try expectNoFrame(&pair);
    }
}
fn expectResumeRefusal(client: *Client, source: *unix.Connection, target: session_client.ResumeTarget, states: []const bool, rejection: anyerror) !void {
    const io = testing.io;
    var peer = try std.Io.concurrent(io, serveResumeProbes, .{ testing.allocator, source, client.epoch, states });
    var pending = true;
    defer if (pending) peer.cancel(io) catch {};
    try testing.expectError(rejection, client.perform(client.epoch, .{ .manage = .{ .@"resume" = target } }));
    const result = peer.await(io);
    pending = false;
    try result;
}

test "resume source protocol and transport errors are not a running task" {
    const a = testing.allocator;
    var source = try pairOf(a);
    defer source.deinit();
    source.client.session = @splat('a');
    source.client.cache.busy = true;
    const action: remote_action.Action = .{ .manage = .{ .@"resume" = .{ .id = @splat('b') } } };
    for ([_][]const u8{
        "\"snapshot\":{\"epoch\":5,\"attached\":true,\"busy\":\"yes\"}",
        "\"snapshot\":{\"epoch\":0,\"attached\":true,\"busy\":true}",
    }, [_]anyerror{ error.ProtocolError, error.StaleControl }) |fields, expected| {
        try source.reply(source.nextId(), fields);
        try testing.expectError(expected, source.client.perform(5, action));
        const probe = try readFrameJson(&source, a);
        defer probe.deinit();
        try testing.expectEqualStrings("snapshot", probe.value.object.get("op").?.string);
        try testing.expect(source.client.reg == null);
    }
    source.closeServer();
    try testing.expectError(error.Transport, source.client.perform(5, action));
    try testing.expect(source.client.reg == null);
}

test "resume live owner allocation failure and occupied controller preserve the old view" {
    const a = testing.allocator;
    const io = testing.io;
    var fixture = try AttachEnv.init(a);
    defer fixture.deinit(a);
    const client = try Client.init(a, io, &fixture.env, .connect, fixture.project, fixture.home);
    defer client.deinit();
    const current: ids.Id = "fedcbafedcbafedcbafedcbafedcbafe".*;
    const target: ids.Id = "abcdefabcdefabcdefabcdefabcdefab".*;
    const peer: unix.Credentials = .{ .pid = 0, .uid = client.uid, .gid = @intCast(std.c.getgid()) };
    var old_fds: [2]std.c.fd_t = undefined;
    if (testSocketPair(&old_fds) != 0) return error.SocketPairFailed;
    client.conn = unix.Connection.init(a, old_fds[0], peer);
    var old_server = unix.Connection.init(a, old_fds[1], peer);
    defer old_server.close();
    client.session = current;
    client.epoch = 5;
    var control_fds: [2]std.c.fd_t = undefined;
    if (testSocketPair(&control_fds) != 0) return error.SocketPairFailed;
    client.control = unix.Connection.init(a, control_fds[0], peer);
    var control_server = unix.Connection.init(a, control_fds[1], peer);
    defer control_server.close();

    // Prepopulate only an owned registry; the client must not open it until
    // after its caller-owned notice has been allocated successfully.
    var reg = try Registry.init(a, io, &fixture.env);
    defer reg.deinit();
    var workers_dir = try unix.Directory.resolveUnder(a, reg.runtime.path, "workers", client.uid);
    defer workers_dir.deinit();
    var listener = try unix.Listener.bind(a, &workers_dir, "0123456789abcdef.sock", .{});
    defer listener.deinit();
    try reg.register(.{
        .id = target,
        .project = fixture.project,
        .endpoint = listener.path,
        .owner = .daemon,
        .owner_instance = "0123456789abcdef",
        .state = "running",
        .pid = @intCast(std.c.getpid()),
        .generation = 1,
    });
    const old_fd = client.conn.?.fd;
    const revision = client.publication_revision;
    var failing = testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try testing.expectError(error.OutOfMemory, client.manageResume(failing.allocator(), .{ .id = target, .project = fixture.project }));
    try testing.expect(failing.has_induced_failure and client.reg == null);
    try testing.expectEqual(old_fd, client.conn.?.fd);
    try testing.expectEqual(current, client.session.?);
    try testing.expectEqual(@as(u64, 5), client.epoch);
    try testing.expectEqual(revision, client.publication_revision);
    var quiet = [_]std.c.pollfd{.{ .fd = listener.fd, .events = std.c.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(c_int, 0), std.c.poll(&quiet, 1, 40));
    try expectNoFrameOn(&old_server);
    try expectNoFrameOn(&control_server);

    const selected: session_client.ResumeTarget = .{ .id = target, .project = fixture.project };
    client.cache.busy = false; // The watch has not published the running task yet.
    try expectResumeRefusal(client, &old_server, selected, &.{true}, error.CurrentSessionRunning);
    try testing.expect(client.reg == null);
    try testing.expectEqual(@as(c_int, 0), std.c.poll(&quiet, 1, 40));
    client.cache.busy = true; // The owner finished before its idle watch frame arrived.
    for ([_]bool{ false, true }) |named| {
        var task = try std.Io.concurrent(io, busyResumePeer, .{ a, io, &listener, target, named });
        var pending = true;
        defer if (pending) {
            task.cancel(io) catch {};
        };
        try expectResumeRefusal(client, &old_server, selected, &.{false}, if (named) error.ControllerAttached else error.Busy);
        const result = task.await(io);
        pending = false;
        try result;
    }
    try testing.expectEqual(old_fd, client.conn.?.fd);
    try testing.expectEqual(current, client.session.?);
    try testing.expectEqual(@as(u64, 5), client.epoch);
    try testing.expectEqual(revision, client.publication_revision);
    try testing.expect(client.workers == null);
    try testing.expectEqual(@as(c_int, 0), std.c.poll(&quiet, 1, 40));
    try expectNoFrameOn(&old_server);
    try expectNoFrameOn(&control_server);
}
test "resume never dials the previous runtime and only cold creates with a selected project checkpoint" {
    const a = testing.allocator;
    var fixture = try AttachEnv.init(a);
    defer fixture.deinit(a);

    const client = try Client.init(a, testing.io, &fixture.env, .connect, fixture.home, fixture.home);
    defer client.deinit();
    var fds: [2]std.c.fd_t = undefined;
    if (testSocketPair(&fds) != 0) return error.SocketPairFailed;
    const peer: unix.Credentials = .{ .pid = 0, .uid = client.uid, .gid = @intCast(std.c.getgid()) };
    client.control = unix.Connection.init(a, fds[0], peer);
    var server = unix.Connection.init(a, fds[1], peer);
    defer server.close();
    client.reg = try Registry.init(a, testing.io, &fixture.env);

    const id: ids.Id = "abcdefabcdefabcdefabcdefabcdefab".*;
    const record: registry.Record = .{
        .id = id,
        .project = fixture.project,
        .endpoint = try std.fmt.allocPrint(a, "{s}/workers/0123456789abcdef.sock", .{client.reg.?.runtime.path}),
        .owner = .daemon,
        .owner_instance = "0123456789abcdef",
        .state = "running",
        .pid = @intCast(std.c.getpid()),
        .generation = 1,
    };
    defer a.free(@constCast(record.endpoint));
    try client.reg.?.register(record);

    // Registered endpoint that no longer exists and no checkpoint: nothing may
    // start, and no owner is asked to create one. The registry lookup succeeded;
    // this is a missing archive, not a missing registry identity.
    try testing.expectError(error.ResumeNotFound, client.manageResume(a, .{ .id = id, .project = fixture.project }));
    try expectNoFrameOn(&server);

    // Existing but empty is a corrupt checkpoint, not a missing session. A
    // symlink is deliberately unreadable even to root. Neither creates a worker.
    const path = "project/.thin/sessions/" ++ id ++ ".session";
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = "" });
    try testing.expectError(error.InvalidResumeLength, client.manageResume(a, .{ .id = id, .project = fixture.project }));
    try fixture.tmp.dir.deleteFile(testing.io, path);
    try testing.expectEqual(@as(c_int, 0), std.c.symlinkat("missing", fixture.tmp.dir.handle, path));
    try testing.expectError(error.CheckpointUnreadable, client.manageResume(a, .{ .id = id, .project = fixture.project }));
    try fixture.tmp.dir.deleteFile(testing.io, path);
    try expectNoFrameOn(&server);

    // A different runtime now serves this HOME. Even a responding socket at
    // the historical pathname is outside the new runtime's authority.
    var old_workers = try unix.Directory.resolveUnder(a, client.reg.?.runtime.path, "workers", client.uid);
    defer old_workers.deinit();
    var listener = try unix.Listener.bind(a, &old_workers, "0123456789abcdef.sock", .{});
    defer listener.deinit();
    client.reg.?.deinit();
    client.reg = null;
    try fixture.env.put("XDG_RUNTIME_DIR", fixture.home);
    var empty = try client.manageSavedSessions(a);
    defer empty.deinit(a);
    try testing.expectEqual(@as(usize, 0), empty.saved_sessions.?.len);

    // Only a checkpoint permits a replacement via the current daemon.
    var name_buf: [128]u8 = undefined;
    const checkpoint = try std.fmt.bufPrint(&name_buf, "project/.thin/sessions/{s}.session", .{id});
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = checkpoint, .data = "complete checkpoint" });
    const create_reply = try std.fmt.allocPrint(a, "\"session\":\"{s}\",\"endpoint\":\"/nonexistent/thin/worker.sock\"", .{id});
    defer a.free(create_reply);
    const create_frame = try std.fmt.allocPrint(a, "{{\"v\":{d},\"id\":1,\"ok\":true,{s}}}", .{ protocol.version, create_reply });
    defer a.free(create_frame);
    try server.writeFrame(create_frame, .{ .io = std.testing.io, .timeout_ms = 5_000 });
    // The published endpoint does not exist, so the candidate attach fails; the
    // control request that asked for the resume is what this test proves.
    try testing.expectError(error.Transport, client.manageResume(a, .{ .id = id, .project = fixture.project }));
    const create = try readJsonFrame(&server, a);
    defer create.deinit();
    try std.testing.expectEqualStrings("create", create.value.object.get("op").?.string);
    try std.testing.expectEqualStrings(fixture.project, create.value.object.get("project").?.string);
    try std.testing.expectEqualStrings(&id, create.value.object.get("resume").?.string);
    var quiet = [_]std.c.pollfd{.{ .fd = listener.fd, .events = std.c.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(c_int, 0), std.c.poll(&quiet, 1, 40));
}
test "daemon picker reads managed activity once per page with exact project identity" {
    const a = std.testing.allocator;
    var pair = try connectClientWithControl(a);
    defer pair.deinit();
    pair.client.supports_managed_sessions = true;
    const id = "11111111111111111111111111111111";
    const wait: unix.Wait = .{ .io = std.testing.io, .timeout_ms = 500 };
    inline for (.{
        "\"id\":1,\"page\":0,\"more\":true,\"next\":2,\"sessions\":[{\"id\":\"" ++ id ++ "\",\"project\":\"/b\",\"state\":\"waiting_approval\",\"attached\":false}]",
        "\"id\":2,\"page\":2,\"more\":false,\"next\":0,\"sessions\":[{\"id\":\"" ++ id ++ "\",\"project\":\"/a\",\"state\":\"idle\",\"attached\":true},{\"id\":\"" ++ id ++ "\",\"project\":\"/c\",\"state\":\"idle\"}]",
    }) |body| try pair.server.writeFrame(std.fmt.comptimePrint("{{\"v\":{d},\"ok\":true,{s}}}", .{ protocol.version, body }), wait);
    var rows = [_]resume_store.Summary{
        .{ .id = id.*, .project = "/d", .modified_ms = 0 }, .{ .id = id.*, .project = "/c", .modified_ms = 0 },
        .{ .id = id.*, .project = "/b", .modified_ms = 0 }, .{ .id = id.*, .project = "/a", .modified_ms = 0 },
    };
    try pair.client.overlayManagedActivity(&rows, &pair.client.control.?, Io.Clock.awake.now(pair.client.io));
    for (rows, [_]@import("../core/session_metadata.zig").Activity{ .attached, .running, .unknown, .none }) |row, expected| try std.testing.expectEqual(expected, row.activity);
    for ([_]i64{ 0, 2 }) |page| {
        var req = try readFrameJson(&pair, a);
        defer req.deinit();
        try std.testing.expect(req.value.object.get("include_attachment").?.bool);
        try std.testing.expectEqual(page, req.value.object.get("page").?.integer);
    }
    // A later broken page cannot erase a known idle/detached observation or
    // turn a missing row into false evidence that its task has stopped.
    for (&rows) |*row| row.activity = .none;
    inline for (.{
        "\"id\":3,\"page\":0,\"more\":true,\"next\":2,\"sessions\":[{\"id\":\"" ++ id ++ "\",\"project\":\"/b\",\"state\":\"idle\",\"attached\":false},{\"id\":\"" ++ id ++ "\",\"project\":\"/a\",\"state\":\"running\",\"attached\":true}]",
        "\"id\":4,\"page\":2,\"more\":false,\"next\":8,\"sessions\":[]",
    }) |body| try pair.server.writeFrame(std.fmt.comptimePrint("{{\"v\":{d},\"ok\":true,{s}}}", .{ protocol.version, body }), wait);
    try std.testing.expectError(error.ProtocolError, pair.client.overlayManagedActivity(&rows, &pair.client.control.?, Io.Clock.awake.now(pair.client.io)));
    for (rows, [_]@import("../core/session_metadata.zig").Activity{ .running_attached, .none, .unknown, .unknown }) |row, expected| try std.testing.expectEqual(expected, row.activity);
    const last = pair.client.next_req;
    try pair.client.overlayManagedActivity(&rows, &pair.client.control.?, .{ .nanoseconds = 0 });
    try std.testing.expectEqual(last, pair.client.next_req);
    for (rows) |row| try std.testing.expectEqual(.unknown, row.activity);
}

test "daemon picker joins checkpoint metadata and live peers across projects without sending hello" {
    const a = testing.allocator;
    const io = testing.io;
    var fixture = try AttachEnv.init(a);
    defer fixture.deinit(a);
    const client = try Client.init(a, io, &fixture.env, .connect, fixture.home, fixture.home);
    defer client.deinit();
    client.reg = try Registry.init(a, io, &fixture.env);
    var workers = try unix.Directory.resolveUnder(a, client.reg.?.runtime.path, "workers", client.uid);
    defer workers.deinit();
    var listener = try unix.Listener.bind(a, &workers, "0123456789abcdef.sock", .{});
    defer listener.deinit();
    const gone = try std.fmt.allocPrint(a, "{s}/fedcba9876543210.sock", .{workers.path});
    defer a.free(gone);
    const live: ids.Id = "11111111111111111111111111111111".*;
    const saved: ids.Id = "22222222222222222222222222222222".*;
    const dead: ids.Id = "33333333333333333333333333333333".*;
    const foreground: ids.Id = "44444444444444444444444444444444".*;
    const mismatch: ids.Id = "55555555555555555555555555555555".*;
    try checkpointFor(&fixture, saved);
    try checkpointFor(&fixture, foreground);
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "project/.thin/sessions/22222222222222222222222222222222.title", .data = "Saved elsewhere" });
    for ([_]ids.Id{ live, saved, dead, foreground, mismatch }) |id| {
        const socket = std.mem.eql(u8, &id, &live) or std.mem.eql(u8, &id, &mismatch);
        const pid: u32 = @intCast(std.c.getpid());
        try client.reg.?.register(.{ .id = id, .project = if (socket) fixture.home else fixture.project, .endpoint = if (socket) listener.path else gone, .owner = if (std.mem.eql(u8, &id, &foreground)) .foreground else .daemon, .owner_instance = if (socket) "0123456789abcdef" else "fedcba9876543210", .state = "running", .pid = if (std.mem.eql(u8, &id, &mismatch)) pid + 1 else pid, .generation = 1 });
    }
    var outcome = try client.manageSavedSessions(a);
    defer outcome.deinit(a);
    const rows = outcome.saved_sessions.?;
    try testing.expectEqual(@as(usize, 3), rows.len);
    var live_count: usize = 0;
    var saved_count: usize = 0;
    var foreground_count: usize = 0;
    for (rows) |row| {
        if (std.mem.eql(u8, &row.id, &live)) {
            live_count += 1;
            try testing.expectEqualStrings(fixture.home, row.project.?);
        } else if (std.mem.eql(u8, &row.id, &foreground)) {
            foreground_count += 1;
            try testing.expectEqualStrings(fixture.project, row.project.?);
            try testing.expectEqual(.none, row.activity);
        } else {
            saved_count += 1;
            try testing.expectEqual(saved, row.id);
            try testing.expectEqualStrings(fixture.project, row.project.?);
            try testing.expectEqualStrings("Saved elsewhere", row.title.text());
        }
    }
    try testing.expectEqual(@as(usize, 1), live_count);
    try testing.expectEqual(@as(usize, 1), saved_count);
    try testing.expectEqual(@as(usize, 1), foreground_count);
    const wait: unix.Wait = .{ .io = io, .timeout_ms = 250 };
    for (0..2) |_| {
        var peer = try listener.accept(wait);
        defer peer.close();
        const message = try peer.readFrame(wait);
        defer if (message) |bytes| a.free(bytes);
        try testing.expect(message == null);
    }
    // A missing service cannot silently create a new foreground owner.
    try testing.expectError(error.Transport, client.manageResume(a, .{ .id = foreground, .project = fixture.project }));
    try testing.expect(client.conn == null and client.control == null and client.workers == null);
}
