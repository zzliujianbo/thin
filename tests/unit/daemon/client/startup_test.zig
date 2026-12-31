test "managed session output preserves UTF-8 and cannot inject rows or terminal controls" {
    var buf: [256]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try listingCell(&out, "/项目\t甲\n乙\x1b[2J\u{202e}\xff");
    try testing.expectEqualStrings("/项目 甲 乙�[2J��", out.buffered());
    const row = try std.json.parseFromSlice(std.json.Value, testing.allocator,
        \\{"id":"0123456789abcdef0123456789abcdef","project":"/目录","title":"","state":"waiting_approval"}
    , .{});
    defer row.deinit();
    out.end = 0;
    try writeManagedSession(&out, row.value);
    try testing.expectEqualStrings("0123456789abcdef0123456789abcdef\t/目录\twaiting for approval\t-\n", out.buffered());
    row.value.object.getPtr("title").?.* = .{ .string = "进度—甲\t乙\n丙" };
    out.end = 0;
    try writeManagedSession(&out, row.value);
    try testing.expectEqualStrings("0123456789abcdef0123456789abcdef\t/目录\twaiting for approval\t进度—甲 乙 丙\n", out.buffered());
}

test "continue startup checks only the launcher checkpoint directory before discovery" {
    const a = testing.allocator;
    var fixture = try AttachEnv.init(a);
    defer fixture.deinit(a);
    const other: ids.Id = "abcdefabcdefabcdefabcdefabcdefab".*;
    try checkpointFor(&fixture, other);
    // 'home' is the empty launcher project; another project has a history.
    const client = try Client.init(a, testing.io, &fixture.env, .foreground, fixture.home, fixture.home);
    defer client.deinit();
    try testing.expectError(error.NoSessionToContinue, client.continueLatest());
    try testing.expect(client.reg == null and client.workers == null and client.dir == null and client.session == null);
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.statFile(testing.io, "home/.thin", .{}));
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.statFile(testing.io, "runtime/thin", .{}));
}

test "continue and picker refuse an unregistered locked checkpoint before worker creation" {
    const a = testing.allocator;
    var fixture = try AttachEnv.init(a);
    defer fixture.deinit(a);
    const id: ids.Id = "abcdefabcdefabcdefabcdefabcdefab".*;
    try checkpointFor(&fixture, id);
    var root = try fs.Root.open(a, testing.io, fixture.project);
    defer root.deinit();
    var writer = try resume_store.Lease.open(&root, id, true);
    defer writer.deinit();
    const client = try Client.init(a, testing.io, &fixture.env, .foreground, fixture.project, fixture.home);
    defer client.deinit();
    try testing.expectError(error.ContinueSessionBusy, client.continueLatest());
    try testing.expectError(error.SessionInUse, client.manageResume(a, .{ .id = id }));
    try testing.expect(client.workers == null and client.session == null and !client.worksFromDaemon());
    try testing.expect((try client.reg.?.resolve(a, id, fixture.project)) == null);
    if (@import("../platform/capabilities.zig").daemon) {
        client.mode = .connect;
        try testing.expectError(error.SessionInUse, client.manageResume(a, .{ .id = id, .project = fixture.project, .unindexed = true }));
        try testing.expect(client.control == null and client.workers == null and client.session == null);
    }
}

test "continue startup honors recorded ownership and never claims a verified foreground worker" {
    if (!@import("../platform/capabilities.zig").daemon) return error.SkipZigTest;
    const a = testing.allocator;
    const io = testing.io;
    for ([_]enum { foreground, bad_owner, daemon }{ .foreground, .bad_owner, .daemon }) |case| {
        var fixture = try AttachEnv.init(a);
        defer fixture.deinit(a);
        const id: ids.Id = "abcdefabcdefabcdefabcdefabcdefab".*;
        try checkpointFor(&fixture, id);
        var reg = try Registry.init(a, io, &fixture.env);
        defer reg.deinit();
        var daemon_listener = try unix.Listener.bind(a, &reg.runtime, control_socket, .{});
        defer daemon_listener.deinit();
        var workers = try unix.Directory.resolveUnder(a, reg.runtime.path, "workers", reg.uid);
        defer workers.deinit();
        var worker = try unix.Listener.bind(a, &workers, "0123456789abcdef.sock", .{});
        defer worker.deinit();
        const owner: cli.WorkerOwner = if (case == .daemon) .daemon else .foreground;
        try reg.register(.{ .id = id, .project = fixture.project, .owner = owner, .endpoint = worker.path, .owner_instance = "0123456789abcdef", .state = "running", .pid = @intCast(std.c.getpid()), .generation = 1 });
        var hello = try std.Io.concurrent(io, StartupProbe.serveHello, .{ &daemon_listener, true });
        defer hello.cancel(io) catch {};
        // record_pid's responder sends a valid hello and asserts EOF (no attach).
        const behavior: CandidatePeerCase = switch (case) {
            .foreground => .record_pid,
            .bad_owner => .owner,
            .daemon => .good,
        };
        var peer = try std.Io.concurrent(io, candidatePeer, .{ a, io, &worker, id, fixture.project, owner, behavior });
        defer peer.cancel(io) catch {};
        const client = try Client.init(a, io, &fixture.env, .foreground, fixture.project, fixture.home);
        defer client.deinit();
        switch (case) {
            .foreground => try testing.expectError(error.ContinueSessionBusy, client.continueLatest()),
            .bad_owner => try testing.expectError(error.OwnerMismatch, client.continueLatest()),
            .daemon => {
                try client.continueLatest();
                try testing.expectEqual(id, client.session.?);
                try testing.expectEqualStrings(fixture.project, client.view_project.?);
                client.loseView();
            },
        }
        try testing.expect(client.worksFromDaemon() and client.control != null);
        try testing.expect(!client.ownsAnyWorker());
        try peer.await(io);
        try hello.await(io);
    }
}

test "cold resume refines only matching startup errors on the create reply" {
    const id: ids.Id = "abcdefabcdefabcdefabcdefabcdefab".*;
    for ([_]struct { category: []const u8, name: []const u8, expected: anyerror }{
        .{ .category = "internal", .name = "InvalidResumeLength", .expected = error.InvalidResumeLength },
        .{ .category = "internal", .name = "AccessDenied", .expected = error.AccessDenied },
        .{ .category = "internal", .name = "ReadOnlyFileSystem", .expected = error.ReadOnlyFileSystem },
        .{ .category = "unavailable", .name = "SessionInUse", .expected = error.SessionInUse },
        .{ .category = "unavailable", .name = "InvalidResumeLength", .expected = error.Unavailable },
        .{ .category = "unsupported", .name = "FutureCause", .expected = error.Unsupported },
        .{ .category = "future_category", .name = "InvalidResumeLength", .expected = error.RemoteFailure },
        .{ .category = "internal", .name = "ProjectNotWritable", .expected = error.ProjectNotWritable },
        .{ .category = "internal", .name = "InvalidResumeMagic", .expected = error.InvalidResumeMagic },
        .{ .category = "internal", .name = "ResumeNotFound", .expected = error.ResumeNotFound },
        .{ .category = "internal", .name = "ConfigurationUnavailable", .expected = error.ConfigurationUnavailable },
    }) |case| {
        var pair = try connectClientWithControl(testing.allocator);
        defer pair.deinit();
        try pair.replyErrorNamed(1, case.category, case.name);
        try testing.expectError(case.expected, pair.client.resumeSession("/project", id, .daemon, .startup));
        try pair.replyErrorNamed(2, case.category, case.name);
        try testing.expectError(case.expected, pair.client.resumeSession("/project", id, .daemon, .{ .picker = null }));
        try pair.replyErrorNamed(3, case.category, case.name);
        try testing.expectError(case.expected, pair.client.startSession("/project", 0));
        try testing.expect(pair.client.session == null);
    }
}

test "continue startup cleans up only the verified newly created daemon candidate" {
    const a = testing.allocator;
    const io = testing.io;
    var fixture = try AttachEnv.init(a);
    defer fixture.deinit(a);
    var dir = try unix.Directory.resolve(a, &fixture.env, @intCast(std.c.getuid()));
    defer dir.deinit();
    var listener = try unix.Listener.bind(a, &dir, "worker.sock", .{});
    defer listener.deinit();
    const id: ids.Id = "abcdefabcdefabcdefabcdefabcdefab".*;
    for ([_]bool{ false, true }) |matching_pid| {
        var pair = try connectClientWithControl(a);
        defer pair.deinit();
        const pid = std.c.getpid() + @as(c_int, if (matching_pid) 0 else 1);
        const reply = try std.fmt.allocPrint(a, "\"session\":\"{s}\",\"endpoint\":\"{s}\",\"pid\":{d}", .{ id, listener.path, pid });
        defer a.free(reply);
        try pair.reply(1, reply);
        if (matching_pid) {
            // This responder requires exactly one non-forced close on the
            // epoch-1 controller when its initial history cannot be adopted.
            var peer = try std.Io.concurrent(io, candidatePeer, .{ a, io, &listener, id, fixture.project, cli.WorkerOwner.daemon, CandidatePeerCase.failed_create_baseline });
            defer peer.cancel(io) catch {};
            try testing.expectError(error.BadRequest, pair.client.resumeSession(fixture.project, id, .daemon, .startup));
            try peer.await(io);
        } else {
            try testing.expectError(error.PeerPidMismatch, pair.client.resumeSession(fixture.project, id, .daemon, .startup));
            const wait: unix.Wait = .{ .io = io, .timeout_ms = 500 };
            var other = try listener.accept(wait);
            defer other.close();
            try testing.expect((try other.readFrame(wait)) == null); // not even hello
        }
        const request = try readFrameJson(&pair, a);
        defer request.deinit();
        try testing.expectEqualStrings("create", request.value.object.get("op").?.string);
        try testing.expectEqualStrings(fixture.project, request.value.object.get("project").?.string);
        try testing.expectEqualStrings(&id, request.value.object.get("resume").?.string);
        try expectNoFrame(&pair);
        try testing.expect(pair.client.session == null and !pair.client.ownsAnyWorker());
    }
}

test "new session reconnects after idle control EOF but never repeats a delivered create" {
    const a = testing.allocator;
    const io = testing.io;
    var fixture = try AttachEnv.init(a);
    defer fixture.deinit(a);
    var pair = try connectClientWithControl(a);
    defer pair.deinit();
    const client = pair.client;
    client.dir = try unix.Directory.resolve(a, &fixture.env, client.uid);
    client.required_daemon_pid = @intCast(std.c.getpid());
    client.session = "0123456789abcdef0123456789abcdef".*;
    client.view_project = try a.dupe(u8, fixture.project);
    pair.closeServer(); // The supervisor expired the idle control slot.

    var listener = try unix.Listener.bind(a, &client.dir.?, control_socket, .{});
    defer listener.deinit();
    var worker = try unix.Listener.bind(a, &client.dir.?, "worker.sock", .{});
    defer worker.deinit();
    const id: ids.Id = "abcdefabcdefabcdefabcdefabcdefab".*;
    var server = try Io.concurrent(io, StartupProbe.serveCreates, .{ &listener, fixture.project, id, worker.path });
    defer server.cancel(io) catch {};
    var peer = try Io.concurrent(io, candidatePeer, .{ a, io, &worker, id, fixture.project, cli.WorkerOwner.daemon, CandidatePeerCase.good });
    defer peer.cancel(io) catch {};
    var outcome = try client.manageNew(a);
    defer outcome.deinit(a);
    try testing.expect(outcome.switched);
    try testing.expectEqual(id, client.session.?);

    // This time the supervisor reads create but drops the reply. Its outcome
    // is unknown, so keep the current view and never send the request again.
    try testing.expectError(error.Transport, client.manageNew(a));
    try testing.expectEqual(id, client.session.?);
    try server.await(io);
    try StartupProbe.expectQuiet(&listener);
    client.loseView();
    try peer.await(io);
}

test "new session never reconnects after a partial control write" {
    const a = testing.allocator;
    var fixture = try AttachEnv.init(a);
    defer fixture.deinit(a);
    var pair = try connectClientWithControl(a);
    defer pair.deinit();
    const client = pair.client;
    client.dir = try unix.Directory.resolve(a, &fixture.env, client.uid);
    var listener = try unix.Listener.bind(a, &client.dir.?, control_socket, .{});
    defer listener.deinit();
    client.wait_progress_context = &pair;
    client.wait_progress_fn = struct {
        fn tick(raw: ?*anyopaque) !void {
            const sockets: *Pair = @ptrCast(@alignCast(raw.?));
            // Drop the connection between the frame header and its payload.
            if (sockets.client.control.?.write_progress != 0) sockets.closeServer();
        }
    }.tick;
    try testing.expectError(error.Transport, client.manageNew(a));
    try testing.expect(pair.server.fd == -1 and client.control == null);
    try StartupProbe.expectQuiet(&listener);
}

test "SSH control requires its live parent daemon and never falls back on absent or replaced endpoint" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var fixture = try AttachEnv.init(a);
    defer fixture.deinit(a);
    const client = try Client.init(a, testing.io, &fixture.env, .connect, fixture.project, fixture.home);
    defer client.deinit();
    try testing.expect(!try client.connectDaemonControl()); // ordinary launcher only
    client.required_daemon_pid = @intCast(std.os.linux.getpid() + 1);
    try testing.expectError(error.DaemonUnavailable, client.connectDaemonControl());
    // Same UID and valid pathname still cannot impersonate the SSH parent.
    var listener = try unix.Listener.bind(a, try client.runtimeDirectory(), control_socket, .{});
    defer listener.deinit();
    try testing.expectError(error.PeerPidMismatch, client.connectDaemonControl());
    var peer = try listener.accept(.{ .io = testing.io, .timeout_ms = 500 });
    defer peer.close();
    try testing.expect((try peer.readFrame(.{ .io = testing.io, .timeout_ms = 500 })) == null); // no hello/create
    try testing.expect(client.control == null and client.workers == null);
}

const StartupProbe = struct {
    fn largeAccount(_: u32, pw: *std.c.passwd, _: [*]u8, len: usize, result: *?*std.c.passwd) c_int {
        if (len <= 16 * 1024) return @backingInt(std.c.E.RANGE);
        pw.dir = "/synthetic/account";
        result.* = pw;
        return 0;
    }

    fn noAccount(_: u32, _: *std.c.passwd, _: [*]u8, _: usize, result: *?*std.c.passwd) c_int {
        result.* = null;
        return 0;
    }

    fn lookupFailed(_: u32, _: *std.c.passwd, _: [*]u8, _: usize, _: *?*std.c.passwd) c_int {
        return @backingInt(std.c.E.IO);
    }

    fn discover(client: *Client, base: []const u8) !bool {
        return client.connectAtStartup(base, lookupFailed);
    }

    fn serviceBase(fixture: *AttachEnv) ![]u8 {
        try fixture.tmp.dir.createDir(testing.io, "service", .fromMode(0o700));
        return std.fs.path.join(testing.allocator, &.{ std.fs.path.dirname(fixture.runtime).?, "service" });
    }

    fn serveHello(listener: *unix.Listener, daemon: bool) !void {
        const wait: unix.Wait = .{ .io = testing.io, .timeout_ms = 2_000 };
        var peer = try listener.accept(wait);
        defer peer.close();
        try answerHello(&peer, wait, daemon);
    }

    fn answerHello(peer: *unix.Connection, wait: unix.Wait, daemon: bool) !void {
        const a = testing.allocator;
        const bytes = (try peer.readFrame(wait)) orelse return error.MissingHello;
        defer a.free(bytes);
        var hello = try protocol.parseRequest(a, bytes);
        defer hello.deinit();
        try testing.expectEqual(protocol.Op.hello, hello.op);
        var out = protocol.Out.init(a);
        defer out.deinit();
        try out.ok(hello.id);
        try out.field("protocol", protocol.version);
        try out.field("daemon", daemon);
        const reply = try out.finish();
        defer a.free(reply);
        try peer.writeFrame(reply, wait);
    }

    fn serveCreates(listener: *unix.Listener, project: []const u8, id: ids.Id, endpoint: []const u8) !void {
        const a = testing.allocator;
        const wait: unix.Wait = .{ .io = testing.io, .timeout_ms = 2_000 };
        var peer = try listener.accept(wait);
        defer peer.close();
        try answerHello(&peer, wait, true);
        for (0..2) |i| {
            const bytes = (try peer.readFrame(wait)) orelse return error.MissingCreate;
            defer a.free(bytes);
            var create = try protocol.parseRequest(a, bytes);
            defer create.deinit();
            try testing.expectEqual(protocol.Op.create, create.op);
            try testing.expectEqualStrings(project, create.optionalString("project").?);
            if (i == 1) return;
            var out = try protocol.Out.initOk(a, create.id);
            defer out.deinit();
            try out.field("session", &id);
            try out.field("endpoint", endpoint);
            const reply = try out.finish();
            defer a.free(reply);
            try peer.writeFrame(reply, wait);
        }
    }

    fn connect(client: *Client, base: []const u8, listener: *unix.Listener, daemon: bool) !bool {
        var server = try std.Io.concurrent(testing.io, serveHello, .{ listener, daemon });
        const result = discover(client, base);
        try server.await(testing.io);
        return result;
    }

    fn expectQuiet(listener: *unix.Listener) !void {
        if (try listener.acceptStep()) |connection| {
            var peer = connection;
            defer peer.close();
            return error.UnexpectedConnection;
        }
    }

    fn expectDir(client: *Client, fixture: *AttachEnv, base: []const u8) !void {
        // Do not let runtimeDirectory() lazily recreate a lost selection.
        try testing.expect(client.dir != null or client.reg != null);
        const dir = try client.runtimeDirectory();
        try testing.expectEqualStrings(base, std.fs.path.dirname(dir.path).?);
        try testing.expectEqualStrings("thin", std.fs.path.basename(dir.path));
        // Choosing the control endpoint must not reroute subsequent environment users.
        const env = client.environ orelse return error.MissingEnvironment;
        try testing.expectEqualStrings(fixture.runtime, env.get("XDG_RUNTIME_DIR").?);
        try testing.expectEqualStrings(fixture.home, env.get("HOME").?);
        try testing.expect(client.workers == null);
    }
};

test "startup daemon discovery accepts service hello only after a missing or stale primary" {
    const a = testing.allocator;
    for ([_]bool{ false, true }) |stale| {
        var fixture = try AttachEnv.init(a);
        defer fixture.deinit(a);
        const base = try StartupProbe.serviceBase(&fixture);
        defer a.free(base);
        const client = try Client.init(a, testing.io, &fixture.env, .connect, fixture.project, fixture.home);
        defer client.deinit();
        var primary = try unix.Directory.resolveBase(a, fixture.runtime, client.uid);
        defer primary.deinit();
        var old: ?unix.Listener = if (stale) try unix.Listener.bind(a, &primary, control_socket, .{}) else null;
        if (old) |*listener| listener.close(); // keep the socket inode, no accepting peer
        defer if (old) |*listener| listener.deinit();
        var service = try unix.Directory.resolveBase(a, base, client.uid);
        defer service.deinit();
        var listener = try unix.Listener.bind(a, &service, control_socket, .{});
        defer listener.deinit();

        try testing.expect(try StartupProbe.connect(client, base, &listener, true));
        try StartupProbe.expectDir(client, &fixture, base);
        try testing.expect(client.control != null);
        const reg = try client.ensureRegistry(); // /resume must search the discovered service runtime
        try testing.expectEqualStrings(service.path, reg.runtime.path);
        try testing.expect(service.identity.eql(reg.runtime.identity));
        try testing.expect(client.dir == null);
        client.closeControl();
        var rehello = try std.Io.concurrent(testing.io, StartupProbe.serveHello, .{ &listener, true });
        const reconnected = client.connectDaemonControl();
        try rehello.await(testing.io);
        try testing.expect(try reconnected);
        client.closeControl();
        listener.close();
        if (old) |*stale_listener| stale_listener.deinit();
        old = null;
        var revived = try unix.Listener.bind(a, &primary, control_socket, .{});
        defer revived.deinit();
        // Reconnect only to the selected service; do not discover the revived primary.
        try testing.expect(!try client.connectDaemonControl());
        try StartupProbe.expectQuiet(&revived);
        try testing.expect((try client.runtimeDirectory()) == &reg.runtime);
        try StartupProbe.expectDir(client, &fixture, base);
    }
}

test "startup daemon discovery prefers primary and never bypasses a bad primary hello or socket" {
    const a = testing.allocator;
    for ([_]enum { good, bad_hello, regular_file }{ .good, .bad_hello, .regular_file }) |case| {
        var fixture = try AttachEnv.init(a);
        defer fixture.deinit(a);
        const base = try StartupProbe.serviceBase(&fixture);
        defer a.free(base);
        const client = try Client.init(a, testing.io, &fixture.env, .connect, fixture.project, fixture.home);
        defer client.deinit();
        var primary = try unix.Directory.resolveBase(a, fixture.runtime, client.uid);
        defer primary.deinit();
        var service = try unix.Directory.resolveBase(a, base, client.uid);
        defer service.deinit();
        var unused = try unix.Listener.bind(a, &service, control_socket, .{});
        defer unused.deinit();
        if (case == .regular_file) {
            try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "runtime/thin/" ++ control_socket, .data = "not a daemon" });
            try testing.expectError(error.NotASocket, StartupProbe.discover(client, base));
        } else {
            var listener = try unix.Listener.bind(a, &primary, control_socket, .{});
            defer listener.deinit();
            const result = StartupProbe.connect(client, base, &listener, case == .good);
            if (case == .good) try testing.expect(try result) else try testing.expectError(error.NotDaemonHello, result);
        }
        try StartupProbe.expectQuiet(&unused);
        try StartupProbe.expectDir(client, &fixture, fixture.runtime);
        try testing.expectEqual(case == .good, client.control != null);
    }
}

test "startup daemon discovery leaves primary selected when service is missing stale or invalid" {
    const a = testing.allocator;
    for ([_]enum { no_leaf, empty, stale, insecure, regular_file, bad_hello }{ .no_leaf, .empty, .stale, .insecure, .regular_file, .bad_hello }) |case| {
        var fixture = try AttachEnv.init(a);
        defer fixture.deinit(a);
        const base = try StartupProbe.serviceBase(&fixture);
        defer a.free(base);
        const client = try Client.init(a, testing.io, &fixture.env, .connect, fixture.project, fixture.home);
        defer client.deinit();
        if (case == .no_leaf) {
            try testing.expect(!try StartupProbe.discover(client, base));
            try testing.expectError(error.FileNotFound, fixture.tmp.dir.statFile(testing.io, "service/thin", .{}));
        } else {
            var service = try unix.Directory.resolveBase(a, base, client.uid);
            defer service.deinit();
            switch (case) {
                .empty => try testing.expect(!try StartupProbe.discover(client, base)),
                .insecure => {
                    try testing.expectEqual(@as(c_int, 0), std.c.fchmod(service.fd, 0o755));
                    try testing.expectError(error.InsecurePermissions, StartupProbe.discover(client, base));
                },
                .regular_file => {
                    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "service/thin/" ++ control_socket, .data = "not a daemon" });
                    try testing.expectError(error.NotASocket, StartupProbe.discover(client, base));
                },
                .stale, .bad_hello => {
                    var listener = try unix.Listener.bind(a, &service, control_socket, .{});
                    defer listener.deinit();
                    if (case == .stale) {
                        listener.close();
                        try testing.expect(!try StartupProbe.discover(client, base));
                    } else try testing.expectError(error.NotDaemonHello, StartupProbe.connect(client, base, &listener, false));
                },
                .no_leaf => unreachable,
            }
        }
        try testing.expect(client.control == null);
        try StartupProbe.expectDir(client, &fixture, fixture.runtime);
    }
}

test "startup daemon discovery skips only a foreign service base, not a foreign primary" {
    const a = testing.allocator;
    var fixture = try AttachEnv.init(a);
    defer fixture.deinit(a);
    const base = try StartupProbe.serviceBase(&fixture);
    defer a.free(base);
    const client = try Client.init(a, testing.io, &fixture.env, .foreground, fixture.project, fixture.home);
    defer client.deinit();
    const me = client.uid;
    client.uid ^= 1; // synthetic expected UID, no ownership or process credentials changed
    try testing.expectError(error.NotOwned, StartupProbe.discover(client, base));
    try testing.expect(client.dir == null);
    // Supply the already validated primary; only the optional base is foreign.
    client.dir = try unix.Directory.resolveBase(a, fixture.runtime, me);
    try testing.expect(!try StartupProbe.discover(client, base));
    try StartupProbe.expectDir(client, &fixture, fixture.runtime);
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.statFile(testing.io, "service/thin", .{}));
    try fixture.tmp.dir.symLink(testing.io, "service", "alias", .{});
    const alias = try std.fs.path.join(a, &.{ std.fs.path.dirname(base).?, "alias" });
    defer a.free(alias);
    try testing.expectError(error.SymlinkNotAllowed, StartupProbe.discover(client, alias));
}

test "startup daemon discovery rejects a foreign leaf inside an applicable service base" {
    const a = testing.allocator;
    var fixture = try AttachEnv.init(a);
    defer fixture.deinit(a);
    const base = try StartupProbe.serviceBase(&fixture);
    defer a.free(base);
    const client = try Client.init(a, testing.io, &fixture.env, .foreground, fixture.project, fixture.home);
    defer client.deinit();
    var service = try unix.Directory.resolveBase(a, base, client.uid);
    defer service.deinit();
    // Only the empty leaf in this private fixture changes owner, never a live account or service.
    const same_group = std.math.maxInt(std.c.gid_t);
    if (std.c.fchown(service.fd, client.uid ^ 1, same_group) != 0) {
        if (std.c.errno(@as(c_int, -1)) == .PERM) return error.SkipZigTest;
        return error.FixtureChownFailed;
    }
    defer if (std.c.fchown(service.fd, client.uid, same_group) != 0) @panic("restore fixture ownership");
    try testing.expectError(error.NotOwned, StartupProbe.discover(client, base));
    try testing.expect(client.control == null);
}

test "startup daemon discovery refuses changed permissions or replacement after directory selection" {
    const a = testing.allocator;
    for ([_]bool{ false, true }) |registry_first| {
        var fixture = try AttachEnv.init(a);
        defer fixture.deinit(a);
        const base = try StartupProbe.serviceBase(&fixture);
        defer a.free(base);
        const client = try Client.init(a, testing.io, &fixture.env, .connect, fixture.project, fixture.home);
        defer client.deinit();
        var service = try unix.Directory.resolveBase(a, base, client.uid);
        defer service.deinit();
        var listener = try unix.Listener.bind(a, &service, control_socket, .{});
        defer listener.deinit();
        try testing.expect(try StartupProbe.connect(client, base, &listener, true));
        client.closeControl();
        if (registry_first) _ = try client.ensureRegistry();
        try testing.expectEqual(@as(c_int, 0), std.c.fchmod(service.fd, 0o755));
        try testing.expectError(error.InsecurePermissions, client.connectDaemonControl());
        try StartupProbe.expectQuiet(&listener);
        try testing.expectEqual(@as(c_int, 0), std.c.fchmod(service.fd, 0o700));
        try fixture.tmp.dir.rename("service/thin", fixture.tmp.dir, "service/old", testing.io);
        var replacement = try unix.Directory.resolveBase(a, base, client.uid);
        defer replacement.deinit();
        var other = try unix.Listener.bind(a, &replacement, control_socket, .{});
        defer other.deinit();
        try testing.expectError(error.DirectoryMoved, client.connectDaemonControl());
        if (!registry_first) try testing.expectError(error.DirectoryMoved, client.ensureRegistry());
        try testing.expect(service.identity.eql((try client.runtimeDirectory()).identity));
        try testing.expect(client.control == null);
        try StartupProbe.expectQuiet(&other);
    }
}

test "startup daemon discovery uses primary alone with isolated HOME and no injected base" {
    const a = testing.allocator;
    var fixture = try AttachEnv.init(a);
    defer fixture.deinit(a);
    const client = try Client.init(a, testing.io, &fixture.env, .connect, fixture.project, fixture.home);
    defer client.deinit();
    // This private HOME is not the account home, so null has no service candidate.
    try testing.expect(!try client.connectAtStartup(null, StartupProbe.largeAccount));
    try testing.expect(!try client.connectAtStartup(null, StartupProbe.noAccount));
    try testing.expectError(error.InputOutput, client.connectAtStartup(null, StartupProbe.lookupFailed));
    try StartupProbe.expectDir(client, &fixture, fixture.runtime);
    try testing.expect(client.control == null);
}

test "startup daemon discovery grows the passwd buffer for a matching HOME without connecting" {
    const a = testing.allocator;
    var fixture = try AttachEnv.init(a);
    defer fixture.deinit(a);
    const client = try Client.init(a, testing.io, &fixture.env, .connect, fixture.project, fixture.home);
    defer client.deinit();

    try fixture.env.put("HOME", "/synthetic/account/");
    try testing.expectEqualStrings("/run/thin-embedded", try client.accountServiceBase(StartupProbe.largeAccount) orelse return error.MissingServiceBase);
}

test "startup daemon discovery never contacts the service for an SSH parent" {
    const a = testing.allocator;
    var fixture = try AttachEnv.init(a);
    defer fixture.deinit(a);
    const base = try StartupProbe.serviceBase(&fixture);
    defer a.free(base);
    const client = try Client.init(a, testing.io, &fixture.env, .connect, fixture.project, fixture.home);
    defer client.deinit();
    var service = try unix.Directory.resolveBase(a, base, client.uid);
    defer service.deinit();
    var listener = try unix.Listener.bind(a, &service, control_socket, .{});
    defer listener.deinit();
    client.required_daemon_pid = @intCast(std.c.getpid()); // even this very peer cannot stand in for the primary
    try testing.expectError(error.DaemonUnavailable, StartupProbe.discover(client, base));
    try StartupProbe.expectQuiet(&listener);
    try StartupProbe.expectDir(client, &fixture, fixture.runtime);
    try testing.expect(client.control == null);
}

test "listing daemon discovery leaves absent XDG and tmp runtime directories untouched" {
    const a = testing.allocator;
    var fixture = try AttachEnv.init(a);
    defer fixture.deinit(a);
    const client = try Client.init(a, testing.io, &fixture.env, .connect, fixture.project, fixture.home);
    defer client.deinit();
    // NSS failures remain errors after a primary miss. For the public probe,
    // omit an absolute HOME to exclude the real account's service and NSS.
    try testing.expectError(error.InputOutput, client.discoverControl(.listing, null, StartupProbe.lookupFailed));
    try fixture.env.put("HOME", "");
    try testing.expect(!try client.connectForListing());
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.statFile(testing.io, "runtime/thin", .{}));
    try fixture.env.put("XDG_RUNTIME_DIR", "");
    // Private synthetic UID: never inspect the real user's runtime or socket.
    client.uid = @as(u32, @truncate(std.hash.Wyhash.hash(0, fixture.runtime))) | 0x80000000;
    const fallback = try std.fmt.allocPrint(a, "/tmp/thin-{d}", .{client.uid});
    defer a.free(fallback);
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.statFile(testing.io, fallback, .{}));
    try testing.expect(!try client.connectForListing());
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.statFile(testing.io, fallback, .{}));
    try testing.expect(client.dir == null and client.control == null and client.reg == null and client.workers == null);
}

test "listing daemon discovery selects service without creating a missing primary base or leaf" {
    const a = testing.allocator;
    for ([_]bool{ false, true }) |missing_base| {
        var fixture = try AttachEnv.init(a);
        defer fixture.deinit(a);
        if (missing_base) try fixture.tmp.dir.deleteDir(testing.io, "runtime");
        const base = try StartupProbe.serviceBase(&fixture);
        defer a.free(base);
        const client = try Client.init(a, testing.io, &fixture.env, .connect, fixture.project, fixture.home);
        defer client.deinit();
        var service = try unix.Directory.resolveBase(a, base, client.uid);
        defer service.deinit();
        var listener = try unix.Listener.bind(a, &service, control_socket, .{});
        defer listener.deinit();
        client.required_daemon_pid = @intCast(std.c.getpid());
        try testing.expectError(error.DaemonUnavailable, client.discoverControl(.listing, base, StartupProbe.lookupFailed));
        try StartupProbe.expectQuiet(&listener);
        client.required_daemon_pid = null;
        var server = try std.Io.concurrent(testing.io, StartupProbe.serveHello, .{ &listener, true });
        const result = client.discoverControl(.listing, base, StartupProbe.lookupFailed);
        try server.await(testing.io);
        try testing.expect(try result);
        try StartupProbe.expectDir(client, &fixture, base);
        try testing.expectError(error.FileNotFound, fixture.tmp.dir.statFile(testing.io, if (missing_base) "runtime" else "runtime/thin", .{}));
    }
}

test "listing daemon discovery rejects foreign insecure and symlinked explicit primary before fallback" {
    const a = testing.allocator;
    var fixture = try AttachEnv.init(a);
    defer fixture.deinit(a);
    const client = try Client.init(a, testing.io, &fixture.env, .connect, fixture.project, fixture.home);
    defer client.deinit();
    client.uid ^= 1;
    try testing.expectError(error.NotOwned, client.discoverControl(.listing, null, StartupProbe.lookupFailed));
    client.uid ^= 1;
    var runtime = try fixture.tmp.dir.openDir(testing.io, "runtime", .{ .iterate = true }); // fchmod needs a real directory fd, not O_PATH
    defer runtime.close(testing.io);
    try testing.expectEqual(@as(c_int, 0), std.c.fchmod(runtime.handle, 0o755));
    try testing.expectError(error.InsecurePermissions, client.discoverControl(.listing, null, StartupProbe.lookupFailed));
    try testing.expectEqual(@as(c_int, 0), std.c.fchmod(runtime.handle, 0o700));
    try runtime.symLink(testing.io, "absent", "thin", .{});
    try testing.expectError(error.SymlinkNotAllowed, client.discoverControl(.listing, null, StartupProbe.lookupFailed));
    try fixture.tmp.dir.rename("runtime", fixture.tmp.dir, "original", testing.io);
    try fixture.tmp.dir.symLink(testing.io, "original", "runtime", .{});
    try testing.expectError(error.SymlinkNotAllowed, client.discoverControl(.listing, null, StartupProbe.lookupFailed));
    try testing.expect(client.dir == null and client.control == null);
}
