test "an unreachable-but-present endpoint is never treated as dead" {
    const a = testing.allocator;
    var fixture = try AttachEnv.init(a);
    defer fixture.deinit(a);

    const client = try Client.init(a, testing.io, &fixture.env, .connect, fixture.project, fixture.home);
    defer client.deinit();
    var fds: [2]std.c.fd_t = undefined;
    if (testSocketPair(&fds) != 0) return error.SocketPairFailed;
    const peer: unix.Credentials = .{ .pid = 0, .uid = client.uid, .gid = @intCast(std.c.getgid()) };
    client.control = unix.Connection.init(a, fds[0], peer);
    var server = unix.Connection.init(a, fds[1], peer);
    defer server.close();
    client.reg = try Registry.init(a, testing.io, &fixture.env);

    const id: ids.Id = "fedcbafedcbafedcbafedcbafedcbafe".*;
    const endpoint = try std.fmt.allocPrint(a, "{s}/workers/fedcba9876543210.sock", .{client.reg.?.runtime.path});
    defer a.free(endpoint);
    // The endpoint path exists but is a plain file, not a socket: that is an
    // unreadable owner, never proof that the history is free.
    _ = try fixture.tmp.dir.createDirPathStatus(testing.io, "runtime/thin/workers", .fromMode(0o700));
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = endpoint, .data = "not a socket" });
    try client.reg.?.register(.{
        .id = id,
        .project = fixture.project,
        .endpoint = endpoint,
        .owner = .daemon,
        .owner_instance = "fedcba9876543210",
        .state = "running",
        .pid = @intCast(std.c.getpid()),
        .generation = 1,
    });
    var name_buf: [128]u8 = undefined;
    const checkpoint = try std.fmt.bufPrint(&name_buf, "project/.thin/sessions/{s}.session", .{id});
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = checkpoint, .data = "complete checkpoint" });

    try testing.expectError(error.Unavailable, client.manageResume(a, .{ .id = id, .project = fixture.project }));
    try expectNoFrameOn(&server);
    try std.testing.expect(client.conn == null);
}
test "resume rejects missing or mismatched project keys and restricts unindexed discovery to the current project" {
    const a = testing.allocator;
    var fixture = try AttachEnv.init(a);
    defer fixture.deinit(a);
    const client = try Client.init(a, testing.io, &fixture.env, .connect, fixture.project, fixture.home);
    defer client.deinit();
    client.reg = try Registry.init(a, testing.io, &fixture.env);
    const id: ids.Id = "abcdefabcdefabcdefabcdefabcdefab".*;
    const endpoint = try std.fmt.allocPrint(a, "{s}/workers/0123456789abcdef.sock", .{client.reg.?.runtime.path});
    defer a.free(endpoint);
    const other = try std.fmt.allocPrint(a, "{s}/other", .{fixture.home});
    defer a.free(other);
    try client.reg.?.register(.{
        .id = id,
        .project = other,
        .endpoint = endpoint,
        .owner = .daemon,
        .owner_instance = "0123456789abcdef",
        .state = "running",
        .pid = @intCast(std.c.getpid()),
        .generation = 1,
    });
    try checkpointFor(&fixture, id);
    try testing.expectError(error.SessionNotFound, client.manageResume(a, .{ .id = id }));
    try testing.expectError(error.SessionNotFound, client.manageResume(a, .{ .id = id, .project = fixture.project }));
    try testing.expectError(error.SessionNotFound, client.manageResume(a, .{ .id = id, .project = fixture.home, .unindexed = true }));
    client.mode = .foreground;
    try testing.expectError(error.SessionNotFound, client.manageResume(a, .{ .id = id, .project = other }));
    try testing.expect(client.conn == null and client.session == null);
}
test "record identity and watch admission failures never replace the current view or create" {
    const a = testing.allocator;
    const io = testing.io;
    for ([_]CandidatePeerCase{ .record_pid, .hello_pid, .owner, .no_watch, .watch_gone, .watch_eof, .watch_reject, .watch_timeout, .snapshot, .snapshot_identity, .snapshot_project, .snapshot_epoch, .baseline_epoch, .baseline, .good }) |behavior| {
        var fixture = try AttachEnv.init(a);
        defer fixture.deinit(a);
        const client = try Client.init(a, io, &fixture.env, .connect, fixture.project, fixture.home);
        defer client.deinit();
        client.candidate_timeout_ms = 250;
        const target: ids.Id = "abcdefabcdefabcdefabcdefabcdefab".*;
        const old_id: ids.Id = "fedcbafedcbafedcbafedcbafedcbafe".*;
        const creds: unix.Credentials = .{ .pid = 0, .uid = client.uid, .gid = @intCast(std.c.getgid()) };
        var old_fds: [2]std.c.fd_t = undefined;
        var control_fds: [2]std.c.fd_t = undefined;
        if (testSocketPair(&old_fds) != 0 or testSocketPair(&control_fds) != 0) return error.SocketPairFailed;
        client.conn = unix.Connection.init(a, old_fds[0], creds);
        var old_peer = unix.Connection.init(a, old_fds[1], creds);
        defer old_peer.close();
        client.control = unix.Connection.init(a, control_fds[0], creds);
        var control_peer = unix.Connection.init(a, control_fds[1], creds);
        defer control_peer.close();
        client.session = old_id;
        client.epoch = 5;
        client.cursor = 23;
        client.cache.valid = true;
        client.cache.task = 42;
        try client.pushEvent(.{ .string = "{\"t\":\"text\",\"v\":\"old history\"}" });
        try checkpointFor(&fixture, target);
        client.reg = try Registry.init(a, io, &fixture.env);
        var workers_dir = try unix.Directory.resolveUnder(a, client.reg.?.runtime.path, "workers", client.uid);
        defer workers_dir.deinit();
        var listener = try unix.Listener.bind(a, &workers_dir, "0123456789abcdef.sock", .{});
        defer listener.deinit();
        const real_pid: u32 = @intCast(std.c.getpid());
        try client.reg.?.register(.{
            .id = target,
            .project = fixture.project,
            .endpoint = listener.path,
            .owner = .daemon,
            .owner_instance = "0123456789abcdef",
            .state = "running",
            .pid = if (behavior == .record_pid) real_pid + 1 else real_pid,
            .generation = 1,
        });
        const old_fd = client.conn.?.fd;
        const revision = client.publication_revision;
        var task = try std.Io.concurrent(io, candidatePeer, .{ a, io, &listener, target, fixture.project, cli.WorkerOwner.daemon, behavior });
        var pending = true;
        defer if (pending) task.cancel(io) catch {};
        const rejection: anyerror = switch (behavior) {
            .no_watch => error.ProtocolMismatch,
            .good => error.CurrentSessionRunning, // source changes while candidate is prepared
            else => error.Unavailable,
        };
        try expectResumeRefusal(client, &old_peer, .{ .id = target, .project = fixture.project }, if (behavior == .good) &.{ false, true } else &.{false}, rejection);
        const result = task.await(io);
        pending = false;
        try result;
        try testing.expectEqual(old_fd, client.conn.?.fd);
        try testing.expectEqual(old_id, client.session.?);
        try testing.expectEqual(@as(u64, 5), client.epoch);
        try testing.expectEqual(@as(u64, 23), client.cursor);
        try testing.expect(client.cache.valid and client.cache.task == 42);
        try testing.expectEqual(@as(usize, 1), client.pending.items.len);
        try testing.expectEqual(revision, client.publication_revision);
        try testing.expect(client.workers == null);
        try expectNoFrameOn(&old_peer);
        try expectNoFrameOn(&control_peer); // zero create
        var quiet = [_]std.c.pollfd{.{ .fd = listener.fd, .events = std.c.POLL.IN, .revents = 0 }};
        try testing.expectEqual(@as(c_int, 0), std.c.poll(&quiet, 1, 40));
    }
}
test "malformed registry with live owner and checkpoint does not authorize a restore" {
    const a = testing.allocator;
    const io = testing.io;
    var fixture = try AttachEnv.init(a);
    defer fixture.deinit(a);
    const client = try Client.init(a, io, &fixture.env, .connect, fixture.project, fixture.home);
    defer client.deinit();
    client.reg = try Registry.init(a, io, &fixture.env);
    const target: ids.Id = "abcdefabcdefabcdefabcdefabcdefab".*;
    try checkpointFor(&fixture, target);
    var workers_dir = try unix.Directory.resolveUnder(a, client.reg.?.runtime.path, "workers", client.uid);
    defer workers_dir.deinit();
    var listener = try unix.Listener.bind(a, &workers_dir, "0123456789abcdef.sock", .{});
    defer listener.deinit();
    try client.reg.?.register(.{ .id = target, .project = fixture.project, .endpoint = listener.path, .owner = .daemon, .owner_instance = "0123456789abcdef", .state = "running", .pid = @intCast(std.c.getpid()), .generation = 1 });
    const key = registry.projectKey(fixture.project);
    const record_path = try std.fmt.allocPrint(a, "{s}/.thin/session-index/{s}/{s}.json", .{ fixture.home, key, target });
    defer a.free(record_path);
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = record_path, .data = "{broken" });
    const creds: unix.Credentials = .{ .pid = 0, .uid = client.uid, .gid = @intCast(std.c.getgid()) };
    var old_fds: [2]std.c.fd_t = undefined;
    var control_fds: [2]std.c.fd_t = undefined;
    if (testSocketPair(&old_fds) != 0 or testSocketPair(&control_fds) != 0) return error.SocketPairFailed;
    client.conn = unix.Connection.init(a, old_fds[0], creds);
    var old_peer = unix.Connection.init(a, old_fds[1], creds);
    defer old_peer.close();
    client.control = unix.Connection.init(a, control_fds[0], creds);
    var control_peer = unix.Connection.init(a, control_fds[1], creds);
    defer control_peer.close();
    const old_id: ids.Id = "fedcbafedcbafedcbafedcbafedcbafe".*;
    client.session = old_id;
    client.epoch = 5;
    const old_fd = client.conn.?.fd;
    var stop: p.Cancellation = .{};
    var contacted = std.atomic.Value(bool).init(false);
    var owner = try std.Io.concurrent(io, registryOwnerPeer, .{ a, io, &listener, target, &stop, &contacted });
    var owner_pending = true;
    defer if (owner_pending) {
        stop.cancel();
        owner.cancel(io) catch {};
    };
    var probe = try std.Io.concurrent(io, serveResumeProbes, .{ a, &old_peer, client.epoch, @as([]const bool, &.{false}) });
    const result = client.manageResume(a, .{ .id = target, .project = fixture.project });
    try probe.await(io);
    stop.cancel();
    const owner_result = owner.await(io);
    owner_pending = false;
    try owner_result;
    try testing.expect(!contacted.load(.acquire));
    if (result) |outcome| {
        var unexpected = outcome;
        unexpected.deinit(a);
        return error.TestUnexpectedResult;
    } else |_| {}
    try testing.expectEqual(old_fd, client.conn.?.fd);
    try testing.expectEqual(old_id, client.session.?);
    try testing.expectEqual(@as(u64, 5), client.epoch);
    try expectNoFrameOn(&old_peer);
    try expectNoFrameOn(&control_peer);
    var quiet = [_]std.c.pollfd{.{ .fd = listener.fd, .events = std.c.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(c_int, 0), std.c.poll(&quiet, 1, 40));
}
test "daemon resume disambiguates equal IDs across projects and preserves validated history" {
    const a = testing.allocator;
    const io = testing.io;
    var fixture = try AttachEnv.init(a);
    defer fixture.deinit(a);
    try fixture.tmp.dir.createDir(io, "other", .fromMode(0o700));
    const other = try std.fmt.allocPrint(a, "{s}/../other", .{fixture.project});
    defer a.free(other);
    // Registry projects are canonical, as real workers publish them.
    const project_b = try std.Io.Dir.cwd().realPathFileAlloc(io, other, a);
    defer a.free(project_b);
    const client = try Client.init(a, io, &fixture.env, .connect, fixture.project, fixture.home);
    var client_live = true;
    defer if (client_live) client.deinit();
    client.reg = try Registry.init(a, io, &fixture.env);
    const id: ids.Id = "abcdefabcdefabcdefabcdefabcdefab".*;
    try checkpointFor(&fixture, id);
    var workers_dir = try unix.Directory.resolveUnder(a, client.reg.?.runtime.path, "workers", client.uid);
    defer workers_dir.deinit();
    var a_listener = try unix.Listener.bind(a, &workers_dir, "0123456789abcdef.sock", .{});
    defer a_listener.deinit();
    var b_listener = try unix.Listener.bind(a, &workers_dir, "fedcba9876543210.sock", .{});
    defer b_listener.deinit();
    try client.reg.?.register(.{ .id = id, .project = project_b, .endpoint = b_listener.path, .owner = .daemon, .owner_instance = "fedcba9876543210", .state = "running", .pid = @intCast(std.c.getpid()), .generation = 1 });
    // Both project keys really exist. A is offline and B has no checkpoint.
    const gone = try std.fmt.allocPrint(a, "{s}/workers/aaaaaaaaaaaaaaaa.sock", .{client.reg.?.runtime.path});
    defer a.free(gone);
    try client.reg.?.register(.{ .id = id, .project = fixture.project, .endpoint = gone, .owner = .daemon, .owner_instance = "aaaaaaaaaaaaaaaa", .state = "running", .pid = @intCast(std.c.getpid()), .generation = 1 });
    var b_task = try std.Io.concurrent(io, gatedCandidatePeer, .{ a, io, &b_listener, id, project_b, cli.WorkerOwner.daemon, CandidatePeerCase.good, CandidatePeerHooks{ .source_replies = &.{ false, true, false, false } } });
    var b_pending = true;
    defer if (b_pending) b_task.cancel(io) catch {};
    var attached = try client.manageResume(a, .{ .id = id, .project = project_b, .title = .fromText("Project\nB") });
    defer attached.deinit(a);
    try testing.expect(attached.switched and attached.restored);
    try testing.expectEqualStrings("Resumed: Project B", attached.notice.?);
    try testing.expectEqualStrings(project_b, client.view_project.?);
    try testing.expectEqual(id, client.session.?);
    const serial_b = client.view_serial;
    const epoch_b = client.epoch;
    try QuotaFixture.settings(client, 1);
    try QuotaFixture.snapshot(client, 1, "2.20", 8, true);
    try QuotaFixture.expectDisplay(client, "2.20", 8, false);
    var same = try client.manageResume(a, .{ .id = id, .project = project_b });
    defer same.deinit(a);
    try testing.expect(!same.switched and !same.restored);
    try testing.expectEqualStrings("Already attached", same.notice.?);
    const creds: unix.Credentials = .{ .pid = 0, .uid = client.uid, .gid = @intCast(std.c.getgid()) };
    var fds: [2]std.c.fd_t = undefined;
    if (testSocketPair(&fds) != 0) return error.SocketPairFailed;
    client.control = unix.Connection.init(a, fds[0], creds);
    var daemon_peer = unix.Connection.init(a, fds[1], creds);
    defer daemon_peer.close();
    // A cold candidate can have a valid baseline while B becomes busy. Drop
    // only A's candidate sockets; a subsequent idle retry can still leave B.
    {
        var rejected = try std.Io.concurrent(io, candidatePeer, .{ a, io, &a_listener, id, fixture.project, cli.WorkerOwner.daemon, CandidatePeerCase.good });
        var rejected_pending = true;
        defer if (rejected_pending) rejected.cancel(io) catch {};
        var create = try std.Io.concurrent(io, createResumePeer, .{ a, io, &daemon_peer, id, fixture.project, a_listener.path });
        var pending = true;
        defer if (pending) create.cancel(io) catch {};
        try testing.expectError(error.CurrentSessionRunning, client.manageResume(a, .{ .id = id, .project = fixture.project }));
        const created = create.await(io);
        pending = false;
        try created;
        const discarded = rejected.await(io);
        rejected_pending = false;
        try discarded;
        try testing.expectEqual(serial_b, client.view_serial);
        try testing.expectEqualStrings(project_b, client.view_project.?);
        try testing.expectEqualStrings("initial history", client.pending.items[0].event.text);
    }
    client.cache.busy = true; // stale B watch; the source now confirms idle twice
    var a_task = try std.Io.concurrent(io, candidatePeer, .{ a, io, &a_listener, id, fixture.project, cli.WorkerOwner.daemon, CandidatePeerCase.good });
    var a_pending = true;
    defer if (a_pending) a_task.cancel(io) catch {};
    var create_task = try std.Io.concurrent(io, createResumePeer, .{ a, io, &daemon_peer, id, fixture.project, a_listener.path });
    var create_pending = true;
    defer if (create_pending) create_task.cancel(io) catch {};
    var resumed = try client.manageResume(a, .{ .id = id, .project = fixture.project });
    defer resumed.deinit(a);
    try testing.expect(resumed.switched and resumed.restored);
    try testing.expectEqualStrings("Resumed session abcdefab", resumed.notice.?);
    try testing.expectEqualStrings(fixture.project, client.view_project.?);
    try testing.expectEqual(id, client.session.?);
    try testing.expectEqual(epoch_b, client.epoch);
    try testing.expect(serial_b != client.view_serial);
    // Same session ID, control epoch, provider and binding number, different worker.
    try QuotaFixture.snapshot(client, 1, "1.10", 9, true);
    try QuotaFixture.expectDisplay(client, null, 9, false);
    try QuotaFixture.settings(client, 1);
    try QuotaFixture.expectDisplay(client, "1.10", 9, false);
    // The validated baseline is committed with the view, so a resumed notice
    // cannot be followed by a second failing history read.
    try testing.expect(!client.need_history);
    try testing.expectEqual(@as(usize, 1), client.pending.items.len);
    try testing.expect(client.pending.items[0].history_replay);
    const create_result = create_task.await(io);
    create_pending = false;
    try create_result;
    const b_result = b_task.await(io);
    b_pending = false;
    try b_result;
    // The candidate's copied validation frames were not consumed or ACKed.
    try client.pumpStream();
    try client.pumpStream();
    try testing.expect(!client.need_history);
    try testing.expectEqual(@as(usize, 1), client.pending.items.len);
    try testing.expectEqualStrings("initial history", client.pending.items[0].event.text);
    try testing.expect(client.pending.items[0].history_replay);
    try expectNoFrameOn(&daemon_peer);
    client.deinit();
    client_live = false;
    const a_result = a_task.await(io);
    a_pending = false;
    try a_result;
}
