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

test "continue startup refuses an unregistered locked checkpoint before worker creation" {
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
    try testing.expect(client.workers == null and client.session == null and !client.worksFromDaemon());
    try testing.expect((try client.reg.?.resolve(a, id, fixture.project)) == null);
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
        try testing.expectEqual(case == .daemon, client.worksFromDaemon());
        try testing.expectEqual(case == .daemon, client.control != null);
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
        try testing.expectError(case.expected, pair.client.resumeSession("/project", id, .startup));
        try pair.replyErrorNamed(2, case.category, case.name);
        try testing.expectError(case.expected, pair.client.resumeSession("/project", id, .{ .picker = null }));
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
            try testing.expectError(error.BadRequest, pair.client.resumeSession(fixture.project, id, .startup));
            try peer.await(io);
        } else {
            try testing.expectError(error.PeerPidMismatch, pair.client.resumeSession(fixture.project, id, .startup));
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
        const a = testing.allocator;
        const wait: unix.Wait = .{ .io = testing.io, .timeout_ms = 2_000 };
        var peer = try listener.accept(wait);
        defer peer.close();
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

test "usage and quota snapshot roundtrip uses original decimal and wide session counts" {
    const a = testing.allocator;
    const snapshot: protocol.Snapshot = .{
        .session = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".*,
        .project = "/test",
        .owner = .foreground,
        .usage_totals = .{ .input = std.math.maxInt(u64), .output = 2, .total = std.math.maxInt(u64), .incomplete = true },
        .quota = .{ .provider = .deepseek, .status = .ready, .available = true, .cny = try quota_view.Amount.parse("26.80000"), .updated_unix = 1700000000, .stale = true },
    };
    var window = snapshot;
    window.quota = .{ .provider = .openai_codex, .status = .ready, .primary = .{ .used_percent = 100, .duration_seconds = 18000, .reset_unix = 1700018000 }, .secondary = .{ .used_percent = 80 } };
    for ([_]protocol.Snapshot{ snapshot, window }) |sample| {
        var out = protocol.Out.init(a);
        defer out.deinit();
        try out.ok(1);
        try protocol.encodeSnapshot(&out, sample);
        const frame = try out.finish();
        defer a.free(frame);
        var reply = try parseObject(a, frame);
        defer reply.deinit();
        const map = reply.field("snapshot").?.object;
        try testing.expectEqualDeep(sample.usage_totals, try decodeSessionTotals(map));
        try testing.expectEqualDeep(sample.quota, try decodeQuota(map));
    }
    const empty: std.json.ObjectMap = .empty;
    try testing.expect((try decodeSessionTotals(empty)).incomplete);
    try testing.expectEqual(quota_view.Status.unsupported, (try decodeQuota(empty)).status);
}

test "watch projects recording failures independently and never adopts arbitrary peer error text" {
    var pair = try pairOf(testing.allocator);
    defer pair.deinit();
    const client = pair.client;
    client.session = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".*;
    var out = protocol.Out.init(testing.allocator);
    defer out.deinit();
    try out.ok(1);
    try protocol.encodeSnapshot(&out, .{ .session = client.session.?, .epoch = client.epoch, .project = "/fixture", .owner = .foreground, .log_error = error.SensitiveSelection, .checkpoint_error = error.ResumeConflict, .title_error = error.IsDir });
    const bytes = try out.finish();
    defer testing.allocator.free(bytes);
    var reply = try parseObject(testing.allocator, bytes);
    defer reply.deinit();
    const map = &reply.object.getPtr("snapshot").?.object;
    try client.adoptSnapshotMode(&reply, true);
    const view = try client.exportProjection();
    defer view.deinit();
    try testing.expectEqual(error.SensitiveSelection, view.state.log_error.?);
    try testing.expectEqual(error.ResumeConflict, view.state.checkpoint_error.?);
    try testing.expectEqual(error.IsDir, view.state.title_error.?);
    map.getPtr("title_error").?.* = .{ .string = "private path or credential" };
    try client.adoptSnapshotMode(&reply, true);
    try testing.expectEqual(error.StorageFailure, client.cache.title_error.?);
    _ = map.swapRemove("journal_error");
    _ = map.swapRemove("checkpoint_error");
    _ = map.swapRemove("title_error");
    try client.adoptSnapshot(&reply); // An overtaking control reply cannot erase the watch.
    try testing.expectEqual(error.SensitiveSelection, client.cache.log_error.?);
    try client.adoptSnapshotMode(&reply, true);
    try testing.expect(client.cache.log_error == null and client.cache.checkpoint_error == null and client.cache.title_error == null);
}

test "settings save errors belong to the owner, not to the client reading its reply" {
    var pair = try pairOf(testing.allocator);
    defer pair.deinit();
    const client = pair.client;
    for ([_]struct { fields: []const u8, owner_error: ?anyerror, invalid: bool = false }{
        .{ .fields = "\"settings_error\":\"AuthVersionConflict\"", .owner_error = error.AuthVersionConflict },
        // A malformed reply is a client advisory, not a new owner save result.
        .{ .fields = "\"settings_error\":42", .owner_error = error.AuthVersionConflict, .invalid = true },
        .{ .fields = "\"settings_error\":null", .owner_error = null },
        .{ .fields = "\"settings_error\":\"private path or credential\"", .owner_error = error.StorageFailure },
        .{ .fields = "\"available\":true", .owner_error = null }, // Legacy omission clears the prior failure.
        .{ .fields = "\"settings_error\":\"NoSpaceLeft\"", .owner_error = error.NoSpaceLeft },
    }) |case| {
        try pair.reply(pair.nextId(), case.fields);
        client.refreshSettings();
        const view = try client.exportProjection();
        defer view.deinit();
        try testing.expect(std.meta.eql(case.owner_error, view.state.settings_error));
        if (case.invalid) {
            const notice = view.state.settings_notice orelse return error.MissingClientAdvisory;
            try testing.expectEqual(.client, notice.event.source);
            try testing.expectEqualStrings("Cannot read settings reply: invalid response", notice.text);
        } else try testing.expect(view.state.settings_notice == null);
    }
    client.loseView();
    try testing.expect(client.state.settings_error == null);
}

const QuotaFixture = struct {
    fn settings(client: *Client, binding: ?u64) !void {
        var out = protocol.Out.init(testing.allocator);
        defer out.deinit();
        try out.ok(1);
        try out.field("base_url", "https://api.deepseek.com");
        try out.field("selection_name", "unchanged-alias/model");
        if (binding) |n| try out.field("quota_binding", n);
        const bytes = try out.finish();
        defer testing.allocator.free(bytes);
        var reply = try parseObject(testing.allocator, bytes);
        defer reply.deinit();
        try client.adoptSettings(reply.object, .worker);
    }

    fn snapshot(client: *Client, binding: ?u64, amount: []const u8, total: u64, ordered: bool) !void {
        var out = protocol.Out.init(testing.allocator);
        defer out.deinit();
        try out.ok(1);
        try out.field("through", client.cursor);
        try protocol.encodeSnapshot(&out, .{ .session = client.session.?, .owner = .foreground, .project = client.currentProject(), .epoch = client.epoch, .attached = true, .quota_binding = binding orelse 0, .quota = .{ .provider = .deepseek, .status = .ready, .usd = try quota_view.Amount.parse(amount) }, .usage_totals = .{ .input = total, .total = total } });
        const bytes = try out.finish();
        defer testing.allocator.free(bytes);
        var reply = try parseObject(testing.allocator, bytes);
        defer reply.deinit();
        if (binding == null) _ = reply.object.getPtr("snapshot").?.object.swapRemove("quota_binding");
        try client.adoptSnapshotMode(&reply, ordered);
    }

    fn expectDisplay(client: *Client, amount: ?[]const u8, total: u64, incomplete: bool) !void {
        const usage = @import("../ui/usage.zig");
        const projection = try client.exportProjection();
        defer projection.deinit();
        const state = projection.state;
        const doc = try usage.details(testing.allocator, state.usage_totals, state.quota, 0, state.initial_context, null);
        defer testing.allocator.free(doc);
        var buf: [96]u8 = undefined;
        const total_line = try std.fmt.bufPrint(&buf, "\nTotal: {d}\n", .{total});
        try testing.expect(std.mem.find(u8, doc, total_line) != null);
        try testing.expectEqual(incomplete, std.mem.find(u8, doc, "Token counts are partial.") != null);
        var badge_buf: [96]u8 = undefined;
        const badge = usage.completionBadge(&badge_buf, state.quota, 0);
        if (amount) |v| {
            try testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "${s}", .{v}), badge orelse return error.MissingBalance);
            try testing.expect(std.mem.find(u8, doc, try std.fmt.bufPrint(&buf, "Balance (USD): {s}\n", .{v})) != null);
        } else {
            try testing.expect(badge == null);
            try testing.expect(std.mem.find(u8, doc, "Balance (") == null);
        }
    }
};

test "setup quota settings cannot authorize an attached or disconnected worker" {
    const a = testing.allocator;
    const data = "{\"base_url\":\"https://api.deepseek.com\",\"quota_binding\":7,\"quota\":{\"provider\":\"deepseek\",\"status\":\"ready\",\"available\":true,\"stale\":false,\"updated_unix\":1,\"cny\":null,\"usd\":\"0.00\",\"primary\":null,\"secondary\":null,\"monthly\":null}}";
    var reply = try parseObject(a, data);
    defer reply.deinit();
    var setup = try connectClientWithControl(a);
    defer setup.deinit();
    const c = setup.client;
    try c.adoptSettings(reply.object, .control);
    try QuotaFixture.expectDisplay(c, "0.00", 0, false);
    // A changed binding followed by a refused settings read cannot leave a
    // spendable-looking amount from the previous setup identity.
    const poll_id = setup.nextId();
    try setup.reply(poll_id, "\"changed\":true,\"metadata_refresh\":null");
    try setup.replyErrorNamed(poll_id + 1, "internal", "ConfigurationUnavailable");
    try testing.expect(Client.pollModelsFn(c, false));
    try QuotaFixture.expectDisplay(c, null, 0, false);
    try c.adoptSettings(reply.object, .control);
    c.session = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".*;
    try QuotaFixture.expectDisplay(c, null, 0, true);
    var worker = try pairOf(a);
    defer worker.deinit();
    const w = worker.client;
    w.session = c.session;
    try QuotaFixture.snapshot(w, 7, "5", 1, true);
    try w.adoptSettings(reply.object, .control); // even the identical numeric binding belongs to a different host
    try QuotaFixture.expectDisplay(w, null, 1, false);
    try w.adoptSettings(reply.object, .worker);
    try QuotaFixture.expectDisplay(w, "5", 1, false);
}

test "quota projections join worker bindings, independently of provider alias and event watermark" {
    var pair = try pairOf(testing.allocator);
    defer pair.deinit();
    const c = pair.client;
    c.session = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".*;
    const a = std.math.maxInt(u64);
    try QuotaFixture.settings(c, a);
    try QuotaFixture.snapshot(c, a, "1.10", 0, true);
    try QuotaFixture.expectDisplay(c, "1.10", 0, false); // genuinely fresh
    try QuotaFixture.settings(c, 1); // same alias/key rotation, including generation wrap
    try QuotaFixture.expectDisplay(c, null, 0, false);
    try QuotaFixture.snapshot(c, 1, "2.20", 7, false); // newer control reply
    try QuotaFixture.snapshot(c, a, "1.10", 7, true); // delayed watch at the same through
    try QuotaFixture.expectDisplay(c, "2.20", 7, false);

    c.dirty = false;
    try QuotaFixture.snapshot(c, 2, "3.30", 7, true); // owner-side revalidation first
    try testing.expect(c.dirty);
    try QuotaFixture.expectDisplay(c, null, 7, false);
    c.dirty = false;
    try QuotaFixture.snapshot(c, 2, "3.30", 7, true);
    try testing.expect(!c.dirty); // not a refresh per frame
    try QuotaFixture.settings(c, null); // old settings cannot authorize an amount
    try QuotaFixture.expectDisplay(c, null, 7, false);
    try QuotaFixture.settings(c, 2);
    try QuotaFixture.expectDisplay(c, "3.30", 7, false);
    try QuotaFixture.snapshot(c, null, "4.40", 7, true); // old snapshot
    try QuotaFixture.expectDisplay(c, null, 7, false);
    try QuotaFixture.snapshot(c, 2, "3.30", 7, true);
    c.dropDisplayView();
    try testing.expect(c.session != null and c.conn == null);
    try QuotaFixture.expectDisplay(c, null, 0, true);
}

test "background view decoder requires exact bounded count" {
    const a = std.testing.allocator;
    const job = "{\"id\":\"test-1\",\"command\":\"sleep 3\",\"started_ms\":17}";
    const older = "{\"id\":\"old\",\"command\":\"first\",\"started_ms\":17}";
    const latest = "\"latest\":" ++ job ++ ",\"rows\":[" ++ older ++ "," ++ job ++ "]";
    const valid = try std.json.parseFromSlice(std.json.Value, a, "{\"active_count\":2," ++ latest ++ "}", .{});
    defer valid.deinit();
    const view = try decodeBackgroundView(a, valid.value);
    defer a.free(view.preview);
    try std.testing.expectEqual(@as(usize, 2), view.active_count);
    try std.testing.expectEqualStrings("test-1", view.latest.?.id.slice());
    try std.testing.expectEqualStrings("sleep 3", view.latest.?.command.slice());
    try std.testing.expectEqual(@as(u64, 17), view.latest.?.started_ms);
    try std.testing.expectEqualStrings("old", view.rows()[0].id.slice());
    try std.testing.expectEqualStrings("test-1", view.rows()[1].id.slice());
    const extra: [background.max_preview_rows + 1][]const u8 = @splat(job);
    const items = try std.mem.join(a, ",", &extra);
    defer a.free(items);
    const oversized = try std.fmt.allocPrint(a, "{{\"active_count\":{d},\"latest\":{s},\"rows\":[{s}]}}", .{ extra.len, job, items });
    defer a.free(oversized);
    for ([_][]const u8{
        "{}", "{\"active_count\":0}", "{\"active_count\":null," ++ latest ++ "}",
        "{\"active_count\":0,\"latest\":null}", // v16 shape is not an empty current list.
        "{\"active_count\":1,\"latest\":" ++ job ++ ",\"rows\":[]}",
        "{\"active_count\":2,\"latest\":" ++ job ++ ",\"rows\":[" ++ older ++ ",{}]}",
        oversized,
        "{\"active_count\":-1," ++ latest ++ "}",
        "{\"active_count\":1.0," ++ latest ++ "}",
        "{\"active_count\":1,\"extra\":0," ++ latest ++ "}",
        "{\"active_count\":1,\"latest\":null}",
        "{\"active_count\":0," ++ latest ++ "}",
    }) |json| {
        const invalid = try std.json.parseFromSlice(std.json.Value, a, json, .{});
        defer invalid.deinit();
        try std.testing.expectError(error.ProtocolError, decodeBackgroundView(a, invalid.value));
    }
}
test "tasks snapshots require an owned view even when empty" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    var reply = try parseObject(a, "{\"snapshot\":{\"metadata_refresh\":null,\"background\":{\"active_count\":0,\"latest\":null,\"rows\":[]},\"suggestion\":{\"generation\":0,\"status\":\"idle\",\"text\":\"\"}}}");
    defer reply.deinit();
    try testing.expectError(error.ProtocolError, pair.client.adoptSnapshot(&reply));
    try testing.expect(!pair.client.cache.valid);
}

test "child status handoff marks only event pages that replace registry rows" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    var watch = try TestWatch.start(client, 0);
    defer watch.peer.close();
    try watch.baseline(0, "");
    const tasks: subtask.View = .{ .revision = 9, .rows = &.{ .{ .id = 7 }, .{ .id = 8 } } };
    for (0..3) |seq| {
        var out = protocol.Out.init(a);
        defer out.deinit();
        try out.ok(1);
        try out.field("stream", "events");
        try out.field("epoch", client.epoch);
        try out.field("from", seq);
        try out.field("through", seq + 1);
        try protocol.encodeTaskView(&out, if (seq == 2) .{} else tasks);
        const job: background.Job = .{ .id = .from("job"), .command = .from("work"), .started_ms = 1 };
        try protocol.encodeBackgroundView(&out, if (seq == 1) .{ .active_count = 1, .latest = job, .preview = &.{job} } else .{});
        try out.beginArray("events");
        try out.endArray();
        const bytes = try out.finish();
        defer a.free(bytes);
        const before = client.publication_revision;
        try watch.deliver(bytes);
        try testing.expectEqual(before + 1, client.activity_publication_revision);
        try testing.expectEqual(seq != 1, client.activity_tasks_changed);
        try testing.expectEqual(if (seq == 2) @as(usize, 0) else tasks.rows.len, client.state.tasks.rows.len);
    }
}

test "maximum-height background viewport crosses watch without running processes or resending quiet rows" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    var watch = try TestWatch.start(client, 0);
    defer watch.peer.close();
    try watch.baseline(0, "");
    const rows = try a.alloc(background.Job, @import("../core/display_limits.zig").max_terminal_rows);
    defer a.free(rows);
    try testing.expect(rows.len > 16);
    var buf: [32]u8 = undefined;
    for (rows, 0..) |*row, i| {
        const id = try std.fmt.bufPrint(&buf, "synthetic-{d}", .{i});
        row.* = .{ .id = .from(id), .command = .from(id), .started_ms = i };
    }
    var initial: ?[*]const background.Job = null;
    for (0..3) |seq| {
        var out = protocol.Out.init(a);
        defer out.deinit();
        try out.ok(1);
        try out.field("stream", "events");
        try out.field("epoch", client.epoch);
        try out.field("from", seq);
        try out.field("through", seq + 1);
        try protocol.encodeTaskView(&out, .{});
        if (seq == 0) {
            try protocol.encodeBackgroundView(&out, .{ .active_count = rows.len, .latest = rows[rows.len - 1], .preview = rows });
        } else if (seq == 1) {
            try out.field("background", @as(?u8, null));
        } else try protocol.encodeBackgroundView(&out, .{});
        try out.beginArray("events");
        try out.endArray();
        const bytes = try out.finish();
        defer a.free(bytes);
        const before = client.publication_revision;
        try watch.deliver(bytes);
        try testing.expectEqual(seq != 1, client.publication_revision != before);
        if (seq == 2) {
            try testing.expectEqual(@as(usize, 0), client.state.background.rows().len);
        } else {
            const jobs = client.state.background.rows();
            try testing.expectEqual(rows.len, jobs.len);
            for (jobs, rows) |actual, expected| try testing.expectEqualDeep(expected, actual);
            if (initial) |ptr| try testing.expectEqual(ptr, jobs.ptr) else initial = jobs.ptr;
            try testing.expectEqual(jobs.ptr, client.snap.background.rows().ptr);
        }
    }
}

test "owner tool ordinals reach owned client items and missing archive metadata stays absent" {
    const a = std.testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    var page = try parseObject(a,
        \\{"epoch":5,"base":3,"entries":[{"t":"user","id":1,"v":"steer","tool_ordinal":7},{"t":"tool_started","id":3,"name":"bash","tool_ordinal":4},{"t":"user","id":2,"v":"archive"}]}
    );
    defer page.deinit();
    pair.client.epoch = 5;
    try pair.client.adoptHistory(&page);
    for (pair.client.pending.items, [_]?u64{ 7, 4, null }) |item, expected| {
        try std.testing.expect(item.history_replay);
        try std.testing.expectEqual(expected, item.tool_ordinal);
    }
}

test "jobs read model follows all worker pages without attaching or creating a session" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const first_id = pair.nextId();
    var out = protocol.Out.init(a);
    defer out.deinit();
    try out.ok(first_id);
    try out.beginArray("jobs");
    for (0..protocol.jobs_per_page) |i| {
        try out.beginObjectElement();
        var id: [32]u8 = undefined;
        try protocol.encodeJobFields(&out, .{ .id = background.Id.from(try std.fmt.bufPrint(&id, "job-{d}", .{i})), .command = background.Command.from("sleep 30"), .started_ms = protocol.jobs_per_page - i });
        try out.endObject();
    }
    try out.endArray();
    try out.field("next", @as(u64, 3));
    const first = try out.finish();
    defer a.free(first);
    const wait: unix.Wait = .{ .io = testing.io, .timeout_ms = 2000 };
    try pair.server.writeFrame(first, wait);
    try pair.reply(first_id + 1, "\"jobs\":[{\"id\":\"last\",\"command\":\"sleep 31\",\"started_ms\":0}],\"next\":0");
    var outcome = try Client.manageFn(pair.client, a, .background_jobs);
    defer outcome.deinit(a);
    const rows = outcome.background_jobs.?;
    try testing.expectEqual(protocol.jobs_per_page + 1, rows.len);
    try testing.expectEqualStrings("job-0", rows[0].id.slice());
    try testing.expectEqualStrings("last", rows[rows.len - 1].id.slice());
    for (0..2) |i| {
        const bytes = (try pair.server.readFrame(wait)).?;
        defer a.free(bytes);
        var req = try protocol.parseRequest(a, bytes);
        defer req.deinit();
        try testing.expectEqual(protocol.Op.background_jobs, req.op);
        try testing.expectEqual(if (i == 0) null else @as(?u64, 3), try req.optionalU64("before"));
    }
    pair.client.loseView();
    const last = pair.client.next_req;
    var empty = try Client.manageFn(pair.client, a, .background_jobs);
    defer empty.deinit(a);
    try testing.expectEqual(@as(usize, 0), empty.background_jobs.?.len);
    try testing.expectEqual(last, pair.client.next_req);
    try testing.expect(pair.client.session == null and pair.client.conn == null);
}

test "complete task projection outlives the wire, old cache and client view" {
    var fail = testing.FailingAllocator.init(testing.allocator, .{});
    const a = fail.allocator();
    var pair = try pairOf(a);
    defer pair.deinit();
    var rows: [9]subtask.Row = undefined;
    for (&rows, 1..) |*row, id| row.* = .{ .id = id, .name = .from("child"), .detail = .from("working"), .unread = id, .started_ms = 200 + id };
    rows[0].tool_started_ms = 0;
    rows[8].tool_started_ms = 521;
    rows[1].phase = .completed;
    rows[1].duration_ms = 0;
    {
        var out = protocol.Out.init(a);
        defer out.deinit();
        try out.ok(1);
        try protocol.encodeSnapshot(&out, .{ .session = @splat('a'), .project = "/test", .owner = .foreground, .epoch = pair.client.epoch, .tasks = .{ .revision = 10, .rows = &rows } });
        const bytes = try out.finish();
        defer a.free(bytes);
        var reply = try parseObject(a, bytes);
        defer reply.deinit();
        try pair.client.adoptSnapshotMode(&reply, true);
    }
    const saved = try pair.client.exportProjection();
    defer saved.deinit();
    const revision = pair.client.publication_revision;
    const backing = pair.client.cache.tasks.rows.ptr;
    fail.fail_index = fail.alloc_index;
    pair.client.forgetUnwatchedToolStarts();
    try testing.expectEqual(revision +% 1, pair.client.publication_revision);
    try testing.expect(pair.client.state.tasks.rows.ptr == backing and pair.client.snap.tasks.rows.ptr == backing);
    for (pair.client.snap.tasks.rows, rows) |actual, original| {
        var expected = original;
        expected.tool_started_ms = null;
        try testing.expectEqualDeep(expected, actual);
    }
    try testing.expectEqual(saved.snapshot.tasks.revision, pair.client.cache.tasks.revision);
    pair.client.forgetUnwatchedToolStarts();
    try testing.expectEqual(revision +% 1, pair.client.publication_revision);
    try testing.expect(!fail.has_induced_failure);
    fail.fail_index = std.math.maxInt(usize);
    try expectNoFrame(&pair);
    pair.client.loseView();
    try testing.expectEqual(@as(usize, 0), pair.client.state.tasks.rows.len);
    try testing.expectEqualDeep(@as([]const subtask.Row, &rows), saved.snapshot.tasks.rows);
    try testing.expect(saved.snapshot.tasks.eql(saved.state.tasks));
}

test "child status handoff retries a quiet full watch snapshot and holds ordered baseline data on OOM" {
    const a = testing.allocator;
    for ([_]bool{ true, false }) |baseline| {
        var fail = testing.FailingAllocator.init(a, .{ .fail_index = 0 });
        var pair = try pairOf(a);
        defer pair.deinit();
        const client = pair.client;
        var watch = try TestWatch.start(client, 1);
        defer watch.peer.close();
        if (!baseline) try watch.baseline(1, "");
        // Fail only projection construction, not wire parsing or event ownership.
        const inactive = &client.arenas[client.arena_index ^ 1];
        inactive.deinit();
        inactive.* = .init(fail.allocator());
        const before = client.publication_revision;
        const ordered = client.stream_publication_revision;
        if (baseline) {
            try watch.baseline(1, "{\"t\":\"text\",\"v\":\"retained baseline\"}");
        } else {
            var out = protocol.Out.init(a);
            defer out.deinit();
            try out.ok(1);
            try out.field("stream", "snapshot");
            try out.field("epoch", client.epoch);
            try out.field("through", client.cursor);
            try protocol.encodeSnapshot(&out, .{ .session = @splat('a'), .project = "/test", .owner = .foreground, .epoch = client.epoch, .tasks = .{ .revision = 7, .rows = &.{ .{ .id = 2 }, .{ .id = 9 } } } });
            const bytes = try out.finish();
            defer a.free(bytes);
            try watch.deliver(bytes);
        }
        try testing.expect(fail.has_induced_failure and client.watch_rebuild_pending);
        try testing.expect((try client.nextDisplay()) == null);
        try testing.expectEqual(before, client.publication_revision);
        try testing.expectEqual(ordered, client.stream_publication_revision);
        try testing.expectEqual(@as(usize, @intFromBool(baseline)), client.pending.items.len);
        fail.fail_index = std.math.maxInt(usize);
        if (try client.nextDisplay()) |owned| {
            var item = owned;
            defer item.deinit();
            try testing.expect(baseline and item.history_replay and item.history_reset);
            try testing.expectEqualStrings("retained baseline", item.event.text);
        } else try testing.expect(!baseline);
        try testing.expect(!client.watch_rebuild_pending and client.conn != null and client.stream != null);
        try testing.expectEqual(@as(u64, 5), client.epoch);
        try testing.expectEqual(@as(u64, 1), client.cursor);
        try testing.expectEqual(before + 1, client.publication_revision);
        try testing.expectEqual(ordered + 1, client.stream_publication_revision);
        if (!baseline) {
            try testing.expectEqual(@as(usize, 2), client.state.tasks.rows.len);
            try testing.expectEqual(@as(u64, 9), client.snap.tasks.rows[1].id);
        }
        try testing.expect((try client.nextDisplay()) == null);
        try expectNoFrame(&pair);
    }
}

test "daemon hello timeout closes the connected control socket and preserves local failures" {
    var pair = try connectClientWithControl(testing.allocator);
    defer pair.deinit();
    var hello = try pair.client.request(.hello);
    defer hello.deinit();
    try testing.expectError(error.DaemonHelloTimeout, pair.client.controlObject(&hello, 5, true));
    try testing.expect(pair.client.control == null);
    try testing.expectEqual(error.Canceled, Client.daemonHelloIoError(error.Canceled));
    try testing.expectEqual(error.OutOfMemory, Client.daemonHelloIoError(error.OutOfMemory));
}

test "malformed or uncorrelated daemon hello is not evidence of a version mismatch" {
    for ([_][]const u8{
        "{\"v\":1,\"id\":8,\"ok\":true,\"protocol\":1,\"daemon\":true}",
        "{\"v\":1,\"id\":7,\"ok\":true,\"daemon\":true}",
        "{\"v\":1,\"id\":7,\"protocol\":1,\"daemon\":true}",
        "{\"v\":1,\"id\":7,\"ok\":true,\"protocol\":1,\"daemon\":\"yes\"}",
    }) |json| {
        var response = try parseObject(testing.allocator, json);
        defer response.deinit();
        try testing.expectError(error.InvalidDaemonHello, Client.validateDaemonHello(&response, 7));
    }
}

test "response parsing propagates allocation failures" {
    const Helper = struct {
        fn parse(a: std.mem.Allocator) !void {
            var response = try parseObject(a,
                \\{"id":1,"ok":true,"data":{"nested":{"name":"value"},"items":[{"key":"value"},2]}}
            );
            defer response.deinit();
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Helper.parse, .{});
}
test "response integers preserve u64 and reject coercion without trapping" {
    var response = try parseObject(std.testing.allocator,
        \\{"id":18446744073709551615,"large":9223372036854775808,"zero":0,"negative":-1,"fraction":1.5,"float":1.0,"exponent":1e3,"string":"1","overflow":18446744073709551616}
    );
    defer response.deinit();
    try std.testing.expectEqual(std.math.maxInt(u64), response.uint("id").?);
    try std.testing.expectEqual(@as(u64, 9223372036854775808), response.uint("large").?);
    try std.testing.expectEqual(@as(u64, 0), response.uint("zero").?);
    for ([_][]const u8{ "negative", "fraction", "float", "exponent", "string", "overflow" }) |field| {
        try std.testing.expect(response.uint(field) == null);
    }
}
test "communication delivers real stream frames during a delayed control reply and joins promptly" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path);
    var directory = try unix.Directory.resolveUnder(a, path[0..n], "rt", @intCast(std.c.getuid()));
    defer directory.deinit();
    var listener = try unix.Listener.bind(a, &directory, "watch.sock", .{});
    defer listener.deinit();
    var pair = try pairOf(a);
    defer pair.deinit();
    pair.client.stream = try StreamReceiver.start(a, io, listener.path, pair.client.uid, 5);
    pair.client.need_history = true;
    pair.client.dirty = false; // This fixture tests control waiting, not initial settings refresh.
    var frontend: ?*@import("frontend.zig").Frontend = try @import("frontend.zig").Frontend.start(pair.client);
    defer if (frontend) |live| live.deinit();
    const connection = frontend.?.connection();
    const actions = connection.async_actions.?;
    const ticket = try actions.start(5, .cancel);
    var stream = try listener.accept(.{ .io = io, .timeout_ms = 2000 });
    defer stream.close();
    const watch_bytes = (try stream.readFrame(.{ .io = io, .timeout_ms = 2000 })) orelse return error.MissingWatch;
    defer a.free(watch_bytes);
    var watch = try protocol.parseRequest(a, watch_bytes);
    defer watch.deinit();
    try testing.expectEqual(protocol.Op.watch, watch.op);

    // No response is sent yet. Depending on scheduling, the first control RPC
    // is either the eager metadata probe or our cancel; both must leave stream
    // parsing/publication and UI-local callbacks responsive.
    const request_bytes = (try pair.server.readFrame(.{ .io = io, .timeout_ms = 2000 })).?;
    defer a.free(request_bytes);
    var request_ = try protocol.parseRequest(a, request_bytes);
    defer request_.deinit();
    try testing.expect(request_.op == .cancel or request_.op == .poll_metadata);
    try stream.writeFrame("{\"v\":20,\"id\":1,\"ok\":true,\"epoch\":5,\"stream\":\"snapshot\",\"through\":0,\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":0,\"status\":\"idle\",\"text\":\"\"},\"tasks\":{\"revision\":0,\"rows\":[]},\"background\":{\"active_count\":0,\"latest\":null,\"rows\":[]},\"epoch\":5,\"attached\":true,\"busy\":true,\"phase\":\"calling_model\",\"task\":1,\"memory\":{\"enabled\":false,\"revision\":0,\"active\":null,\"queued_count\":0,\"last_terminal\":null}}}", .{ .io = io, .timeout_ms = 2000 });
    try stream.writeFrame("{\"v\":20,\"id\":1,\"ok\":true,\"epoch\":5,\"stream\":\"baseline\",\"base\":0,\"through\":0,\"entries\":[]}", .{ .io = io, .timeout_ms = 2000 });
    const event_bytes = try protocol.encodeEvent(a, .{ .text = "delayed-control-live-body" });
    defer a.free(event_bytes);
    // Mandatory wire sequence: the page entry carries the owner's position.
    const sequenced = try std.fmt.allocPrint(a, "{s},\"seq\":1}}", .{event_bytes[0 .. event_bytes.len - 1]});
    defer a.free(sequenced);
    const page = try std.fmt.allocPrint(a, "{{\"v\":20,\"id\":1,\"ok\":true,\"epoch\":5,\"stream\":\"events\",\"from\":0,\"through\":1,\"tasks\":{{\"revision\":7,\"rows\":[{{\"id\":11,\"phase\":\"running\",\"name\":\"worker\",\"detail\":\"read\",\"unread\":0,\"started_ms\":99,\"tool_started_ms\":101,\"duration_ms\":null}}]}},\"background\":{{\"active_count\":2,\"latest\":{{\"id\":\"job-1\",\"command\":\"sleep 10\",\"started_ms\":12}},\"rows\":[{{\"id\":\"older\",\"command\":\"older task\",\"started_ms\":1}},{{\"id\":\"job-1\",\"command\":\"sleep 10\",\"started_ms\":12}}]}}, \"events\":[{s}]}}", .{sequenced});
    defer a.free(page);
    try stream.writeFrame(page, .{ .io = io, .timeout_ms = 2000 });
    // Queue the completion and a later page before the viewer starts reading.
    // Do not send any catch-up snapshot or control reply.
    try stream.writeFrame(
        \\{"v":20,"id":1,"ok":true,"epoch":5,"stream":"events","from":1,"through":2,"tasks":{"revision":8,"rows":[{"id":11,"phase":"blocked","name":"worker","detail":"read","unread":1,"started_ms":99,"tool_started_ms":null,"duration_ms":6}]},"background":{"active_count":2,"latest":{"id":"job-2","command":"sleep 20","started_ms":15},"rows":[{"id":"older","command":"older task","started_ms":1},{"id":"job-2","command":"sleep 20","started_ms":15}]}, "events":[{"seq":2,"t":"background_completed","id":"job-1","command":"sleep 10","result":"success","duration_ms":9,"exit_code":0,"signal":null,"failure":null}]}
    , .{ .io = io, .timeout_ms = 2000 });
    const tail = try readyPage(a, 2, 3, &.{3}, "tail");
    defer a.free(tail);
    try stream.writeFrame(tail, .{ .io = io, .timeout_ms = 2000 });
    const deadline = std.Io.Clock.awake.now(io);
    var received: usize = 0;
    while (deadline.untilNow(io, .awake).toMilliseconds() < 1500) {
        const before = std.Io.Clock.awake.now(io);
        if (try connection.session_client.?.poll(a)) |owned| {
            var item = owned;
            defer item.deinit();
            received += 1;
            try testing.expectEqual(received, item.delivery_sequence);
            const jobs = connection.current().background;
            try testing.expectEqualDeep(jobs, connection.session_client.?.snapshot().background);
            const tasks = connection.current().tasks;
            try testing.expectEqualDeep(tasks, connection.session_client.?.snapshot().tasks);
            if (received < 3) {
                try testing.expectEqual(@as(u64, 11), tasks.rows[0].id);
                try testing.expectEqual(if (received == 1) subtask.Phase.running else .blocked, tasks.rows[0].phase);
                try testing.expectEqual(received - 1, tasks.rows[0].unread);
                try testing.expectEqual(@as(?u64, 99), tasks.rows[0].started_ms);
                try testing.expectEqual(if (received == 1) @as(?u64, 101) else null, tasks.rows[0].tool_started_ms);
                try testing.expectEqual(if (received == 1) @as(?u64, null) else 6, tasks.rows[0].duration_ms);
            } else try testing.expectEqual(@as(usize, 0), tasks.rows.len);
            try testing.expect(connection.session_client.?.snapshot().busy);
            switch (received) {
                1 => {
                    try testing.expectEqualStrings("delayed-control-live-body", item.event.text);
                    try testing.expectEqualStrings("job-1", jobs.latest.?.id.slice());
                    try testing.expectEqualStrings("older", jobs.rows()[0].id.slice());
                    try testing.expectEqualStrings("job-1", jobs.rows()[1].id.slice());
                },
                2 => {
                    try testing.expectEqualStrings("job-1", item.event.background_completed.id.slice());
                    try testing.expectEqualStrings("job-2", jobs.latest.?.id.slice());
                    try testing.expectEqualStrings("older", jobs.rows()[0].id.slice());
                    try testing.expectEqualStrings("job-2", jobs.rows()[1].id.slice());
                },
                3 => {
                    try testing.expectEqualStrings("tail", item.event.text);
                    try testing.expectEqual(@as(usize, 0), jobs.active_count);
                },
                else => return error.UnexpectedEvent,
            }
        }
        try testing.expect(before.untilNow(io, .awake).toMilliseconds() < 200);
        if (received == 3) break;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    try testing.expectEqual(@as(usize, 3), received); // Precedes the delayed reply.
    try expectNoFrameOn(&stream); // Page activity never acknowledged display.
    try testing.expect(actions.poll() == null); // Admission was not success.
    try expectNoFrameOn(&pair.server); // Stream progress issued no nested RPC.
    try pair.reply(request_.id, "\"changed\":false");
    if (request_.op == .poll_metadata) {
        const cancel_bytes = (try pair.server.readFrame(.{ .io = io, .timeout_ms = 2000 })).?;
        defer a.free(cancel_bytes);
        var command = try protocol.parseRequest(a, cancel_bytes);
        defer command.deinit();
        try testing.expectEqual(protocol.Op.cancel, command.op);
        try pair.reply(command.id, "\"accepted\":true");
    }
    const completed_at = std.Io.Clock.awake.now(io);
    var completed = false;
    while (completed_at.untilNow(io, .awake).toMilliseconds() < 2000) {
        if (actions.poll()) |owned| {
            var result = owned;
            defer result.deinit();
            try testing.expectEqual(ticket, result.request.ticket);
            try testing.expect(result.failure == null);
            completed = true;
            break;
        }
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    try testing.expect(completed);
    const stopped_at = std.Io.Clock.awake.now(io);
    frontend.?.deinit();
    frontend = null;
    try testing.expect(stopped_at.untilNow(io, .awake).toMilliseconds() < 1000);
}
test "frontend ACK rides the bound watch socket, coalesces and resumes without a baseline reset" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path);
    var dir = try unix.Directory.resolveUnder(a, path[0..n], "ackloop", @intCast(std.c.getuid()));
    defer dir.deinit();
    var listener = try unix.Listener.bind(a, &dir, "watch.sock", .{});
    defer listener.deinit();
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    client.stream = try StreamReceiver.start(a, io, listener.path, client.uid, 5);
    client.need_history = true;
    client.dirty = false;
    var frontend: ?*@import("frontend.zig").Frontend = try @import("frontend.zig").Frontend.start(client);
    defer if (frontend) |live| live.deinit();
    const connection = frontend.?.connection();
    const ui = connection.session_client.?;

    // Fresh viewer: no resume cursor, snapshot then baseline for the same
    // display watermark.
    var watch = try listener.accept(.{ .io = io, .timeout_ms = 2_000 });
    const raw_watch = (try watch.readFrame(.{ .io = io, .timeout_ms = 2_000 })).?;
    defer a.free(raw_watch);
    var watch_request = try protocol.parseRequest(a, raw_watch);
    defer watch_request.deinit();
    try testing.expectEqual(protocol.Op.watch, watch_request.op);
    try testing.expect((try watch_request.optionalU64("since")) == null);
    try watch.writeFrame("{\"v\":20,\"id\":1,\"ok\":true,\"epoch\":5,\"through\":0,\"stream\":\"snapshot\",\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":1,\"status\":\"ready\",\"text\":\"Already displayed\"},\"tasks\":{\"revision\":0,\"rows\":[]},\"background\":{\"active_count\":0,\"latest\":null,\"rows\":[]},\"epoch\":5,\"attached\":true,\"busy\":false,\"memory\":{\"enabled\":false,\"revision\":0,\"active\":null,\"queued_count\":0,\"last_terminal\":null}}}", .{ .io = io, .timeout_ms = 2_000 });
    try watch.writeFrame("{\"v\":20,\"id\":1,\"ok\":true,\"epoch\":5,\"stream\":\"baseline\",\"base\":0,\"through\":0,\"entries\":[]}", .{ .io = io, .timeout_ms = 2_000 });

    const first_page = try readyPage(a, 0, 1, &.{1}, "a");
    defer a.free(first_page);
    try watch.writeFrame(first_page, .{ .io = io, .timeout_ms = 2_000 });

    // Poll through the real Frontend and acknowledge through the vtable: the
    // UI thread only admits; the receiver performs the wire write.
    var first: ?session_client.Item = null;
    const first_deadline = std.Io.Clock.awake.now(io);
    while (first_deadline.untilNow(io, .awake).toMilliseconds() < 2_000) {
        if (try ui.poll(a)) |item| {
            first = item;
            break;
        }
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    defer if (first) |*item| item.deinit();
    try testing.expectEqualStrings("a", first.?.event.text);
    try testing.expectEqual(@as(u64, 1), first.?.delivery_sequence);
    try testing.expectEqual(@as(u64, 5), first.?.delivery_epoch);
    // A non-live watermark is a no-op; a superseded epoch is refused instead of
    // being recorded against this stream.
    try ui.acknowledge(5, 0);
    try testing.expectError(error.StaleControl, ui.acknowledge(4, 1));
    try ui.acknowledge(5, 1);
    const first_ack = (try readWatchFrame(&watch, a)).ack;
    try testing.expectEqual(@as(u64, 1), first_ack.sequence);
    try ackReply(&watch, a, first_ack.id, 5, first_ack.first, first_ack.sequence, 1, true);
    const confirm_deadline = std.Io.Clock.awake.now(io);
    while (confirm_deadline.untilNow(io, .awake).toMilliseconds() < 2_000) {
        if (client.stream.?.ackState().confirmed_through == 1) break;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    try testing.expectEqual(@as(u64, 1), client.stream.?.ackState().confirmed_through);

    // Two newer admissions while one ACK is outstanding collapse to the latest:
    // no per-event FIFO reaches the owner.
    // UTF-8 plus a CR-bearing delta: the CR boundary must stay a separate
    // unacknowledged item across the reconnect, never absorbed into the other.
    const second_page = try std.fmt.allocPrint(a, "{{\"v\":20,\"id\":1,\"ok\":true,\"epoch\":5,\"stream\":\"events\",\"from\":1,\"through\":3,\"tasks\":{{\"revision\":0,\"rows\":[]}},\"background\":{{\"active_count\":0,\"latest\":null,\"rows\":[]}},\"events\":[{{\"t\":\"text\",\"v\":\"中\",\"seq\":2}},{{\"t\":\"text\",\"v\":\"\\r\",\"seq\":3}}]}}", .{});
    defer a.free(second_page);
    try watch.writeFrame(second_page, .{ .io = io, .timeout_ms = 2_000 });
    var received: usize = 0;
    const second_deadline = std.Io.Clock.awake.now(io);
    while (second_deadline.untilNow(io, .awake).toMilliseconds() < 2_000 and received < 2) {
        if (try ui.poll(a)) |item| {
            var owned = item;
            defer owned.deinit();
            received += 1;
            try testing.expectEqual(@as(u64, @intCast(received + 1)), owned.delivery_sequence);
            try testing.expectEqual(owned.delivery_sequence, owned.delivery_first_sequence);
            try testing.expect(!owned.history_replay and !owned.history_reset);
            if (received == 1) {
                try testing.expectEqualStrings("中", owned.event.text);
            } else {
                try testing.expectEqualStrings("\r", owned.event.text);
            }
        } else try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    try testing.expectEqual(@as(usize, 2), received);
    try ui.acknowledge(5, 3);
    const pending_ack = (try readWatchFrame(&watch, a)).ack;
    try testing.expectEqual(@as(u64, 3), pending_ack.sequence);
    // A later independent range is admitted but stays queued behind the one
    // outstanding frame; it is never widened into a cumulative watermark.
    try ui.acknowledgeRange(5, 20, 30);
    var quiet = [_]std.c.pollfd{.{ .fd = watch.fd, .events = std.c.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(c_int, 0), std.c.poll(&quiet, 1, 40));
    // A cancel is serviced while one ACK is outstanding and another range is
    // queued: the watch duplex never owns or pauses the control connection.
    const ticket = try connection.async_actions.?.start(5, .cancel);
    try serveControlUntilCancel(&pair, a);
    const cancel_deadline = std.Io.Clock.awake.now(io);
    var canceled = false;
    while (cancel_deadline.untilNow(io, .awake).toMilliseconds() < 2_000) {
        if (connection.async_actions.?.poll()) |completion| {
            var owned = completion;
            defer owned.deinit();
            try testing.expectEqual(ticket, owned.request.ticket);
            try testing.expect(owned.failure == null);
            canceled = true;
            break;
        }
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    try testing.expect(canceled);
    // The pending proofs are untouched by the control operation.
    try testing.expectEqual(@as(usize, 2), client.stream.?.ackState().pending);
    // The old ready offer is visible through the same read used for Tab.
    try testing.expectEqualStrings("Already displayed", connection.current().suggestion.text.slice());
    try testing.expect(!ui.snapshot().busy and ui.snapshot().available);
    // The unconfirmed delivery proof survives EOF; suggestion proof does not.
    watch.close();
    const lost_at = std.Io.Clock.awake.now(io);
    while (connection.current().suggestion.status == .ready and lost_at.untilNow(io, .awake).toMilliseconds() < 2_000)
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    // No display poll, control response, or replacement snapshot yet.
    try testing.expectEqual(.idle, connection.current().suggestion.status);
    try testing.expectEqual(.idle, ui.snapshot().suggestion.status);
    try testing.expect(ui.snapshot().available and !ui.snapshot().busy);
    try testing.expectEqual(@as(u64, 5), ui.snapshot().control_epoch);

    // The stream dies; recovery reads the control socket (never resubmits) and
    // resumes the SAME viewer from its own cursor.
    try serveControlUntilSnapshot(&pair, a);
    var resumed = try listener.accept(.{ .io = io, .timeout_ms = 2_000 });
    defer resumed.close();
    const raw_resume = (try resumed.readFrame(.{ .io = io, .timeout_ms = 2_000 })).?;
    defer a.free(raw_resume);
    var request = try protocol.parseRequest(a, raw_resume);
    defer request.deinit();
    try testing.expectEqual(protocol.Op.watch, request.op);
    try testing.expectEqual(@as(u64, 3), try request.u64Field("since"));
    try testing.expect((try ui.poll(a)) == null);
    try testing.expectEqual(.idle, connection.current().suggestion.status); // Delayed replacement.
    // ... and its pending prefix is resent idempotently on the new connection,
    // followed by the exact selective range that was still queued.
    const resent = (try readWatchFrame(&resumed, a)).ack;
    try testing.expectEqual(@as(u64, 0), resent.first);
    try testing.expectEqual(@as(u64, 3), resent.sequence);
    try ackReply(&resumed, a, resent.id, 5, resent.first, resent.sequence, 3, true);
    const selective = (try readWatchFrame(&resumed, a)).ack;
    try testing.expectEqual(@as(u64, 20), selective.first);
    try testing.expectEqual(@as(u64, 30), selective.sequence);
    try ackReply(&resumed, a, selective.id, 5, selective.first, selective.sequence, 3, true);
    const settled = std.Io.Clock.awake.now(io);
    while (settled.untilNow(io, .awake).toMilliseconds() < 2_000) {
        if (client.stream.?.ackState().pending == 0) break;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    try testing.expectEqual(@as(usize, 0), client.stream.?.ackState().pending);

    // Same viewer: snapshot at the cursor is redundant, the delta continues the
    // owned stream with no synthetic history reset and no duplicate.
    try resumed.writeFrame("{\"v\":20,\"id\":1,\"ok\":true,\"epoch\":5,\"through\":4,\"stream\":\"snapshot\",\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":1,\"status\":\"ready\",\"text\":\"Not before catchup\"},\"tasks\":{\"revision\":0,\"rows\":[]},\"background\":{\"active_count\":0,\"latest\":null,\"rows\":[]},\"epoch\":5,\"attached\":true,\"busy\":true,\"memory\":{\"enabled\":false,\"revision\":0,\"active\":null,\"queued_count\":0,\"last_terminal\":null}}}", .{ .io = io, .timeout_ms = 2_000 });
    const delta = try readyPage(a, 3, 4, &.{4}, "d");
    defer a.free(delta);
    try resumed.writeFrame(delta, .{ .io = io, .timeout_ms = 2_000 });
    var last: ?session_client.Item = null;
    const last_deadline = std.Io.Clock.awake.now(io);
    while (last_deadline.untilNow(io, .awake).toMilliseconds() < 2_000) {
        if (try ui.poll(a)) |item| {
            last = item;
            break;
        }
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    defer if (last) |*item| item.deinit();
    try testing.expectEqualStrings("d", last.?.event.text);
    try testing.expectEqual(@as(u64, 4), last.?.delivery_sequence);
    try testing.expect(!last.?.history_replay and !last.?.history_reset);
    try testing.expectEqual(@as(u64, 4), client.cursor);
    try testing.expectEqual(.idle, ui.snapshot().suggestion.status); // First reconnect snapshot was not published.
    // Same event watermark, no foreground event and no request/replay. Each
    // later ordered snapshot must reach the idle frontend on its own.
    for ([_]suggestion.View{
        .{ .generation = 2, .status = .generating },
        .{ .generation = 2, .status = .ready, .text = .from("Next step?") },
        .{ .generation = 3, .status = .channel_unavailable },
        .{ .generation = 4, .status = .model_unavailable },
    }) |hint| {
        var out = protocol.Out.init(a);
        defer out.deinit();
        try out.ok(1);
        try out.field("stream", "snapshot");
        try out.field("epoch", @as(u64, 5));
        try out.field("through", @as(u64, 4));
        try protocol.encodeSnapshot(&out, .{ .session = "0123456789abcdef0123456789abcdef".*, .owner = .foreground, .project = "/p", .epoch = 5, .suggestion = hint });
        const frame = try out.finish();
        defer a.free(frame);
        try resumed.writeFrame(frame, .{ .io = io, .timeout_ms = 2_000 });
        const until = std.Io.Clock.awake.now(io);
        while (ui.snapshot().suggestion.status != hint.status and until.untilNow(io, .awake).toMilliseconds() < 2_000) {
            try testing.expect((try ui.poll(a)) == null);
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        try testing.expectEqualDeep(hint, ui.snapshot().suggestion);
        try testing.expectEqualDeep(hint, frontend.?.connection().current().suggestion);
        try testing.expect(!ui.snapshot().busy);
    }
    try expectNoFrameOn(&resumed);
}
test "new viewer baseline rows precede ordered pages and gaps are surfaced" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path);
    var dir = try unix.Directory.resolveUnder(a, path[0..n], "baseline", @intCast(std.c.getuid()));
    defer dir.deinit();
    var listener = try unix.Listener.bind(a, &dir, "watch.sock", .{});
    defer listener.deinit();
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    client.stream = try StreamReceiver.start(a, io, listener.path, client.uid, 5);
    client.need_history = true;
    client.dirty = false;
    var frontend: ?*@import("frontend.zig").Frontend = try @import("frontend.zig").Frontend.start(client);
    defer if (frontend) |live| live.deinit();
    const connection = frontend.?.connection();
    const ui = connection.session_client.?;

    var watch = try listener.accept(.{ .io = io, .timeout_ms = 2_000 });
    defer watch.close();
    const raw_watch = (try watch.readFrame(.{ .io = io, .timeout_ms = 2_000 })).?;
    defer a.free(raw_watch);
    var watch_request = try protocol.parseRequest(a, raw_watch);
    defer watch_request.deinit();
    try testing.expectEqual(protocol.Op.watch, watch_request.op);
    const hello = try protocol.encodeEvent(a, .{ .user_committed = .{ .id = 1, .text = "hello" } });
    defer a.free(hello);
    try watch.writeFrame("{\"v\":20,\"id\":1,\"ok\":true,\"epoch\":5,\"through\":6,\"stream\":\"snapshot\",\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":0,\"status\":\"idle\",\"text\":\"\"},\"tasks\":{\"revision\":0,\"rows\":[]},\"background\":{\"active_count\":0,\"latest\":null,\"rows\":[]},\"epoch\":5,\"attached\":true,\"busy\":true,\"memory\":{\"enabled\":false,\"revision\":0,\"active\":null,\"queued_count\":0,\"last_terminal\":null}}}", .{ .io = io, .timeout_ms = 2_000 });
    const baseline = try std.fmt.allocPrint(a, "{{\"v\":20,\"id\":1,\"ok\":true,\"epoch\":5,\"stream\":\"baseline\",\"base\":2,\"through\":2,\"truncated\":false,\"entries\":[{s}]}}", .{hello});
    defer a.free(baseline);
    try watch.writeFrame(baseline, .{ .io = io, .timeout_ms = 2_000 });

    var first: ?session_client.Item = null;
    const baseline_deadline = std.Io.Clock.awake.now(io);
    while (baseline_deadline.untilNow(io, .awake).toMilliseconds() < 2_000) {
        if (try ui.poll(a)) |item| {
            first = item;
            break;
        }
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    defer if (first) |*item| item.deinit();
    try testing.expect(first.?.history_replay and first.?.history_reset);
    try testing.expectEqualStrings("hello", first.?.event.user_committed.text);
    try testing.expectEqual(@as(u64, 0), first.?.delivery_sequence);

    // Positions 4 and 5 follow the baseline cutoff; position 3 is gone (a
    // selectively retired control event), so the page must say so.
    const page = try std.fmt.allocPrint(a, "{{\"v\":20,\"id\":1,\"ok\":true,\"epoch\":5,\"stream\":\"events\",\"from\":2,\"through\":5,\"tasks\":{{\"revision\":0,\"rows\":[]}},\"background\":{{\"active_count\":0,\"latest\":null,\"rows\":[]}},\"incomplete\":true,\"events\":[{{\"t\":\"text\",\"v\":\"A\",\"seq\":4}},{{\"t\":\"user\",\"id\":2,\"v\":\"again\",\"seq\":5}}]}}", .{});
    defer a.free(page);
    try watch.writeFrame(page, .{ .io = io, .timeout_ms = 2_000 });
    var received: usize = 0;
    const page_deadline = std.Io.Clock.awake.now(io);
    while (page_deadline.untilNow(io, .awake).toMilliseconds() < 2_000 and received < 2) {
        if (try ui.poll(a)) |item| {
            var owned = item;
            defer owned.deinit();
            received += 1;
            if (received == 1) {
                try testing.expectEqualStrings("A", owned.event.text);
                try testing.expectEqual(@as(u64, 4), owned.delivery_sequence);
                try testing.expectEqual(@as(u64, 4), owned.delivery_first_sequence);
                try testing.expect(!owned.history_replay);
            } else {
                try testing.expectEqualStrings("again", owned.event.user_committed.text);
                try testing.expectEqual(@as(u64, 5), owned.delivery_sequence);
                try testing.expectEqual(@as(u64, 5), owned.delivery_first_sequence);
            }
        } else try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    try testing.expectEqual(@as(usize, 2), received);
    try testing.expectEqual(@as(u64, 5), client.cursor);
    try testing.expect(std.mem.indexOf(u8, client.pubcfg.notice.?.text, "unavailable") != null);
    // The same event page can straddle the attach watermark. Both terminals
    // retain their live delivery positions, but only the second is new.
    const finished = try protocol.encodeEvent(a, .{ .finished = .{ .status = .success, .duration_ms = 15 } });
    defer a.free(finished);
    const prefix = finished[0 .. finished.len - 1];
    const terminals = try std.fmt.allocPrint(a, "{{\"v\":{d},\"id\":1,\"ok\":true,\"epoch\":5,\"stream\":\"events\",\"from\":5,\"through\":7,\"tasks\":{{\"revision\":0,\"rows\":[]}},\"background\":{{\"active_count\":0,\"latest\":null,\"rows\":[]}},\"events\":[{s},\"seq\":6}},{s},\"seq\":7}}]}}", .{ protocol.version, prefix, prefix });
    defer a.free(terminals);
    try watch.writeFrame(terminals, .{ .io = io, .timeout_ms = 2_000 });
    const end = std.Io.Clock.awake.now(io);
    var seq: u64 = 6;
    while (seq <= 7 and end.untilNow(io, .awake).toMilliseconds() < 2_000) {
        if (try ui.poll(a)) |item| {
            var terminal = item;
            defer terminal.deinit();
            try testing.expect(terminal.event == .finished and !terminal.history_replay);
            try testing.expectEqual(seq, terminal.delivery_sequence);
            try testing.expectEqual(seq == 6, terminal.terminal_predates_watch);
            seq += 1;
        } else try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    try testing.expectEqual(@as(u64, 8), seq);
}
test "coalesced live span is acknowledged as one exact first/last range" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path);
    var dir = try unix.Directory.resolveUnder(a, path[0..n], "span", @intCast(std.c.getuid()));
    defer dir.deinit();
    var listener = try unix.Listener.bind(a, &dir, "watch.sock", .{});
    defer listener.deinit();
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    client.stream = try StreamReceiver.start(a, io, listener.path, client.uid, 5);
    client.need_history = true;
    client.dirty = false;
    var frontend: ?*@import("frontend.zig").Frontend = try @import("frontend.zig").Frontend.start(client);
    defer if (frontend) |live| live.deinit();
    const connection = frontend.?.connection();
    const ui = connection.session_client.?;

    var watch = try listener.accept(.{ .io = io, .timeout_ms = 2_000 });
    defer watch.close();
    const raw_watch = (try watch.readFrame(.{ .io = io, .timeout_ms = 2_000 })).?;
    defer a.free(raw_watch);
    var watch_request = try protocol.parseRequest(a, raw_watch);
    defer watch_request.deinit();
    try testing.expectEqual(protocol.Op.watch, watch_request.op);
    try watch.writeFrame("{\"v\":20,\"id\":1,\"ok\":true,\"epoch\":5,\"through\":0,\"stream\":\"snapshot\",\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":0,\"status\":\"idle\",\"text\":\"\"},\"tasks\":{\"revision\":0,\"rows\":[]},\"background\":{\"active_count\":0,\"latest\":null,\"rows\":[]},\"epoch\":5,\"attached\":true,\"busy\":true,\"memory\":{\"enabled\":false,\"revision\":0,\"active\":null,\"queued_count\":0,\"last_terminal\":null}}}", .{ .io = io, .timeout_ms = 2_000 });
    try watch.writeFrame("{\"v\":20,\"id\":1,\"ok\":true,\"epoch\":5,\"stream\":\"baseline\",\"base\":0,\"through\":0,\"entries\":[]}", .{ .io = io, .timeout_ms = 2_000 });
    // Three consecutive raw deltas (positions 4..6) that the display queue
    // coalesces into one payload. Earlier positions were already shortened.
    const page = try std.fmt.allocPrint(a, "{{\"v\":20,\"id\":1,\"ok\":true,\"epoch\":5,\"stream\":\"events\",\"from\":0,\"through\":6,\"tasks\":{{\"revision\":0,\"rows\":[]}},\"background\":{{\"active_count\":0,\"latest\":null,\"rows\":[]}},\"incomplete\":true,\"events\":[{{\"t\":\"text\",\"v\":\"a\",\"seq\":4}},{{\"t\":\"text\",\"v\":\"b\",\"seq\":5}},{{\"t\":\"text\",\"v\":\"c\",\"seq\":6}}]}}", .{});
    defer a.free(page);
    try watch.writeFrame(page, .{ .io = io, .timeout_ms = 2_000 });

    // A decoded cursor is not a publication fence: the last item can still be
    // between Client and Communication. Wait on the owned queue under its lock,
    // without consuming the first delta before the complete run is published.
    const communication = frontend.?.communication;
    const merged_deadline = std.Io.Clock.awake.now(io);
    var published = false;
    while (merged_deadline.untilNow(io, .awake).toMilliseconds() < 2_000) {
        communication.ready.drain();
        published = ready: {
            std.debug.assert(std.c.pthread_mutex_lock(&communication.mutex) == .SUCCESS);
            defer std.debug.assert(std.c.pthread_mutex_unlock(&communication.mutex) == .SUCCESS);
            for (communication.displays.items[communication.display_head..]) |display| {
                if (display.value != .event) continue;
                const item = display.value.event;
                if (item.event == .text and item.delivery_epoch == 5 and
                    item.delivery_first_sequence == 4 and item.delivery_sequence == 6 and
                    std.mem.eql(u8, item.event.text, "abc")) break :ready true;
            }
            break :ready false;
        };
        if (published) break;
        const remaining = 2_000 - merged_deadline.untilNow(io, .awake).toMilliseconds();
        if (remaining <= 0) break;
        var wake = [_]std.c.pollfd{.{ .fd = communication.ready.fd, .events = std.c.POLL.IN, .revents = 0 }};
        const result = std.c.poll(&wake, wake.len, @intCast(remaining));
        if (result < 0 and std.c._errno().* != @backingInt(std.c.E.INTR)) return error.PollFailed;
    }
    try testing.expect(published);
    var merged: ?session_client.Item = null;
    const poll_deadline = std.Io.Clock.awake.now(io);
    while (poll_deadline.untilNow(io, .awake).toMilliseconds() < 2_000) {
        if (try ui.poll(a)) |item| {
            merged = item;
            break;
        }
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    defer if (merged) |*item| item.deinit();
    try testing.expectEqualStrings("abc", merged.?.event.text);
    try testing.expect(std.mem.indexOf(u8, client.pubcfg.notice.?.text, "unavailable") != null);
    try testing.expectEqual(@as(u64, 4), merged.?.delivery_first_sequence);
    try testing.expectEqual(@as(u64, 6), merged.?.delivery_sequence);
    // The whole span is proven, not only position 6; the receiver writes one
    // exact range frame and no intermediate positions stay phantom.
    try ui.acknowledgeRange(5, merged.?.delivery_first_sequence, merged.?.delivery_sequence);
    const span = (try readWatchFrame(&watch, a)).ack;
    try testing.expectEqual(@as(u64, 4), span.first);
    try testing.expectEqual(@as(u64, 6), span.sequence);
    try ackReply(&watch, a, span.id, 5, span.first, span.sequence, 3, true);
    const settled = std.Io.Clock.awake.now(io);
    while (settled.untilNow(io, .awake).toMilliseconds() < 2_000) {
        if (client.stream.?.ackState().pending == 0) break;
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    try testing.expectEqual(@as(usize, 0), client.stream.?.ackState().pending);
    try testing.expectEqual(@as(u64, 3), client.stream.?.ackState().confirmed_through);
    var quiet = [_]std.c.pollfd{.{ .fd = watch.fd, .events = std.c.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(c_int, 0), std.c.poll(&quiet, 1, 40));
}
test "a v16 worker is refused while the current live activity baseline is adopted" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path);
    var dir = try unix.Directory.resolveUnder(a, path[0..n], "version-peer", @intCast(std.c.getuid()));
    defer dir.deinit();
    var listener = try unix.Listener.bind(a, &dir, "worker.sock", .{});
    defer listener.deinit();
    const id = try ids.generate(io);
    var saw_hello = std.atomic.Value(bool).init(false);
    var peer = try std.Io.concurrent(io, protocolVersionPeer, .{ a, io, &listener, &saw_hello, id, path[0..n] });
    var peer_pending = true;
    defer if (peer_pending) peer.cancel(io);
    {
        const client = try Client.init(a, io, null, .foreground, path[0..n], path[0..n]);
        defer client.deinit();

        const record: registry.Record = .{
            .id = id,
            .project = path[0..n],
            .endpoint = listener.path,
            .owner = .foreground,
            .owner_instance = "0123456789abcdef",
            .state = "running",
            .pid = @intCast(std.c.getpid()),
            .generation = 1,
        };
        // A previous-version envelope for the current greeting: explicit, sanitized refusal.
        try testing.expectError(error.ProtocolMismatch, client.joinRecorded(&record, id, .{ .picker = null }));
        try testing.expect(client.conn == null and client.session == null);
        try testing.expectEqual(@as(u64, 0), client.epoch);
        try testing.expect(client.stream == null);
        try testing.expectEqualStrings("ProtocolMismatch", session_client.describe(error.ProtocolMismatch));
        // A previous-version worker that simply rejects and closes the frame is the same
        // fail-closed class: no adoption and no automatic restart or kill.
        try testing.expectError(error.ProtocolMismatch, client.joinRecorded(&record, id, .{ .picker = null }));
        try testing.expect(client.conn == null and client.session == null and client.epoch == 0);
        // The compatible path is unchanged: exact current greeting, session identity,
        // watch capability and attach epoch are accepted together.
        try testing.expect(try client.joinRecorded(&record, id, .{ .picker = null }));
        try testing.expect(client.conn != null and client.stream != null);
        try testing.expectEqual(@as(u64, 7), client.epoch);
        try testing.expectEqual(id, client.session.?);
        try testing.expectEqual(@as(usize, 1), client.state.tasks.rows.len);
        try testing.expectEqual(@as(u64, 41), client.state.tasks.rows[0].id);
        try testing.expectEqualStrings("reading", client.state.tasks.rows[0].detail.slice());
        try testing.expectEqualDeep(client.state.tasks, client.snap.tasks);
        // The temporary candidate and parsed frames have both been released.
        try testing.expectEqualStrings("owner-42", client.state.background.rows()[0].id.slice());
        try testing.expectEqual(client.cache.background.rows().ptr, client.state.background.rows().ptr);
        const published = try client.exportProjection();
        defer published.deinit();
        try testing.expect(published.state.background.rows().ptr != client.state.background.rows().ptr);
        client.loseView();
        try testing.expectEqual(@as(usize, 0), client.state.tasks.rows.len);
        try testing.expectEqual(@as(usize, 0), client.state.background.rows().len);
        try testing.expectEqualStrings("full owner command", published.snapshot.background.rows()[0].command.slice());
    }
    // The block's deferred client.deinit() joins the subscription before the
    // peer task is awaited, so the fake worker never outlives its sockets.
    peer.await(io);
    peer_pending = false;
    try testing.expect(saw_hello.load(.acquire));
}
test "settings wait progress drains the pending page before the next stream page" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    var watch = try TestWatch.start(client, 0);
    defer watch.peer.close();
    try watch.baseline(0, "");

    const wait: unix.Wait = .{ .io = testing.io, .timeout_ms = 2_000 };
    const first = try readyPage(a, 0, 2, &.{ 1, 2 }, "first page");
    defer a.free(first);
    try watch.peer.writeFrame(first, wait);
    const next = try readyPage(a, 2, 3, &.{3}, "next page");
    defer a.free(next);
    try watch.peer.writeFrame(next, wait);

    const Progress = struct {
        pair: *Pair,
        received_first: bool = false,
        replied: bool = false,

        fn tick(raw: ?*anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (self.replied) return;
            const c = self.pair.client;
            if (!self.received_first) {
                var item = (try c.nextDisplay()) orelse return;
                defer item.deinit();
                try testing.expectEqual(@as(u64, 1), item.delivery_sequence);
                try testing.expectEqualStrings("first page", item.event.text);
                self.received_first = true;
            }
            // Release the settings reply only when the next raw page is
            // readable and the first page's second item is still pending.
            if (!c.stream.?.buffered()) return;
            const bytes = switch (try self.pair.server.readStep()) {
                .pending => return,
                .eof => return error.MissingSettingsRequest,
                .frame => |frame| frame,
            };
            defer c.a.free(bytes);
            var req = try protocol.parseRequest(c.a, bytes);
            defer req.deinit();
            try testing.expectEqual(protocol.Op.settings, req.op);
            try testing.expectEqual(@as(usize, 1), c.pending.items.len);
            try self.pair.reply(req.id, "\"available\":true");
            self.replied = true;
        }
    };
    var progress: Progress = .{ .pair = &pair };
    client.wait_progress_context = &progress;
    client.wait_progress_fn = Progress.tick;
    defer {
        client.wait_progress_fn = null;
        client.wait_progress_context = null;
    }
    client.dirty = true;
    var second = (try client.nextDisplay()) orelse return error.MissingPendingItem;
    defer second.deinit();
    try testing.expect(progress.replied);
    try testing.expectEqual(@as(u64, 2), second.delivery_sequence);
    try testing.expectEqualStrings("first page", second.event.text);
    try testing.expectEqual(@as(u64, 2), client.cursor);
    var third = (try client.nextDisplay()) orelse return error.MissingNextPage;
    defer third.deinit();
    try testing.expectEqual(@as(u64, 3), third.delivery_sequence);
    try testing.expectEqualStrings("next page", third.event.text);
    try testing.expect((try client.nextDisplay()) == null);
    try testing.expect(client.conn != null and client.stream != null and client.state.available);
    try testing.expectEqual(@as(u64, 5), client.epoch);
}

test "buffered event readiness and draining never fetch a new socket page" {
    var pair = try pairOf(testing.allocator);
    defer pair.deinit();
    const client = pair.client;
    try testing.expect(!Client.bufferedFn(client));
    {
        var event = try session_client.ownEvent(testing.allocator, 5, .{ .text = "already decoded" });
        errdefer event.deinit();
        try client.pending.append(testing.allocator, event);
    }
    try testing.expect(Client.bufferedFn(client));
    var received = (try Client.pollFn(client, testing.allocator)).?;
    defer received.deinit();
    try testing.expectEqualStrings("already decoded", received.event.text);
    try testing.expect(!Client.bufferedFn(client));
    // A queued terminal is delivered without a final snapshot RPC, even when
    // the watch is already gone. An empty poll must fail closed, not switch to
    // settings/snapshot/history/events traffic on the controller socket.
    {
        var terminal = try session_client.ownEvent(testing.allocator, 5, .{ .finished = .{ .status = .success } });
        errdefer terminal.deinit();
        try client.pending.append(testing.allocator, terminal);
    }
    var last = (try Client.pollFn(client, testing.allocator)).?;
    defer last.deinit();
    try testing.expectEqual(.success, last.event.finished.status);
    try expectNoFrame(&pair);
    try testing.expectError(error.Unavailable, Client.pollFn(client, testing.allocator));
    try testing.expect(client.conn == null and client.epoch == 0);
    try testing.expect((try pair.server.readFrame(.{ .io = testing.io, .timeout_ms = 100 })) == null);
}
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

test "browser login client IPC publishes the URL and submits the callback only to its worker" {
    var pair = try pairOf(testing.allocator);
    defer pair.deinit();
    const client = pair.client;
    var peer = try std.Io.concurrent(testing.io, serveBrowserLogin, .{&pair});
    var joined = false;
    defer if (!joined) {
        peer.cancel(testing.io) catch {};
    };
    _ = try client.perform(5, .{ .codex_login = .{ .action = .start, .generation = 0 } });
    try testing.expectEqualStrings(browser_test_url, client.state.codex_login.authorizationUrl());
    try testing.expectEqual(codex_login.Status.pending, client.state.codex_login.status);
    _ = try client.perform(5, .{ .codex_login = .{ .action = .{ .submit = browser_test_callback }, .generation = client.state.codex_login.generation } });
    joined = true;
    try peer.await(testing.io);
    try testing.expectEqual(codex_login.Status.succeeded, client.state.codex_login.status);
    try testing.expectEqualStrings("", client.state.codex_login.authorizationUrl());
    try expectNoFrame(&pair);
}

test "browser callback admission rejects invalid or detached input without IPC" {
    var pair = try connectClientWithControl(testing.allocator);
    defer pair.deinit();
    const oversized: [codex_login.max_callback_bytes + 1]u8 = @splat('x');
    for ([_][]const u8{ "", &oversized, "x\x00y", "\xff" }) |bytes| {
        try testing.expectError(error.InvalidInput, Client.codexLoginFn(pair.client, .{ .submit = bytes }, 1));
    }
    try testing.expectError(error.InvalidSequence, Client.codexLoginFn(pair.client, .start, 1));
    try testing.expect(pair.client.conn == null);
    try testing.expectError(error.StaleControl, Client.codexLoginFn(pair.client, .{ .submit = browser_test_callback }, 1));
    try expectNoFrame(&pair);
}

test "refresh snapshot validates typed fields and keeps a later result over delayed watch" {
    const Fixture = struct {
        fn deliver(c: *Client, event: refresh_event.Event, ordered: bool) !void {
            var out = protocol.Out.init(testing.allocator);
            defer out.deinit();
            try out.ok(1);
            try protocol.encodeSnapshot(&out, .{ .session = c.session.?, .project = "/test", .owner = .foreground, .epoch = c.epoch, .metadata_refresh = event });
            const bytes = try out.finish();
            defer testing.allocator.free(bytes);
            var response = try parseObject(testing.allocator, bytes);
            defer response.deinit();
            try c.adoptSnapshotMode(&response, ordered);
        }
    };
    var pair = try pairOf(testing.allocator);
    defer pair.deinit();
    const c = pair.client;
    c.session = "0123456789abcdef0123456789abcdef".*;
    var done = (refresh_event.Event{}).begin(.manual);
    const started = done;
    done.publish(.finished, .official_failed);
    try Fixture.deliver(c, done, false);
    try Fixture.deliver(c, started, true);
    try Fixture.deliver(c, done, true);
    try testing.expectEqualDeep(done, c.cache.metadata_refresh);
    const next = done.begin(.automatic);
    try Fixture.deliver(c, next, true);
    try Fixture.deliver(c, done, false);
    c.rebuild();
    try testing.expectEqualDeep(next, c.state.metadata_refresh);
    for ([_][]const u8{
        "{}",
        "{\"metadata_refresh\":{}}",
        "{\"metadata_refresh\":{\"generation\":0,\"revision\":1,\"phase\":\"started\",\"result\":\"pending\",\"origin\":\"login\"}}",
        "{\"metadata_refresh\":{\"generation\":8,\"revision\":2,\"phase\":\"finished\",\"result\":\"pending\",\"origin\":\"manual\"}}",
        "{\"metadata_refresh\":{\"generation\":8,\"revision\":2,\"phase\":\"waiting_public\",\"result\":\"public_updated\",\"origin\":\"automatic\"}}",
    }) |json| {
        var invalid = try parseObject(testing.allocator, json);
        defer invalid.deinit();
        try testing.expectError(error.ProtocolError, decodeRefresh(invalid.object));
    }
}

test "suggestion snapshot rejects malformed and stale views before cache publication" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const c = pair.client;
    c.session = "0123456789abcdef0123456789abcdef".*;
    const prefix = "{\"snapshot\":{\"metadata_refresh\":null,\"session\":\"0123456789abcdef0123456789abcdef\",\"tasks\":{\"revision\":0,\"rows\":[]},\"background\":{\"active_count\":0,\"latest\":null,\"rows\":[]}";
    const field = ",\"suggestion\":";
    const ready = prefix ++ field ++ "{\"generation\":18446744073709551615,\"status\":\"ready\",\"text\":\"Next?\"}}}";
    var valid = try parseObject(a, ready);
    defer valid.deinit();
    try c.adoptSnapshot(&valid); // Read-only control RPC must not jump the display queue.
    try testing.expectEqual(.idle, c.cache.suggestion.status);
    try c.adoptSnapshotMode(&valid, true);
    try testing.expectEqual(std.math.maxInt(u64), c.cache.suggestion.generation);
    for ([_][]const u8{
        prefix ++ "}}",
        prefix ++ field ++ "null}}",
        prefix ++ field ++ "{\"generation\":1,\"status\":\"ready\"}}}",
        prefix ++ field ++ "{\"generation\":0,\"status\":\"generating\",\"text\":\"\"}}}",
        prefix ++ field ++ "{\"generation\":4,\"status\":\"unknown\",\"text\":\"\"}}}",
        prefix ++ field ++ "{\"generation\":0,\"status\":\"model_unavailable\",\"text\":\"\"}}}",
        prefix ++ field ++ "{\"generation\":4,\"status\":\"channel_unavailable\",\"text\":\"Not adoptable\"}}}",
        prefix ++ field ++ "{\"generation\":\"4\",\"status\":\"idle\",\"text\":\"\"}}}",
        prefix ++ field ++ "{\"generation\":4,\"status\":\"generating\",\"text\":\"old\"}}}",
        prefix ++ field ++ "{\"generation\":4,\"status\":\"idle\",\"text\":\"\",\"extra\":false}}}",
        prefix ++ field ++ "{\"generation\":4,\"status\":\"ready\",\"text\":\"\"}}}",
        prefix ++ field ++ "{\"generation\":4,\"status\":\"ready\",\"text\":\"!command\\nsecond line\"}}}",
    }) |json| {
        var invalid = try parseObject(a, json);
        defer invalid.deinit();
        try testing.expectError(error.ProtocolError, c.adoptSnapshot(&invalid));
        try testing.expectEqualStrings("Next?", c.cache.suggestion.text.slice());
    }
    var command = try parseObject(a, prefix ++ field ++ "{\"generation\":18446744073709551615,\"status\":\"ready\",\"text\":\"!command\"}}}");
    defer command.deinit();
    try c.adoptSnapshotMode(&command, true);
    try testing.expectEqualStrings("!command", c.cache.suggestion.text.slice());
    var old = try parseObject(a, prefix ++ field ++ "{\"generation\":2,\"status\":\"ready\",\"text\":\"Old\"}}}");
    defer old.deinit();
    try testing.expectError(error.ProtocolError, c.adoptSnapshotMode(&old, true));
    c.session = "fedcba9876543210fedcba9876543210".*;
    try testing.expectError(error.ProtocolError, c.adoptSnapshotMode(&valid, true));
    c.loseView();
    try testing.expectEqual(.idle, c.state.suggestion.status);
    try testing.expectEqual(.idle, c.snap.suggestion.status);
}
test "client rejects private or misplaced fields in a browser login snapshot" {
    var pair = try pairOf(testing.allocator);
    defer pair.deinit();
    const prefix = "{\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":0,\"status\":\"idle\",\"text\":\"\"},\"tasks\":{\"revision\":0,\"rows\":[]},\"background\":{\"active_count\":0,\"latest\":null,\"rows\":[]},\"codex_login\":{\"generation\":1,\"failure\":null,";
    const suffix = "}}}";
    for ([_][]const u8{
        prefix ++ "\"status\":\"pending\",\"code\":\"old-device-code\"" ++ suffix,
        prefix ++ "\"status\":\"pending\",\"url\":\"\",\"callback\":\"private\"" ++ suffix,
        prefix ++ "\"status\":\"pending\",\"url\":\"" ++ browser_test_callback ++ "\"" ++ suffix,
        prefix ++ "\"status\":\"canceled\",\"url\":\"" ++ browser_test_url ++ "\"" ++ suffix,
    }) |json| {
        var response = try parseObject(testing.allocator, json);
        defer response.deinit();
        try testing.expectError(error.ProtocolError, pair.client.adoptSnapshot(&response));
        try testing.expect(!pair.client.cache.valid);
    }
}

test "worker settings callbacks carry the control epoch" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;

    // model_select, then the settings refresh and the snapshot refresh.
    try pair.reply(1, "\"selected\":true");
    try pair.reply(2, "\"available\":true,\"model\":\"m3\"");
    try pair.reply(3, "\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":0,\"status\":\"idle\",\"text\":\"\"},\"tasks\":{\"revision\":0,\"rows\":[]},\"background\":{\"active_count\":0,\"latest\":null,\"rows\":[]}}");
    try Client.selectModelFn(@ptrCast(client), "m3");

    const select = try readFrameJson(&pair, a);
    defer select.deinit();
    try std.testing.expectEqualStrings("model_select", select.value.object.get("op").?.string);
    try std.testing.expectEqualStrings("m3", select.value.object.get("name").?.string);
    try std.testing.expectEqual(@as(i64, 5), select.value.object.get("epoch").?.integer);

    const settings = try readFrameJson(&pair, a);
    defer settings.deinit();
    try std.testing.expectEqualStrings("settings", settings.value.object.get("op").?.string);
    try std.testing.expectEqual(@as(i64, 5), settings.value.object.get("epoch").?.integer);
    try std.testing.expect(settings.value.object.get("project") == null);
    try std.testing.expect(client.state.available);
}
test "initial settings keep baseline readiness gated until the reply returns" {
    var pair = try pairOf(testing.allocator);
    defer pair.deinit();
    const client = pair.client;
    client.need_history = true;
    client.initial_settings_loading = true;
    // A progress callback has now consumed the baseline, but the settings
    // reply which owns the control socket is still outstanding.
    client.need_history = false;
    client.rebuild();
    try testing.expect(!client.snap.available);
    client.initial_settings_loading = false;
    client.rebuild();
    try testing.expect(client.snap.available);
}
test "settings advisory keeps producer kind and id and rejects text-only replacements" {
    var pair = try pairOf(testing.allocator);
    defer pair.deinit();
    const client = pair.client;
    try adoptTestSettings(client, "{\"settings_notice\":{\"id\":8,\"kind\":\"warning\",\"text\":\"Ready\"}}");
    for ([_][]const u8{
        "{\"settings_notice\":\"Ready\"}",
        "{\"settings_notice\":{\"id\":9,\"text\":\"Ready\"}}",
        "{\"settings_notice\":{\"id\":0,\"kind\":\"plain\",\"text\":\"Ready\"}}",
    }) |invalid| try testing.expectError(error.ProtocolError, adoptTestSettings(client, invalid));
    try testing.expectEqual(@as(u64, 8), client.pubcfg.notice.?.event.id);
    try testing.expect(client.pubcfg.notice.?.kind == .warning);
    try adoptTestSettings(client, "{\"settings_notice\":{\"id\":9,\"kind\":\"plain\",\"text\":\"Ready\"}}");
    try testing.expectEqual(@as(u64, 9), client.pubcfg.notice.?.event.id);
    try testing.expect(client.pubcfg.notice.?.kind == .plain);
    try testing.expectEqualStrings("Ready", client.pubcfg.notice.?.text);
}

test "settings configuration revision ignores only root envelope and context" {
    var pair = try pairOf(testing.allocator);
    defer pair.deinit();
    const client = pair.client;
    try adoptTestSettings(client, "{\"id\":1,\"model\":\"m1\",\"effort\":\"high\",\"context\":{\"tokens\":1,\"known\":true,\"limit\":10},\"models\":[{\"name\":\"m1\",\"protocol\":\"chat\",\"context_tokens\":32768}]}");
    try testing.expectEqual(@as(u64, 1), client.configuration_revision);
    try testing.expectEqual(@as(usize, 1), client.pubcfg.models.len);
    try testing.expectEqualStrings("m1", client.pubcfg.models[0].name);
    try adoptTestSettings(client, "{\"models\":[{\"context_tokens\":32768,\"protocol\":\"chat\",\"name\":\"m1\"}],\"context\":{\"limit\":10,\"known\":true,\"tokens\":1},\"effort\":\"high\",\"model\":\"m1\",\"id\":2}");
    try testing.expectEqual(@as(u64, 1), client.configuration_revision);
    try adoptTestSettings(client, "{\"id\":3,\"model\":\"m1\",\"effort\":\"high\",\"context\":{\"tokens\":5,\"known\":false,\"limit\":20},\"models\":[{\"name\":\"m1\",\"protocol\":\"chat\",\"context_tokens\":32768}]}");
    try testing.expectEqual(@as(u64, 1), client.configuration_revision);
    const context = client.pubcfg.doc.?.value.object.get("context").?.object;
    try testing.expectEqual(@as(i64, 5), context.get("tokens").?.integer);
    try testing.expect(!context.get("known").?.bool);
    try testing.expectEqual(@as(i64, 20), context.get("limit").?.integer);
    client.rebuild();

    const changes = [_][]const u8{
        "{\"model\":\"m2\",\"effort\":\"high\",\"models\":[{\"name\":\"m1\",\"protocol\":\"chat\",\"context_tokens\":32768}]}",
        "{\"model\":\"m2\",\"effort\":\"low\",\"models\":[{\"name\":\"m1\",\"protocol\":\"chat\",\"context_tokens\":32768}]}",
        "{\"model\":\"m2\",\"effort\":\"low\",\"settings_notice\":{\"id\":1,\"kind\":\"warning\",\"text\":\"a\"},\"models\":[{\"name\":\"m1\",\"protocol\":\"chat\",\"context_tokens\":32768}]}",
        "{\"model\":\"m2\",\"effort\":\"low\",\"settings_notice\":{\"id\":1,\"kind\":\"warning\",\"text\":\"a\"},\"limits\":{\"command_timeout_ms\":42},\"models\":[{\"name\":\"m1\",\"protocol\":\"chat\",\"context_tokens\":32768}]}",
        "{\"model\":\"m2\",\"effort\":\"low\",\"settings_notice\":{\"id\":1,\"kind\":\"warning\",\"text\":\"a\"},\"limits\":{\"command_timeout_ms\":42},\"models\":[{\"name\":\"m3\",\"protocol\":\"chat\",\"context_tokens\":32768}]}",
    };
    for (changes, 0..) |json, i| {
        try adoptTestSettings(client, json);
        try testing.expectEqual(@as(u64, @intCast(i + 2)), client.configuration_revision);
        try adoptTestSettings(client, json);
        try testing.expectEqual(@as(u64, @intCast(i + 2)), client.configuration_revision);
        if (i == 3) try testing.expectEqual(@as(u32, 42), client.pubcfg.limits.command_timeout_ms);
    }
    try testing.expectEqual(@as(usize, 1), client.pubcfg.models.len);
    try testing.expectEqualStrings("m3", client.pubcfg.models[0].name);
}
test "public settings equality respects nested fields arrays and depth bound" {
    const cases = [_][2][]const u8{
        .{ "{\"x\":{\"id\":1}}", "{\"x\":{\"id\":2}}" },
        .{ "{\"x\":{\"context\":1}}", "{\"x\":{\"context\":2}}" },
        .{ "{\"x\":[1,2]}", "{\"x\":[2,1]}" },
        .{ "{\"x\":1}", "{\"x\":1.0}" },
        .{ "{\"initial_context\":1}", "{\"initial_context\":2}" },
    };
    for (cases) |case| {
        var a = try std.json.parseFromSlice(std.json.Value, testing.allocator, case[0], .{});
        defer a.deinit();
        var b = try std.json.parseFromSlice(std.json.Value, testing.allocator, case[1], .{});
        defer b.deinit();
        try testing.expect(!publicSettingsEqual(a.value, b.value, 0));
    }
    var nested: [131]u8 = undefined;
    @memset(nested[0..65], '[');
    nested[65] = '0';
    @memset(nested[66..], ']');
    var deep = try std.json.parseFromSlice(std.json.Value, testing.allocator, &nested, .{});
    defer deep.deinit();
    try testing.expect(!publicSettingsEqual(deep.value, deep.value, 0));
}
test "snapshot and settings project into the UI state without pointers" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;

    try pair.reply(1, "\"available\":true,\"model\":\"m1\",\"provider\":\"deepseek\",\"effort\":\"high\",\"configured\":1,\"providers\":[{\"name\":\"deepseek\"}]");
    var settings = try client.readResponse(1, quick_timeout_ms);
    try client.adoptSettings(settings.object, .worker);
    settings.deinit();
    try std.testing.expectEqualStrings("m1", client.pubcfg.model);
    try std.testing.expectEqual(shared.ReasoningEffort.high, client.pubcfg.effort);
    try std.testing.expectEqual(@as(usize, 1), client.pubcfg.providers.len);
    try std.testing.expectEqual(@as(u8, 1), client.pubcfg.configured);

    try pair.reply(2, "\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":0,\"status\":\"idle\",\"text\":\"\"},\"tasks\":{\"revision\":0,\"rows\":[]},\"background\":{\"active_count\":0,\"latest\":null,\"rows\":[]},\"session\":\"0123456789abcdef0123456789abcdef\",\"project\":\"/p\",\"owner\":\"foreground\",\"busy\":true,\"phase\":\"calling_model\",\"task\":4,\"task_kind\":\"prompt\",\"epoch\":5,\"attached\":true,\"queue_revision\":9,\"steering\":1,\"follow_up\":0,\"previews\":[{\"id\":5,\"kind\":\"steering\",\"text\":\"next\"}],\"ctx\":{\"tokens\":10,\"limit\":100,\"known\":true},\"memory\":{\"enabled\":false,\"revision\":0,\"active\":null,\"queued_count\":0,\"last_terminal\":null}}");
    var snapshot = try client.readResponse(2, quick_timeout_ms);
    try client.adoptSnapshot(&snapshot);
    snapshot.deinit();
    client.rebuild();

    const published = Client.snapshotFn(@ptrCast(client));
    try std.testing.expect(published.available);
    try std.testing.expect(published.busy);
    try std.testing.expect(published.attached);
    try std.testing.expectEqual(@as(u64, 5), published.control_epoch);
    try std.testing.expectEqual(@as(u64, 9), published.queue_revision);
    try std.testing.expectEqual(@as(usize, 1), published.previews.len);
    try std.testing.expectEqualStrings("next", published.previews[0].text);

    const projection = try client.exportProjection();
    defer projection.deinit();
    const state = projection.state;
    try std.testing.expect(state.available);
    try std.testing.expect(state.runtime == null);
    try std.testing.expectEqual(@as(?r.ContextSnapshot, .{ .tokens = 10, .limit = 100, .known = true }), state.initial_context);
    try std.testing.expectEqualStrings("m1", state.model);
    try std.testing.expectEqual(@as(u8, 1), state.configured_providers);
    // The projection copies: mutating the wire bytes later cannot reach the UI.
    try std.testing.expect(state.models.len == 0);
}
test "snapshot attachment and owner queues do not replace display items" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;

    try client.pushEvent(.{ .string = "{\"t\":\"text\",\"epoch\":5,\"v\":\"queued display\"}" });
    try pair.reply(1, "\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":0,\"status\":\"idle\",\"text\":\"\"},\"tasks\":{\"revision\":0,\"rows\":[]},\"background\":{\"active_count\":0,\"latest\":null,\"rows\":[]},\"epoch\":5,\"attached\":false,\"pending\":99,\"queue_revision\":9,\"steering\":2,\"follow_up\":1,\"newest_id\":17,\"newest_bytes\":24,\"previews\":[{\"id\":17,\"kind\":\"steering\",\"text\":\"next\"},{\"id\":18,\"kind\":\"follow_up\",\"text\":\"later\"}],\"memory\":{\"enabled\":false,\"revision\":0,\"active\":null,\"queued_count\":0,\"last_terminal\":null}}");
    {
        var response = try client.readResponse(1, quick_timeout_ms);
        defer response.deinit();
        try client.adoptSnapshot(&response);
    }
    client.rebuild();
    const first = Client.snapshotFn(@ptrCast(client));
    // The wire attachment flag cannot override the live connection and epoch.
    try testing.expect(first.attached);
    try testing.expectEqual(@as(u64, 5), first.control_epoch);
    try testing.expectEqual(@as(u64, 9), first.queue_revision);
    try testing.expectEqual(@as(usize, 2), first.steering);
    try testing.expectEqual(@as(usize, 1), first.follow_up);
    try testing.expectEqual(@as(?u64, 17), first.newest_id);
    try testing.expectEqual(@as(usize, 24), first.newest_bytes);
    try testing.expectEqual(@as(usize, 2), first.previews.len);
    try testing.expectEqual(@as(u64, 17), first.previews[0].id);
    try testing.expectEqual(session_client.QueueKind.steering, first.previews[0].kind);
    try testing.expectEqualStrings("next", first.previews[0].text);
    try testing.expectEqual(@as(u64, 18), first.previews[1].id);
    try testing.expectEqual(session_client.QueueKind.follow_up, first.previews[1].kind);
    try testing.expectEqualStrings("later", first.previews[1].text);
    try testing.expectEqual(@as(usize, 1), client.pending.items.len);
    try testing.expect(Client.bufferedFn(@ptrCast(client)));

    // The pending permission on the wire is not the owned display queue.
    try pair.reply(2, "\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":0,\"status\":\"idle\",\"text\":\"\"},\"tasks\":{\"revision\":0,\"rows\":[]},\"background\":{\"active_count\":0,\"latest\":null,\"rows\":[]},\"epoch\":5,\"attached\":true,\"pending\":null,\"queue_revision\":10,\"steering\":0,\"follow_up\":1,\"previews\":[{\"id\":18,\"kind\":\"follow_up\",\"text\":\"later\"}],\"memory\":{\"enabled\":false,\"revision\":0,\"active\":null,\"queued_count\":0,\"last_terminal\":null}}");
    {
        var response = try client.readResponse(2, quick_timeout_ms);
        defer response.deinit();
        try client.adoptSnapshot(&response);
    }
    client.rebuild();
    const second = Client.snapshotFn(@ptrCast(client));
    try testing.expect(second.attached);
    try testing.expectEqual(@as(u64, 10), second.queue_revision);
    try testing.expectEqual(@as(usize, 0), second.steering);
    try testing.expectEqual(@as(usize, 1), second.follow_up);
    try testing.expectEqual(@as(usize, 1), second.previews.len);
    try testing.expectEqual(@as(u64, 18), second.previews[0].id);
    try testing.expectEqual(session_client.QueueKind.follow_up, second.previews[0].kind);
    try testing.expectEqualStrings("later", second.previews[0].text);
    try testing.expectEqual(@as(usize, 1), client.pending.items.len);
    var item = (try Client.pollFn(@ptrCast(client), a)) orelse return error.TestUnexpectedResult;
    defer item.deinit();
    try testing.expectEqual(@as(usize, 0), client.pending.items.len);
    try testing.expectEqual(@as(u64, 5), item.epoch);
    try testing.expectEqualStrings("queued display", item.event.text);

    client.epoch = 0;
    client.rebuild();
    try testing.expect(!Client.snapshotFn(@ptrCast(client)).attached);
    client.epoch = 5;
    client.rebuild();
    try testing.expect(Client.snapshotFn(@ptrCast(client)).attached);
    client.loseView();
    client.epoch = 5;
    client.rebuild();
    try testing.expect(!Client.snapshotFn(@ptrCast(client)).attached);
    try testing.expectEqualStrings("queued display", item.event.text);
}
test "batch progress outlives its watch page and loses authority on takeover" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    const wire = "{\"t\":\"batch_progress\",\"epoch\":5,\"id\":3,\"index\":2,\"total\":3,\"command\":\"job three\",\"phase\":\"timed_out\",\"started_ms\":3,\"duration_ms\":13,\"exit_code\":null,\"signal\":15}";
    {
        var doc = try std.json.parseFromSlice(std.json.Value, a, wire, .{ .allocate = .alloc_always });
        defer doc.deinit();
        try client.pushEvent(doc.value);
        @memset(@constCast(doc.value.object.get("command").?.string), 'x');
    }
    var item = (try Client.pollFn(@ptrCast(client), a)).?;
    defer item.deinit();
    try testing.expectEqualStrings("job three", item.event.batch_progress.command);
    try testing.expectEqual(@as(?u64, null), item.tool_ordinal);
    client.epoch = 6;
    try testing.expectError(error.StaleControl, client.pushEvent(.{ .string = wire }));
}

test "decoded display items outlive their wire documents" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    const wire = try a.dupe(u8,
        \\{"t":"assistant","epoch":5,"disp_trunc":true,"canon_complete":false,"blocks":[{"k":"text","v":"answer"},{"k":"reasoning","v":"because"},{"k":"tool_call","id":"call-1","name":"search","args":"q=1","item":"item-1"},{"k":"tool_result","id":"call-1","v":"done","is_error":true,"canceled":true,"trunc":true}]}
    );
    defer a.free(wire);

    // Both the string and object paths release their decoded document before
    // the queued item is consumed. The object path also releases its JSON doc.
    try client.pushEvent(.{ .string = wire });
    {
        var doc = try std.json.parseFromSlice(std.json.Value, a, wire, .{ .allocate = .alloc_always });
        defer doc.deinit();
        try client.pushEvent(doc.value);
    }
    @memset(wire, 0);
    try testing.expectEqual(@as(usize, 2), client.pending.items.len);
    var first = (try Client.pollFn(@ptrCast(client), a)) orelse return error.TestUnexpectedResult;
    defer first.deinit();
    var second = (try Client.pollFn(@ptrCast(client), a)) orelse return error.TestUnexpectedResult;
    defer second.deinit();
    try testing.expectEqual(@as(usize, 0), client.pending.items.len);
    client.loseView();
    for ([_]*const session_client.Item{ &first, &second }) |item| {
        try testing.expectEqual(@as(u64, 5), item.epoch);
        try testing.expect(item.display_truncated);
        try testing.expect(!item.canonical_complete);
        const blocks = item.event.assistant_committed;
        try testing.expectEqual(@as(usize, 4), blocks.len);
        try testing.expectEqualStrings("answer", blocks[0].text);
        try testing.expectEqualStrings("because", blocks[1].reasoning);
        try testing.expectEqualStrings("call-1", blocks[2].tool_call.id);
        try testing.expectEqualStrings("search", blocks[2].tool_call.name);
        try testing.expectEqualStrings("q=1", blocks[2].tool_call.arguments);
        try testing.expectEqualStrings("item-1", blocks[2].tool_call.item_id.?);
        try testing.expectEqualStrings("call-1", blocks[3].tool_result.call_id);
        try testing.expectEqualStrings("done", blocks[3].tool_result.text);
        try testing.expect(blocks[3].tool_result.is_error);
        try testing.expect(blocks[3].tool_result.canceled);
        try testing.expect(blocks[3].tool_result.truncated);
    }
}
test "real host settings reply projects providers flags and pending effort" {
    const a = testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const project_len = try tmp.dir.realPath(io, &path_buffer);
    const project = path_buffer[0..project_len];
    var environ = std.process.Environ.Map.init(a);
    defer environ.deinit();
    try environ.put("HOME", project);

    const host_id = try ids.generate(io);
    const session_host = @import("../app/session_host.zig");
    const host = try session_host.SessionHost.init(a, io, &environ, .{ .project = project, .id = host_id, .owner = .daemon });
    defer host.deinit();

    const models = [_]core_config.Model{
        .{ .name = "native/official-model", .context_tokens = 32_000, .output_tokens = 4_000 },
        .{ .name = "native/disabled-model", .context_tokens = 64_000 },
    };
    const official = [_]bool{ true, false };
    const disabled = [_]bool{ false, true };
    const providers = [_]picker_module.Provider{
        .{ .name = "native", .allow_custom = true },
        .{ .name = "family", .allow_custom = true },
    };
    var view = HostSettingsView{
        .prev_fn = host.connection.current_fn,
        .prev_context = host.connection.context,
        .models = &models,
        .official = &official,
        .disabled = &disabled,
        .providers = &providers,
    };
    defer {
        host.connection.current_fn = view.prev_fn;
        host.connection.context = view.prev_context;
    }
    host.connection.current_fn = HostSettingsView.current;
    host.connection.context = &view;

    // The real owner frame, not a hand-written fixture object.
    var request = try protocol.parseRequest(a, "{\"v\":20,\"id\":60,\"op\":\"settings\"}");
    defer request.deinit();
    const frame = try host.dispatch(a, &request, 7, true);
    defer a.free(frame);
    var doc = try std.json.parseFromSlice(std.json.Value, a, frame, .{});
    defer doc.deinit();
    const object = switch (doc.value) {
        .object => |map| map,
        else => return error.ProtocolError,
    };

    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    try client.adoptSettings(object, .worker);

    // The owner publishes `providers`, so the picker can match model prefixes.
    try std.testing.expectEqual(@as(usize, 2), client.pubcfg.providers.len);
    try std.testing.expectEqualStrings("native", client.pubcfg.providers[0].name);
    try std.testing.expect(client.pubcfg.providers[0].allow_custom);
    try std.testing.expectEqual(@as(usize, 3), settings_model_picker.count(.off, client.pubcfg.models, client.pubcfg.providers, ""));
    try std.testing.expectEqual(@as(usize, 1), settings_model_picker.indexOf(.off, client.pubcfg.models, client.pubcfg.providers, "", "native/official-model"));
    try std.testing.expectEqual(@as(usize, 2), settings_model_picker.indexOf(.off, client.pubcfg.models, client.pubcfg.providers, "", "native/disabled-model"));

    // Both inline flags are index-aligned with the accepted model rows.
    try std.testing.expectEqual(@as(usize, 2), client.pubcfg.context_official.len);
    try std.testing.expectEqual(@as(usize, 2), client.pubcfg.disabled.len);
    for (client.pubcfg.models, 0..) |model, index| {
        if (std.mem.eql(u8, model.name, "native/official-model")) {
            try std.testing.expect(client.pubcfg.context_official[index] and !client.pubcfg.disabled[index]);
            try std.testing.expectEqual(@as(?u32, 4_000), model.output_tokens);
            try std.testing.expectEqual(core_config.ReasoningSource.metadata, model.output_source);
        } else {
            try std.testing.expect(!client.pubcfg.context_official[index] and client.pubcfg.disabled[index]);
            try std.testing.expectEqual(@as(?u32, null), model.output_tokens);
        }
    }

    try std.testing.expectEqual(shared.ReasoningEffort.medium, client.pubcfg.pending_effort.?);

    // The owned UI projection includes every parsed settings field.
    const projection = try client.exportProjection();
    defer projection.deinit();
    const state = projection.state;
    try std.testing.expectEqual(@as(usize, 2), state.models.len);
    try std.testing.expectEqualStrings("native/disabled-model", state.models[1].name);
    try std.testing.expect(state.model_disabled[1] and !state.model_context_official[1]);
    try std.testing.expectEqual(@as(usize, 2), state.model_providers.len);
    try std.testing.expectEqualStrings("native", state.model_providers[0].name);
    try std.testing.expectEqual(shared.ReasoningEffort.medium, state.pending_default_effort.?);

    // The real limits object carries the owner's request/task budgets, so the
    // client keeps them instead of the base defaults the decoder started from.
    const limits_object = switch (object.get("limits") orelse return error.ProtocolError) {
        .object => |map| map,
        else => return error.ProtocolError,
    };
    // A missing field or a wrong type is a protocol failure here, never a
    // silent zero that the real Host settings would otherwise pass.
    const decoded_request_timeout_ms = valueU64(limits_object.get("request_timeout_ms") orelse return error.ProtocolError) orelse return error.ProtocolError;
    const decoded_command_timeout_ms = valueU64(limits_object.get("command_timeout_ms") orelse return error.ProtocolError) orelse return error.ProtocolError;
    try std.testing.expectEqual(@as(u64, client.pubcfg.limits.request_timeout_ms), decoded_request_timeout_ms);
    try std.testing.expectEqual(@as(u64, client.pubcfg.limits.command_timeout_ms), decoded_command_timeout_ms);
    try std.testing.expect(client.pubcfg.limits.request_timeout_ms != 0 and client.pubcfg.limits.command_timeout_ms != 0);

    // Neither the exported selection nor a candidate name borrows from the
    // settings document, even after replacing the entire settings cache.
    try adoptTestSettings(client, "{\"suggestion_model\":null,\"suggestion_models\":[]}");
    try testing.expect(client.pubcfg.suggestion_model == null and client.pubcfg.suggestion_models.len == 0);
    try testing.expectEqualStrings(HostSettingsView.helper, state.suggestion_model.?);
    try testing.expectEqual(@as(usize, 1), state.suggestion_models.len);
    try testing.expectEqualStrings(HostSettingsView.helper, state.suggestion_models[0].name);
    try testing.expectEqual(@as(?u32, 4_000), state.suggestion_models[0].output_tokens);
}
test "limits decode the request and task budgets with the strict u32 rule" {
    const base = core_config.Limits{
        .command_timeout_ms = 1_000,
        .request_timeout_ms = 300_000,
    };
    const Decoder = struct {
        fn limits(text: []const u8, start: core_config.Limits) !core_config.Limits {
            var doc = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, text, .{});
            defer doc.deinit();
            return parseLimits(doc.value, start);
        }
    };

    // Non-default budgets decode next to the limits already handled inline.
    const decoded = try Decoder.limits("{\"request_timeout_ms\":10000,\"command_timeout_ms\":123456}", base);
    try std.testing.expectEqual(@as(u32, 10_000), decoded.request_timeout_ms);
    try std.testing.expectEqual(@as(u32, 123_456), decoded.command_timeout_ms);
    const hidden = try Decoder.limits("{\"show_reported_usage\":false}", base);
    try std.testing.expect(!hidden.show_reported_usage);

    // A larger configured pair is decoded exactly, not clamped by the base.
    const raised = try Decoder.limits("{\"request_timeout_ms\":60000,\"command_timeout_ms\":900000}", base);
    try std.testing.expectEqual(@as(u32, 60_000), raised.request_timeout_ms);
    try std.testing.expectEqual(@as(u32, 900_000), raised.command_timeout_ms);

    // Unparsable text, null, and a negative number keep the inherited values.
    const junk = try Decoder.limits("{\"request_timeout_ms\":\"abc\",\"command_timeout_ms\":null}", base);
    try std.testing.expectEqual(@as(u32, 300_000), junk.request_timeout_ms);
    try std.testing.expectEqual(@as(u32, 1_000), junk.command_timeout_ms);
    const negative = try Decoder.limits("{\"request_timeout_ms\":-1,\"command_timeout_ms\":-1}", base);
    try std.testing.expectEqual(@as(u32, 300_000), negative.request_timeout_ms);
    try std.testing.expectEqual(@as(u32, 1_000), negative.command_timeout_ms);

    // A non-object limits value leaves every field at its base value.
    const missing = try Decoder.limits("null", base);
    try std.testing.expectEqual(@as(u32, 300_000), missing.request_timeout_ms);
    try std.testing.expectEqual(@as(u32, 1_000), missing.command_timeout_ms);
}
test "accepted submit protects its echo and input history from an already staged baseline" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;

    var watch = try TestWatch.start(client, 0);
    defer watch.peer.close();
    const context = try protocol.encodeEvent(a, .{ .context_snapshot = .{ .tokens = 0, .limit = 32768 } });
    defer a.free(context);
    try watch.baseline(0, context);
    try testing.expect(client.pending.items[0].history_display_reset and client.pending.items[0].history_reset);

    try pair.reply(client.next_req + 1, "\"accepted\":true,\"duplicate\":false,\"task\":1,\"through\":1");
    try Client.submitFn(@ptrCast(client), client.epoch, .prompt, "first prompt");
    var item = (try client.nextDisplay()).?;
    defer item.deinit();
    try testing.expect(item.history_replay and item.event == .context_snapshot);
    try testing.expect(!item.history_display_reset and !item.history_reset);
    try testing.expectEqual(@as(u64, 0), client.cursor);

    // A later authoritative baseline must still reconstruct the conversation.
    var fresh = try TestWatch.start(client, 1);
    defer fresh.peer.close();
    const user = try protocol.encodeEvent(a, .{ .user_committed = .{ .id = 1, .text = "first prompt" } });
    defer a.free(user);
    try fresh.baseline(1, user);
    try testing.expect(client.pending.items[0].history_display_reset and client.pending.items[0].history_reset);
}

test "fresh watch baseline resets owned history and ordered deltas resume at its cutoff" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;

    var watch = try TestWatch.start(client, 42);
    defer watch.peer.close();
    try testing.expect(client.need_history and client.pending.items.len == 0);

    const user = try protocol.encodeEvent(a, .{ .user_committed = .{ .id = 1, .text = "hello" } });
    defer a.free(user);
    const assistant = try protocol.encodeEvent(a, .{ .assistant_committed = &.{.{ .text = "hi" }} });
    defer a.free(assistant);
    const permission = try protocol.encodeEvent(a, .{ .permission = .{ .id = 9, .tool_name = "bash", .description = "run" } });
    defer a.free(permission);
    const history = try std.fmt.allocPrint(a, "{s},{s},{s}", .{ user, assistant, permission });
    defer a.free(history);
    try watch.baseline(42, history);
    try testing.expect(!client.need_history);
    try std.testing.expectEqual(@as(u64, 42), client.cursor);
    try std.testing.expectEqual(@as(usize, 3), client.pending.items.len);
    // A snapshot page is local replay metadata: the whole page is marked and
    // only its first item announces the reset.
    try std.testing.expect(client.pending.items[0].history_replay);
    try std.testing.expect(client.pending.items[0].history_reset);
    try std.testing.expect(client.pending.items[1].history_replay and !client.pending.items[1].history_reset);
    try std.testing.expect(client.pending.items[2].history_replay and !client.pending.items[2].history_reset);

    var first = client.pending.orderedRemove(0);
    defer first.deinit();
    try std.testing.expectEqual(@as(u64, 5), first.epoch);
    // Moving the owned item preserves its local history metadata.
    try std.testing.expect(first.history_replay and first.history_reset);
    try std.testing.expectEqualStrings("hello", first.event.user_committed.text);
    var second = client.pending.orderedRemove(0);
    defer second.deinit();
    try std.testing.expectEqualStrings("hi", second.event.assistant_committed[0].text);
    var third = client.pending.orderedRemove(0);
    defer third.deinit();
    try std.testing.expectEqualStrings("run", third.event.permission.description);
    try std.testing.expect(third.event.permission.interrupt == null);

    const page = try readyPage(a, 42, 43, &.{43}, "more");
    defer a.free(page);
    try watch.deliver(page);
    try testing.expectEqual(@as(u64, 43), client.pending.items[0].delivery_sequence);
    try expectNoFrame(&pair);
    try std.testing.expectEqual(@as(u64, 43), client.cursor);
    try std.testing.expectEqual(@as(usize, 1), client.pending.items.len);
    try std.testing.expectEqualStrings("more", client.pending.items[0].event.text);
    // A live delta is display-only: it must never enter input history.
    try std.testing.expect(!client.pending.items[0].history_replay);
    try std.testing.expect(!client.pending.items[0].history_reset);
}
test "a watch baseline preserves codec provenance and an empty replacement marks nothing" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;

    // Codec provenance (truncation, incomplete canonical list) travels beside
    // the local history markers instead of replacing them.
    const clipped = try protocol.encodeEventMeta(a, .{ .text = "partial" }, .{ .epoch = 5, .truncated = true, .canonical_complete = false });
    defer a.free(clipped);
    var watch = try TestWatch.start(client, 12);
    defer watch.peer.close();
    try watch.baseline(12, clipped);
    try std.testing.expectEqual(@as(usize, 1), client.pending.items.len);
    try std.testing.expect(client.pending.items[0].history_replay);
    try std.testing.expect(client.pending.items[0].history_reset);
    try std.testing.expect(client.pending.items[0].display_truncated);
    try std.testing.expect(!client.pending.items[0].canonical_complete);

    // An empty page replaces the queue and fabricates no content event; the UI
    // already resets on the epoch switch, so nothing needs a fake "reset" item.
    var replacement = try TestWatch.start(client, 13);
    defer replacement.peer.close();
    try replacement.baseline(13, "");
    try std.testing.expectEqual(@as(u64, 13), client.cursor);
    try std.testing.expectEqual(@as(usize, 0), client.pending.items.len);
}
test "a malformed watch baseline does not partially publish and a fresh watch can replay it" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;

    // A known resume point: a broken page must not move it forward.
    client.cursor = 7;
    const user = try protocol.encodeEvent(a, .{ .user_committed = .{ .id = 1, .text = "kept" } });
    defer a.free(user);
    // The valid entry decodes first, then a numeric entry is rejected by
    // `pushEvent`: the earlier decoded item is already sitting in the queue.
    var watch = try TestWatch.start(client, 11);
    defer watch.peer.close();
    const broken = try std.fmt.allocPrint(a, "{s},7", .{user});
    defer a.free(broken);
    try testing.expectError(error.ProtocolError, watch.baseline(11, broken));
    try testing.expect(client.need_history and !client.cache.valid);
    try std.testing.expectEqual(@as(usize, 0), client.pending.items.len);
    try std.testing.expectEqual(@as(u64, 7), client.cursor);

    // The same page, now whole, replays from scratch and marks its first item.
    var replacement = try TestWatch.start(client, 11);
    defer replacement.peer.close();
    try replacement.baseline(11, user);
    try std.testing.expectEqual(@as(u64, 11), client.cursor);
    try std.testing.expectEqual(@as(usize, 1), client.pending.items.len);
    try std.testing.expect(client.pending.items[0].history_replay);
    try std.testing.expect(client.pending.items[0].history_reset);
    try std.testing.expectEqualStrings("kept", client.pending.items[0].event.user_committed.text);
}
test "suggestion model save owns the reference and sends only the independent helper operation" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    var draft = "helper/nested/name".*;
    const owned = try remote_action.Owned.create(a, 1, 1, client.epoch, .{ .suggestion_model = .{ .model = &draft } });
    defer owned.deinit();
    @memset(&draft, 'x');
    const old = suggestion.View{ .generation = 1, .status = .ready, .text = .from("previous offer") };
    client.cache.suggestion = old;
    const first_stamp = client.suggestion_fence.load(.acquire);
    for ([_]remote_action.Action{ owned.action, .{ .suggestion_model = .off } }, 0..) |action, index| {
        const id = pair.nextId();
        try pair.reply(id, if (index == 0) "\"suggestion_floor\":2" else "\"suggestion_floor\":3");
        try pair.reply(id + 1, if (index == 0) "\"model\":\"primary\",\"suggestion_model\":\"helper/nested/name\"" else "\"model\":\"primary\",\"suggestion_model\":null");
        _ = try client.perform(client.epoch, action);
        var mutation = try readFrameJson(&pair, a);
        defer mutation.deinit();
        const body = mutation.value.object;
        try testing.expectEqualStrings("suggestion_model", body.get("op").?.string);
        try testing.expectEqual(@as(i64, 5), body.get("epoch").?.integer);
        try testing.expectEqual(index == 1, body.get("off").?.bool);
        if (index == 0) {
            try testing.expectEqualStrings("helper/nested/name", body.get("name").?.string);
            try testing.expectEqualStrings("helper/nested/name", client.state.suggestion_model.?);
        } else try testing.expect(body.get("name") == null and client.state.suggestion_model == null);
        try testing.expectEqualStrings("primary", client.state.model);
        try testing.expect(client.state.image_model == null);
        var refresh = try readFrameJson(&pair, a);
        defer refresh.deinit();
        try testing.expectEqualStrings("settings", refresh.value.object.get("op").?.string);
    }
    try testing.expect(client.suggestion_fence.load(.acquire) != first_stamp);
    try testing.expectEqualDeep(suggestion.View{ .generation = 3 }, client.cache.suggestion);
    const newer: suggestion.View = .{ .generation = 4, .status = .ready, .text = .from("new offer") };
    client.session = "0123456789abcdef0123456789abcdef".*;
    for ([_]suggestion.View{ old, .{ .generation = 2, .status = .channel_unavailable }, newer }) |hint| {
        var out = protocol.Out.init(a);
        defer out.deinit();
        try out.ok(1);
        try protocol.encodeSnapshot(&out, .{ .session = client.session.?, .owner = .foreground, .project = "/p", .epoch = client.epoch, .suggestion = hint });
        const bytes = try out.finish();
        defer a.free(bytes);
        var page = try parseObject(a, bytes);
        defer page.deinit();
        try client.adoptSnapshotMode(&page, true);
        try testing.expectEqualDeep(if (hint.generation > 3) newer else suggestion.View{ .generation = 3 }, client.cache.suggestion);
    }
    const stamp = client.suggestion_fence.load(.acquire);
    try pair.replyErrorNamed(pair.nextId(), "invalid_input", "UnknownSuggestionModel");
    try testing.expectError(error.UnknownSuggestionModel, client.perform(client.epoch, owned.action));
    try testing.expectEqual(stamp, client.suggestion_fence.load(.acquire));
    try testing.expectEqualDeep(newer, client.cache.suggestion);
    try testing.expect(client.state.suggestion_model == null);
}

test "proxy allowlist mutation carries the exact model id and publishes an owned list" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;

    // The mutation frame and the settings refresh the adapter sends right after
    // it are both queued before the call reads them.
    try pair.reply(1, "\"note\":0");
    try pair.reply(2, "\"proxy_configured\":true,\"proxy_models\":[\"opencode-go/deepseek-v3\",\"deepseek/deepseek-chat\"],\"proxy_models_truncated\":false");
    try Client.proxyFn(@ptrCast(client), "opencode-go/deepseek-v3", true);

    var mutation = try readFrameJson(&pair, a);
    defer mutation.deinit();
    const root = mutation.value.object;
    try std.testing.expectEqualStrings("proxy_model", root.get("op").?.string);
    try std.testing.expectEqual(@as(i64, 5), root.get("epoch").?.integer);
    try std.testing.expectEqualStrings("opencode-go/deepseek-v3", root.get("name").?.string);
    try std.testing.expectEqual(true, root.get("enabled").?.bool);

    var refresh = try readFrameJson(&pair, a);
    defer refresh.deinit();
    try std.testing.expectEqualStrings("settings", refresh.value.object.get("op").?.string);

    // The published projection owns exact copies of the bounded name list.
    try std.testing.expect(client.state.proxy_configured);
    try std.testing.expectEqual(@as(usize, 2), client.state.proxy_models.len);
    try std.testing.expectEqualStrings("opencode-go/deepseek-v3", client.state.proxy_models[0]);
    try std.testing.expectEqualStrings("deepseek/deepseek-chat", client.state.proxy_models[1]);
}
test "proxy mutations refuse unusable names before any wire traffic" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;

    try std.testing.expectError(error.InvalidInput, Client.proxyFn(@ptrCast(client), "", true));
    const too_long = try a.alloc(u8, protocol.max_name + 1);
    defer a.free(too_long);
    @memset(too_long, 'm');
    try std.testing.expectError(error.InvalidInput, Client.proxyFn(@ptrCast(client), too_long, true));
    try expectNoFrame(&pair);

    // Disabling an entry is still a real mutation with the same exact name.
    try pair.reply(1, "\"note\":0");
    try pair.reply(2, "\"proxy_configured\":false,\"proxy_models\":[]");
    try Client.proxyFn(@ptrCast(client), "opencode-go/deepseek-v3", false);
    var mutation = try readFrameJson(&pair, a);
    defer mutation.deinit();
    try std.testing.expectEqual(false, mutation.value.object.get("enabled").?.bool);
    try std.testing.expectEqualStrings("opencode-go/deepseek-v3", mutation.value.object.get("name").?.string);
    var refresh = try readFrameJson(&pair, a);
    defer refresh.deinit();
    try std.testing.expect(client.state.proxy_models.len == 0);
    try std.testing.expect(!client.state.proxy_configured);
}
test "proxy endpoint request carries the exact value and publishes an owned IPv6 pair" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;

    try pair.reply(1, "\"note\":0");
    try pair.reply(2, "\"proxy_configured\":true,\"proxy_address\":\"2001:db8::1\",\"proxy_port\":8080,\"proxy_models\":[\"p/m\"]");
    try Client.proxyAddressFn(@ptrCast(client), "[2001:db8::1]:8080");

    var mutation = try readFrameJson(&pair, a);
    defer mutation.deinit();
    const root = mutation.value.object;
    try std.testing.expectEqualStrings("proxy_address", root.get("op").?.string);
    try std.testing.expectEqual(@as(i64, 5), root.get("epoch").?.integer);
    try std.testing.expectEqualStrings("[2001:db8::1]:8080", root.get("value").?.string);
    try std.testing.expect(root.get("project") == null);

    var refresh = try readFrameJson(&pair, a);
    defer refresh.deinit();
    try std.testing.expectEqualStrings("settings", refresh.value.object.get("op").?.string);

    try std.testing.expectEqualStrings("2001:db8::1", client.state.proxy_address.?);
    try std.testing.expectEqual(@as(u16, 8080), client.state.proxy_port);
    // The published address is an arena-owned copy, not a window into the doc.
    try std.testing.expect(client.state.proxy_address.?.ptr != client.pubcfg.proxy_address.?.ptr);
    try std.testing.expectEqual(@as(usize, 1), client.state.proxy_models.len);

    // An empty value is a real clear request, not an omitted field.
    try pair.reply(3, "\"note\":0");
    try pair.reply(4, "\"proxy_configured\":false,\"proxy_address\":null,\"proxy_port\":0,\"proxy_models\":[]");
    try Client.proxyAddressFn(@ptrCast(client), "");
    var clear = try readFrameJson(&pair, a);
    defer clear.deinit();
    try std.testing.expectEqualStrings("", clear.value.object.get("value").?.string);
    var cleared = try readFrameJson(&pair, a);
    defer cleared.deinit();
    try std.testing.expect(client.state.proxy_address == null);
    try std.testing.expectEqual(@as(u16, 0), client.state.proxy_port);
}
test "proxy endpoint rejects unusable input before any wire traffic" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;

    for ([_][]const u8{
        "host",
        "2001:db8::1",
        "host:0",
        "host:70000",
        "[2001:db8::1]",
        "user@host:8080",
        "http://host:8080",
        "host:8080/path",
        "bad host:8080",
    }) |value| {
        try std.testing.expectError(error.InvalidInput, Client.proxyAddressFn(@ptrCast(client), value));
    }
    const too_long = try a.alloc(u8, core_config.max_proxy_endpoint_bytes + 1);
    defer a.free(too_long);
    @memset(too_long, 'a');
    try std.testing.expectError(error.InvalidInput, Client.proxyAddressFn(@ptrCast(client), too_long));
    try expectNoFrame(&pair);
}
test "settings keep legacy proxy snapshots readable and never invent endpoints" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;

    // An older owner omits both new fields entirely: configured + allowlist stay
    // readable, the endpoint stays absent and the list is not cleared.
    try pair.reply(1, "\"proxy_configured\":true,\"proxy_models\":[\"opencode-go/deepseek-v3\"]");
    client.refreshSettings();
    client.rebuild();
    try std.testing.expect(client.state.proxy_configured);
    try std.testing.expectEqual(@as(usize, 1), client.state.proxy_models.len);
    try std.testing.expect(client.state.proxy_address == null);
    try std.testing.expectEqual(@as(u16, 0), client.state.proxy_port);

    // A configured snapshot with a malformed pair is dropped as an endpoint but
    // still keeps the allowlist.
    try pair.reply(2, "\"proxy_configured\":true,\"proxy_address\":\"bad host\",\"proxy_port\":8080,\"proxy_models\":[\"opencode-go/deepseek-v3\"]");
    client.refreshSettings();
    client.rebuild();
    try std.testing.expect(client.state.proxy_address == null);
    try std.testing.expectEqual(@as(usize, 1), client.state.proxy_models.len);

    // A configured=false snapshot carrying a host is not trusted either.
    try pair.reply(3, "\"proxy_configured\":false,\"proxy_address\":\"10.0.0.9\",\"proxy_port\":3128,\"proxy_models\":[]");
    client.refreshSettings();
    client.rebuild();
    try std.testing.expect(client.state.proxy_address == null);
    try std.testing.expectEqual(@as(u16, 0), client.state.proxy_port);

    // A complete IPv4 pair is adopted exactly.
    try pair.reply(4, "\"proxy_configured\":true,\"proxy_address\":\"10.0.0.9\",\"proxy_port\":3128,\"proxy_models\":[]");
    client.refreshSettings();
    client.rebuild();
    try std.testing.expectEqualStrings("10.0.0.9", client.state.proxy_address.?);
    try std.testing.expectEqual(@as(u16, 3128), client.state.proxy_port);
}
test "watch rejects a foreign page or entry epoch and out-of-order sequence without publishing" {
    const a = testing.allocator;
    for ([_]struct { epoch: u64, event_epoch: u64, seq: u64, err: anyerror }{
        .{ .epoch = 99, .event_epoch = 5, .seq = 3, .err = error.StaleControl },
        .{ .epoch = 5, .event_epoch = 99, .seq = 3, .err = error.StaleControl },
        .{ .epoch = 5, .event_epoch = 5, .seq = 2, .err = error.ProtocolError },
    }) |case| {
        var pair = try pairOf(a);
        defer pair.deinit();
        const client = pair.client;
        var watch = try TestWatch.start(client, 1);
        defer watch.peer.close();
        try watch.baseline(1, "");
        const page = try std.fmt.allocPrint(a, "{{\"v\":{d},\"id\":1,\"ok\":true,\"stream\":\"events\",\"epoch\":{d},\"from\":1,\"through\":3,\"tasks\":{{\"revision\":0,\"rows\":[]}},\"background\":{{\"active_count\":0,\"latest\":null,\"rows\":[]}},\"events\":[{{\"t\":\"text\",\"v\":\"first\",\"seq\":2}},{{\"t\":\"text\",\"v\":\"second\",\"epoch\":{d},\"seq\":{d}}}]}}", .{ protocol.version, case.epoch, case.event_epoch, case.seq });
        defer a.free(page);
        try testing.expectError(case.err, watch.deliver(page));
        try testing.expectEqual(@as(usize, 0), client.pending.items.len);
        try testing.expectEqual(@as(u64, 1), client.cursor);
        try testing.expectEqual(@as(u64, 5), client.epoch);
    }
}
test "request builder owns implicit root and fails locally before socket writes" {
    const Helper = struct {
        fn build(a: std.mem.Allocator, client: *Client) !void {
            const saved = client.a;
            const saved_req = client.next_req;
            client.a = a;
            defer {
                client.a = saved;
                client.next_req = saved_req;
            }
            var request_ = try client.request(.submit);
            defer request_.deinit();
            try request_.put("epoch", @as(u64, 5));
            try request_.put("req", @as(u64, 99));
            try request_.put("kind", "prompt");
            try request_.put("text", "complete 中文 input");
            const bytes = try request_.out.finish();
            defer a.free(bytes);
            var parsed = try protocol.parseRequest(a, bytes);
            defer parsed.deinit();
            try testing.expectEqual(protocol.Op.submit, parsed.op);
            try testing.expectEqual(request_.id, parsed.id);
            try testing.expectEqual(@as(u64, 99), try parsed.u64Field("req"));
            try testing.expectEqualStrings("complete 中文 input", try parsed.stringField("text", null));
        }
    };
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    // Exercise the request builder's local failure paths without relying on
    // the exhaustive allocator harness, whose retained-byte accounting is
    // nondeterministic across std allocator reallocations.
    for (0..16) |fail_index| {
        var failing = testing.FailingAllocator.init(a, .{ .fail_index = fail_index });
        Helper.build(failing.allocator(), pair.client) catch |err| try testing.expect(err == error.OutOfMemory);
        // Building, including every failed allocation, must not transmit a prefix.
        try testing.expect((try pair.server.readStep()) == .pending);
    }
    try Helper.build(a, pair.client);
    try testing.expect((try pair.server.readStep()) == .pending);
    try testing.expectEqual(@as(usize, 0), pair.server.header_read);
    try testing.expect(pair.client.conn != null);
    try testing.expectEqual(@as(u64, 5), pair.client.epoch);
}
test "approve and withdraw carry their own payload ids" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;

    var approve = try client.request(.approve);
    defer approve.deinit();
    try approve.put("epoch", client.epoch);
    try approve.put("permission_id", @as(u64, 77));
    try approve.put("allow", true);
    const approve_bytes = try approve.out.finish();
    defer a.free(approve_bytes);
    var approve_doc = try std.json.parseFromSlice(std.json.Value, a, approve_bytes, .{});
    defer approve_doc.deinit();
    try std.testing.expectEqualStrings("approve", approve_doc.value.object.get("op").?.string);
    try std.testing.expectEqual(@as(i64, 77), approve_doc.value.object.get("permission_id").?.integer);
    try std.testing.expect(approve_doc.value.object.get("id").?.integer != 77);
    try std.testing.expectEqual(@as(i64, protocol.version), approve_doc.value.object.get("v").?.integer);

    var withdraw = try client.request(.withdraw);
    defer withdraw.deinit();
    try withdraw.put("epoch", client.epoch);
    try withdraw.put("queue_id", @as(u64, 12));
    const withdraw_bytes = try withdraw.out.finish();
    defer a.free(withdraw_bytes);
    var withdraw_doc = try std.json.parseFromSlice(std.json.Value, a, withdraw_bytes, .{});
    defer withdraw_doc.deinit();
    try std.testing.expectEqual(@as(i64, 12), withdraw_doc.value.object.get("queue_id").?.integer);
    try std.testing.expectEqual(@as(i64, protocol.version), withdraw_doc.value.object.get("v").?.integer);

    // A reply carrying its own text still round-trips through withdraw.
    try pair.reply(3, "\"text\":\"queued text\"");
    var resp = try client.readResponse(3, quick_timeout_ms);
    defer resp.deinit();
    try std.testing.expectEqualStrings("queued text", resp.text("text").?);
}
test "version and id are checked before ok/err, then the view is dropped" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;

    // A typed wire error is attributable, so the view survives it.
    try pair.replyError(1, "stale_control");
    try std.testing.expectError(error.StaleControl, client.readResponse(1, quick_timeout_ms));
    try std.testing.expect(client.conn != null);
    try pair.replyError(2, "busy");
    try std.testing.expectError(error.Busy, client.readResponse(2, quick_timeout_ms));
    try std.testing.expect(client.conn != null);

    // A wrong id cannot be attributed to this request, so `ok` is irrelevant:
    // the frame is rejected as protocol error and the view is dropped.
    const wait = unix.Wait{ .io = std.testing.io, .timeout_ms = 5_000 };
    try pair.server.writeFrame("{\"v\":20,\"id\":9,\"ok\":false,\"err\":\"busy\"}", wait);
    try std.testing.expectError(error.ProtocolError, client.readResponse(2, quick_timeout_ms));
    try std.testing.expect(client.conn == null);
    try std.testing.expectEqual(@as(u64, 0), client.epoch);
}
test "wrong protocol version is a protocol error even with ok true" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    const wait = unix.Wait{ .io = std.testing.io, .timeout_ms = 5_000 };
    const wrong = comptime std.fmt.comptimePrint("{{\"v\":{d},\"id\":1,\"ok\":true}}", .{protocol.version + 1});
    try pair.server.writeFrame(wrong, wait);
    try std.testing.expectError(error.ProtocolError, client.readResponse(1, quick_timeout_ms));
    try std.testing.expect(client.conn == null);
}
test "mutating ops send a real frame and adopt the accepted reply" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    const wait = unix.Wait{ .io = std.testing.io, .timeout_ms = 5_000 };

    // The sequential envelope id is allocated first; the receipt nonce is a
    // separate cryptographically random value, so only one id is consumed.
    const submit_id = client.next_req + 1;
    try pair.reply(submit_id, "\"accepted\":true,\"duplicate\":false,\"task\":11");
    try Client.submitFn(@ptrCast(client), client.epoch, .prompt, "hello");
    const frame = (try pair.server.readFrame(wait)) orelse return error.Transport;
    defer a.free(frame);
    var parsed = try protocol.parseRequest(a, frame);
    defer parsed.deinit();
    try std.testing.expectEqual(submit_id, parsed.id);
    const receipt_nonce = try parsed.u64Field("req");
    try std.testing.expect(receipt_nonce != 0);
    var doc = try std.json.parseFromSlice(std.json.Value, a, frame, .{});
    defer doc.deinit();
    const object = doc.value.object;
    try std.testing.expectEqual(@as(i64, protocol.version), object.get("v").?.integer);
    try std.testing.expectEqual(@as(i64, @intCast(submit_id)), object.get("id").?.integer);
    try std.testing.expectEqualStrings("submit", object.get("op").?.string);
    try std.testing.expectEqual(@as(i64, 5), object.get("epoch").?.integer);
    try std.testing.expectEqualStrings("prompt", object.get("kind").?.string);
    try std.testing.expectEqualStrings("hello", object.get("text").?.string);
    // Accepted: the receipt is confirmed, the task is mirrored and the owner
    // echo of this prompt is suppressed exactly once.
    try std.testing.expect(client.receipt == null);
    try std.testing.expect(client.cache.busy);
    try std.testing.expect(client.suppress != null);

    const cancel_id = client.next_req + 1;
    try pair.reply(cancel_id, "\"canceled\":true");
    try Client.cancelFn(@ptrCast(client), client.epoch);
    const cancel_frame = (try pair.server.readFrame(wait)) orelse return error.Transport;
    defer a.free(cancel_frame);
    var cancel_doc = try std.json.parseFromSlice(std.json.Value, a, cancel_frame, .{});
    defer cancel_doc.deinit();
    try std.testing.expectEqual(@as(i64, protocol.version), cancel_doc.value.object.get("v").?.integer);
    try std.testing.expectEqualStrings("cancel", cancel_doc.value.object.get("op").?.string);
    try std.testing.expectEqual(@as(i64, 5), cancel_doc.value.object.get("epoch").?.integer);
}
test "review submit carries its own wire kind and a legacy rejection is returned" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    try pair.replyError(client.next_req + 1, "protocol");
    try testing.expectError(error.ProtocolError, Client.submitFn(@ptrCast(client), client.epoch, .review, "expanded instruction"));
    const frame = (try pair.server.readFrame(.{ .io = testing.io, .timeout_ms = 5000 })) orelse return error.Transport;
    defer a.free(frame);
    var parsed = try protocol.parseRequest(a, frame);
    defer parsed.deinit();
    try testing.expectEqual(protocol.TaskKind.review, try parsed.stringEnum(protocol.TaskKind, "kind"));
    try testing.expectEqualStrings("expanded instruction", try parsed.stringField("text", null));
    const LegacyKind = enum { prompt, compact, command, retry };
    try testing.expectError(error.BadRequest, parsed.stringEnum(LegacyKind, "kind"));
}

test "submit receipts are random non-zero and bound to one unconfirmed session" {
    const a = testing.allocator;
    const session_a: ids.Id = "0123456789abcdef0123456789abcdef".*;
    const session_b: ids.Id = "fedcba9876543210fedcba9876543210".*;

    var first_pair = try pairOf(a);
    defer first_pair.deinit();
    const first_client = first_pair.client;
    first_client.session = session_a;

    // A fresh logical submission takes the normal submit route and gets a
    // random non-zero receipt.
    const first_id = first_client.next_req + 1;
    try first_pair.replyError(first_id, "busy");
    try std.testing.expectError(error.Busy, Client.submitFn(@ptrCast(first_client), first_client.epoch, .prompt, "hello"));
    const first = try readSubmitFrame(&first_pair, a);
    try std.testing.expectEqual(first_id, first.id);
    try std.testing.expect(first.req != 0);
    try std.testing.expect(first_client.receipt != null and first_client.receipt.?.req == first.req);

    // An explicit retry of the same session/kind/digest first asks the owner
    // about the old nonce. A rejected receipt lets the explicit action mint a
    // new nonce; it does not blindly reuse the old submit.
    try first_pair.reply(first_client.next_req + 1, "\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":0,\"status\":\"idle\",\"text\":\"\"}},\"receipt_known\":true,\"receipt_accepted\":false");
    try first_pair.reply(first_client.next_req + 2, "\"accepted\":true,\"duplicate\":false,\"task\":12");
    try Client.submitFn(@ptrCast(first_client), first_client.epoch, .prompt, "hello");
    const query_frame = (try first_pair.server.readFrame(.{ .io = std.testing.io, .timeout_ms = 5_000 })) orelse return error.Transport;
    defer a.free(query_frame);
    var query = try protocol.parseRequest(a, query_frame);
    defer query.deinit();
    try std.testing.expectEqual(protocol.Op.snapshot, query.op);
    try std.testing.expectEqual(first.req, try query.u64Field("receipt"));
    const retried = try readSubmitFrame(&first_pair, a);
    try std.testing.expect(first_client.poll_error != null and first_client.poll_error.? == error.ProtocolError);
    try std.testing.expect(retried.req != 0 and retried.req != first.req);
    try std.testing.expect(first_client.receipt == null);

    // A different digest is a new logical submission and mints a new nonce
    // without querying the abandoned pending receipt.
    const changed_id = first_client.next_req + 1;
    try first_pair.replyError(changed_id, "busy");
    try std.testing.expectError(error.Busy, Client.submitFn(@ptrCast(first_client), first_client.epoch, .prompt, "hello again"));
    const changed = try readSubmitFrame(&first_pair, a);
    try std.testing.expect(changed.req != 0 and changed.req != first.req);
    try std.testing.expectEqual(session_a, first_client.receipt.?.session.?);

    // The same kind and digest in another session is not the same submission;
    // the old pending receipt is dropped, never replayed.
    first_client.session = session_b;
    const other_session_id = first_client.next_req + 1;
    try first_pair.replyError(other_session_id, "busy");
    try std.testing.expectError(error.Busy, Client.submitFn(@ptrCast(first_client), first_client.epoch, .prompt, "hello again"));
    const other_session = try readSubmitFrame(&first_pair, a);
    try std.testing.expect(other_session.req != 0 and other_session.req != changed.req);
    try std.testing.expectEqual(session_b, first_client.receipt.?.session.?);

    // A different frontend has its own envelope sequence and must not reuse the
    // receipt of another frontend for the same prompt.
    var second_pair = try pairOf(a);
    defer second_pair.deinit();
    const second_client = second_pair.client;
    second_client.session = session_a;
    const second_id = second_client.next_req + 1;
    try second_pair.replyError(second_id, "busy");
    try std.testing.expectError(error.Busy, Client.submitFn(@ptrCast(second_client), second_client.epoch, .prompt, "hello again"));
    const second = try readSubmitFrame(&second_pair, a);
    try std.testing.expectEqual(second_id, second.id);
    try std.testing.expect(second.req != 0 and second.req != changed.req);
    try std.testing.expectEqual(session_a, second_client.receipt.?.session.?);
}
test "receipt snapshot error preserves accepted receipt and recovers cache" {
    const a = testing.allocator;
    const session_id: ids.Id = "0123456789abcdef0123456789abcdef".*;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    client.session = session_id;

    try pair.reply(1, "\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":0,\"status\":\"idle\",\"text\":\"\"},\"tasks\":{\"revision\":0,\"rows\":[]},\"background\":{\"active_count\":0,\"latest\":null,\"rows\":[]},\"busy\":false,\"task\":7,\"epoch\":5,\"attached\":true,\"memory\":{\"enabled\":false,\"revision\":0,\"active\":null,\"queued_count\":0,\"last_terminal\":null}}");
    client.refreshSnapshot();
    const initial_frame = try readFrameJson(&pair, a);
    defer initial_frame.deinit();
    const old_cache = client.cache;

    try pair.replyError(2, "busy");
    try testing.expectError(error.Busy, Client.submitFn(@ptrCast(client), client.epoch, .prompt, "hello"));
    const submit = try readSubmitFrame(&pair, a);
    try testing.expect(submit.req != 0);

    try pair.reply(3, "\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":0,\"status\":\"idle\",\"text\":\"\"},\"busy\":true,\"task\":999,\"memory\":null},\"receipt_known\":true,\"receipt_accepted\":true,\"receipt_task\":42");
    try Client.submitFn(@ptrCast(client), client.epoch, .prompt, "hello");
    const query = try readFrameJson(&pair, a);
    defer query.deinit();
    try testing.expectEqualStrings("snapshot", query.value.object.get("op").?.string);
    try testing.expectEqual(submit.req, valueU64(query.value.object.get("receipt").?).?);
    try expectNoFrame(&pair);
    try testing.expect(client.receipt == null);
    try testing.expect(client.suppress != null);
    try testing.expect(client.poll_error != null and client.poll_error.? == error.ProtocolError);
    // Confirmation intentionally updates task/busy; the invalid projection
    // must not publish any of its other data.
    var confirmed = old_cache;
    confirmed.busy = true;
    confirmed.task = 42;
    confirmed.kind = .prompt;
    try testing.expect(std.meta.eql(confirmed, client.cache));

    try pair.reply(4, "\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":0,\"status\":\"idle\",\"text\":\"\"},\"tasks\":{\"revision\":0,\"rows\":[]},\"background\":{\"active_count\":0,\"latest\":null,\"rows\":[]},\"busy\":false,\"task\":55,\"epoch\":5,\"attached\":true,\"memory\":{\"enabled\":false,\"revision\":0,\"active\":null,\"queued_count\":0,\"last_terminal\":null}}");
    client.refreshSnapshot();
    const refresh = try readFrameJson(&pair, a);
    defer refresh.deinit();
    try testing.expectEqualStrings("snapshot", refresh.value.object.get("op").?.string);
    try testing.expectEqual(@as(u64, 55), client.cache.task);
    try testing.expect(!client.cache.busy);
}
test "accepted pending receipt is confirmed by query instead of resubmitted" {
    const a = testing.allocator;
    const session_id: ids.Id = "0123456789abcdef0123456789abcdef".*;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    client.session = session_id;
    client.receipt = .{ .req = 424242, .kind = .prompt, .digest = submissionDigest(.prompt, "hello"), .session = session_id };

    try pair.reply(1, "\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":0,\"status\":\"idle\",\"text\":\"\"},\"tasks\":{\"revision\":0,\"rows\":[]},\"background\":{\"active_count\":0,\"latest\":null,\"rows\":[]}},\"receipt_known\":true,\"receipt_accepted\":true,\"receipt_task\":42");
    try Client.submitFn(@ptrCast(client), client.epoch, .prompt, "hello");

    const query = try readFrameJson(&pair, a);
    defer query.deinit();
    try std.testing.expectEqualStrings("snapshot", query.value.object.get("op").?.string);
    try std.testing.expectEqual(@as(i64, 424242), query.value.object.get("receipt").?.integer);
    // No submit follows: the original task is confirmed exactly once.
    try expectNoFrame(&pair);
    try std.testing.expect(client.receipt == null);
    try std.testing.expectEqual(@as(u64, 42), client.cache.task);
    try std.testing.expect(client.suppress != null);
}
test "unknown or evicted pending receipt refuses to resubmit" {
    const a = testing.allocator;
    const session_id: ids.Id = "0123456789abcdef0123456789abcdef".*;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    client.session = session_id;
    client.receipt = .{ .req = 777777, .kind = .prompt, .digest = submissionDigest(.prompt, "hello"), .session = session_id };

    try pair.reply(1, "\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":0,\"status\":\"idle\",\"text\":\"\"}},\"receipt_known\":false");
    try std.testing.expectError(error.Unavailable, Client.submitFn(@ptrCast(client), client.epoch, .prompt, "hello"));
    const query = try readFrameJson(&pair, a);
    defer query.deinit();
    try std.testing.expectEqualStrings("snapshot", query.value.object.get("op").?.string);
    try std.testing.expectEqual(@as(i64, 777777), query.value.object.get("receipt").?.integer);
    try expectNoFrame(&pair);
    try std.testing.expect(client.receipt != null and client.receipt.?.req == 777777);
    try std.testing.expect(client.poll_error != null and client.poll_error.? == error.ProtocolError);
    try std.testing.expect(std.mem.indexOf(u8, client.pubcfg.notice.?.text, "did not resend") != null);

    // A failed query is equally uncertain: keep the pending receipt.
    try pair.replyError(2, "busy");
    try std.testing.expectError(error.Unavailable, Client.submitFn(@ptrCast(client), client.epoch, .prompt, "hello"));
    const failed = try readFrameJson(&pair, a);
    defer failed.deinit();
    try std.testing.expectEqualStrings("snapshot", failed.value.object.get("op").?.string);
    try expectNoFrame(&pair);
    try std.testing.expect(client.receipt != null);
}
test "lost view cannot create a new session to resend a pending receipt" {
    const a = testing.allocator;
    const session_id: ids.Id = "0123456789abcdef0123456789abcdef".*;
    var pair = try connectClientWithControl(a);
    defer pair.deinit();
    const client = pair.client;
    client.session = session_id;
    client.epoch = 5;
    client.receipt = .{ .req = 888888, .kind = .prompt, .digest = submissionDigest(.prompt, "hello"), .session = session_id };

    try std.testing.expectError(error.Unavailable, Client.submitFn(@ptrCast(client), client.epoch, .prompt, "hello"));
    // No create and no query: attaching the original session is required first.
    try expectNoFrame(&pair);
    try std.testing.expect(client.conn == null and client.session != null);
    try std.testing.expect(client.receipt != null and client.receipt.?.req == 888888);
    try std.testing.expect(std.mem.indexOf(u8, client.pubcfg.notice.?.text, "Check the original session") != null);
}
test "codec flags merge conservatively and a wire epoch is verified" {
    const a = testing.allocator;
    const body = [_]u8{'a'};
    const blocks = [_]p.Block{.{ .text = &body }};
    var item = try session_client.ownEvent(a, 4, .{ .assistant_committed = &blocks });
    defer item.deinit();
    try std.testing.expect(item.canonical_complete);
    try std.testing.expect(!item.display_truncated);

    const doc = try std.json.parseFromSlice(std.json.Value, a, "{}", .{});
    var decoded: protocol.DecodedEvent = .{
        .epoch = 0,
        .event = .{ .text = "" },
        .display_truncated = true,
        .canonical_complete = false,
        .doc = doc,
    };
    defer decoded.deinit();
    mergeFlags(&item, &decoded);
    // A block list cut by the codec's 256-block bound is never a final answer.
    try std.testing.expect(!item.canonical_complete);
    try std.testing.expect(item.display_truncated);
    // No wire claim keeps this view's epoch; a foreign epoch drops the event.
    try std.testing.expectEqual(@as(?u64, 4), itemEpoch(4, &decoded));
    decoded.epoch = 9;
    try std.testing.expectEqual(@as(?u64, null), itemEpoch(4, &decoded));
    decoded.epoch = 4;
    try std.testing.expectEqual(@as(?u64, 4), itemEpoch(4, &decoded));
}
test "wire error codes keep the classification describe already knows" {
    try std.testing.expectEqual(error.StaleControl, wireError(.stale_control));
    try std.testing.expectEqual(error.Busy, wireError(.busy));
    try std.testing.expectEqual(error.QueueFull, wireError(.queue_full));
    try std.testing.expectEqual(error.QueueEmpty, wireError(.queue_empty));
    try std.testing.expectEqual(error.PermissionExpired, wireError(.permission_expired));
    try std.testing.expectEqual(error.SessionNotFound, wireError(.not_found));
    try std.testing.expectEqual(error.InputTooLarge, wireError(.input_too_large));
    try std.testing.expectEqual(error.ProtocolError, wireError(.bad_request));
    try std.testing.expectEqualStrings("StaleControl", session_client.describe(error.StaleControl));
}
test "refresh wire codes survive a real failing frame without collapsing" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    const wait = unix.Wait{ .io = std.testing.io, .timeout_ms = 5_000 };

    const cases = [_]struct { code: protocol.ErrorCode, expected: anyerror }{
        .{ .code = .no_official_provider, .expected = error.NoOfficialProvider },
        .{ .code = .metadata_refresh_busy, .expected = error.MetadataRefreshBusy },
    };
    for (cases, 1..) |case, id| {
        var out = protocol.Out.init(a);
        defer out.deinit();
        try out.fail(id, case.code);
        const bytes = try out.finish();
        defer a.free(bytes);
        try pair.server.writeFrame(bytes, wait);

        // Full path: strict frame parse -> codeFromName -> wireError.
        try std.testing.expectError(case.expected, client.readResponse(id, quick_timeout_ms));
        try std.testing.expect(case.expected != error.Transport);
        try std.testing.expect(case.expected != error.RemoteFailure);
        try std.testing.expectEqual(case.expected, wireError(protocol.codeFromName(case.code.name())));
    }

    // An unknown name still degrades to the generic remote failure only.
    try std.testing.expectEqual(error.RemoteFailure, wireError(protocol.codeFromName("not_a_wire_code")));
}
test "cycle effort preserves closed capability errors through RPC" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const cases = [_]struct { expected: anyerror, name: []const u8 }{
        .{ .expected = error.ThinkingCapabilitiesLoading, .name = "thinking_capabilities_loading" },
        .{ .expected = error.ThinkingCapabilitiesUnknown, .name = "thinking_capabilities_unknown" },
    };
    for (cases) |case| {
        const code = protocol.errorCode(case.expected);
        try testing.expectEqualStrings(case.name, code.name());
        try testing.expectEqual(code, protocol.codeFromName(case.name));
        try testing.expectEqual(case.expected, wireError(protocol.codeFromName(code.name())));
        try pair.replyError(pair.nextId(), code.name());
        try testing.expectError(case.expected, Client.cycleEffortFn(@ptrCast(pair.client)));
        const request = try readFrameJson(&pair, a);
        defer request.deinit();
        try testing.expectEqualStrings("cycle_effort", request.value.object.get("op").?.string);
        try testing.expectEqual(@as(i64, 5), request.value.object.get("epoch").?.integer);
    }
    try testing.expectEqual(protocol.ErrorCode.internal, protocol.codeFromName("not_a_wire_code"));
    try testing.expectEqual(error.RemoteFailure, wireError(protocol.codeFromName("not_a_wire_code")));
    try testing.expectEqual(protocol.ErrorCode.internal, protocol.errorCode(error.Unexpected));
}
test "deep valid frames use dynamic validation and malformed grammar is rejected" {
    const a = testing.allocator;
    const json = @import("../app/json_bound.zig");
    try json.validate(a, "{\"v\":1,\"id\":1,\"ok\":true}");
    try json.validate(a, "{\"a\":\"}}}}[[[[\"}");
    var deep: [167]u8 = undefined;
    @memcpy(deep[0..5], "{\"a\":");
    @memset(deep[5..85], '[');
    deep[85] = '0';
    @memset(deep[86..166], ']');
    deep[166] = '}';
    var parsed = try parseObject(a, &deep);
    defer parsed.deinit();
    try std.testing.expectError(error.ProtocolError, parseObject(a, deep[5..85]));
    try std.testing.expectError(error.ProtocolError, parseObject(a, "not json"));
    try std.testing.expectError(error.ProtocolError, parseObject(a, "[1,2,3]"));
}
test "effort levels and configured masks decode from either shape" {
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, "[\"off\",\"low\",\"high\"]", .{});
    defer parsed.deinit();
    const set = parseEfforts(parsed.value);
    try std.testing.expect(set.contains(.low));
    try std.testing.expect(set.contains(.high));
    try std.testing.expect(!set.contains(.max));
    try std.testing.expectEqual(@as(u8, 0xff), parseConfigured(.{ .bool = true }));
    try std.testing.expectEqual(@as(u8, 0), parseConfigured(.{ .integer = 0 }));
}
test "launcher readiness comes from the control transport, attachment from a worker epoch" {
    const a = testing.allocator;
    var worker = try pairOf(a);
    defer worker.deinit();
    Client.rebuild(worker.client);
    try std.testing.expect(Client.snapshotFn(@ptrCast(worker.client)).available);
    try std.testing.expect(Client.snapshotFn(@ptrCast(worker.client)).attached);

    var launcher = try connectClientWithControl(a);
    defer launcher.deinit();
    Client.rebuild(launcher.client);
    // A daemon launcher may serve its first explicit submit without owning a
    // session yet; that is not the same thing as being attached to one.
    try std.testing.expect(Client.snapshotFn(@ptrCast(launcher.client)).available);
    try std.testing.expect(!Client.snapshotFn(@ptrCast(launcher.client)).attached);
    try std.testing.expectEqual(@as(u64, 0), Client.snapshotFn(@ptrCast(launcher.client)).control_epoch);

    Client.closeControl(launcher.client);
    Client.rebuild(launcher.client);
    try std.testing.expect(!Client.snapshotFn(@ptrCast(launcher.client)).available);
    const projection = try launcher.client.exportProjection();
    defer projection.deinit();
    try std.testing.expect(!projection.state.available);
}
test "a foreground launcher may start its own worker without a connection" {
    const a = testing.allocator;
    // A takeover leaves no worker transport and no daemon control behind.
    var pair = try pairOf(a);
    defer pair.deinit();
    Client.loseView(pair.client);
    try std.testing.expect(pair.client.conn == null and pair.client.control == null);
    try std.testing.expect(pair.client.mode == .foreground);
    try std.testing.expect(Client.snapshotFn(@ptrCast(pair.client)).available);
    try std.testing.expect(!Client.snapshotFn(@ptrCast(pair.client)).attached);
    try std.testing.expectEqual(@as(u64, 0), Client.snapshotFn(@ptrCast(pair.client)).control_epoch);

    // A daemon launcher has no worker of its own: the control socket is the capability.
    var connect = try connectClientWithControl(a);
    defer connect.deinit();
    Client.closeControl(connect.client);
    Client.rebuild(connect.client);
    try std.testing.expect(!Client.snapshotFn(@ptrCast(connect.client)).available);
    try std.testing.expect(connect.client.conn == null and connect.client.control == null);
}
test "a launcher submission asks for a session instead of refusing the draft" {
    const a = testing.allocator;
    var pair = try connectClientWithControl(a);
    defer pair.deinit();
    const client = pair.client;

    // Epoch 0 with no connection is the launcher: the create request is really
    // sent. A reply without the session identity stops as a protocol error, so
    // the draft was not refused up front as a lost controller.
    try pair.reply(1, "\"endpoint\":\"/nonexistent/thin/worker.sock\"");
    try std.testing.expectError(error.ProtocolError, Client.submitFn(@ptrCast(client), 0, .prompt, "hello"));
    const create = try readFrameJson(&pair, a);
    defer create.deinit();
    try std.testing.expectEqualStrings("create", create.value.object.get("op").?.string);
    try std.testing.expectEqualStrings(client.launcher, create.value.object.get("project").?.string);
    try std.testing.expect(client.conn == null and client.epoch == 0);
    try std.testing.expect(client.receipt == null);
}
test "a live view without control refuses submissions without sending anything" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    try std.testing.expectError(error.StaleControl, Client.submitFn(@ptrCast(pair.client), 0, .prompt, "hello"));
    try expectNoFrame(&pair);
    try std.testing.expect(pair.client.receipt == null);
}
test "watch EOF checks the recovery snapshot and a replaced epoch drops only the view" {
    const a = testing.allocator;
    const session_id: ids.Id = "0123456789abcdef0123456789abcdef".*;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    client.session = session_id;
    client.receipt = .{ .req = 121, .kind = .prompt, .digest = submissionDigest(.prompt, "unconfirmed"), .session = session_id };
    var watch = try TestWatch.start(client, 7);
    defer watch.peer.close();
    try watch.baseline(7, "");
    try pair.reply(1, "\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":0,\"status\":\"idle\",\"text\":\"\"},\"tasks\":{\"revision\":0,\"rows\":[]},\"background\":{\"active_count\":0,\"latest\":null,\"rows\":[]},\"session\":\"0123456789abcdef0123456789abcdef\",\"epoch\":99,\"attached\":true,\"busy\":true,\"memory\":{\"enabled\":false,\"revision\":0,\"active\":null,\"queued_count\":0,\"last_terminal\":null}}");
    watch.peer.close();
    const start = std.Io.Clock.awake.now(testing.io);
    while (client.conn != null) {
        try testing.expect((try client.nextDisplay()) == null);
        if (start.untilNow(testing.io, .awake).toMilliseconds() >= 2_000) return error.Timeout;
        if (client.conn != null) try std.Io.sleep(testing.io, .fromMilliseconds(1), .awake);
    }
    try testing.expect(client.stream == null);
    try testing.expectEqual(@as(u64, 121), client.receipt.?.req);
    try testing.expect((try client.nextDisplay()) == null);
    // Only this view is released: no shutdown, no cancel, no epoch-0 connection
    // that would make every later input stale forever.
    try std.testing.expect(client.conn == null);
    try std.testing.expectEqual(@as(u64, 0), client.epoch);
    try std.testing.expect(client.session == null);
    try std.testing.expect(!Client.snapshotFn(@ptrCast(client)).attached);
    try std.testing.expect(!Client.snapshotFn(@ptrCast(client)).busy);
    // A foreground console keeps the capability to start its own worker, so the
    // next explicit input is not refused as a lost view.
    try std.testing.expect(Client.snapshotFn(@ptrCast(client)).available);
    // Only the snapshot request was written, then this view's socket closed:
    // no shutdown, detach or cancel ever reached the owner.
    const probe_frame = try readFrameJson(&pair, a);
    defer probe_frame.deinit();
    try std.testing.expectEqualStrings("snapshot", probe_frame.value.object.get("op").?.string);
    if (try pair.server.readFrame(.{ .io = std.testing.io, .timeout_ms = 100 })) |extra| {
        defer a.free(extra);
        return error.TestUnexpectedResult;
    }
}
test "a real takeover (owner reports epoch 0) returns to the launcher without touching owned work" {
    const a = testing.allocator;
    const session_id: ids.Id = "0123456789abcdef0123456789abcdef".*;
    const owned_id: ids.Id = "fedcbafedcbafedcbafedcbafedcbafe".*;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    client.session = session_id;
    // This launcher also owns a worker of its own; losing the console of the
    // attached session must not stop, close or unpublish that owned worker.
    try client.published.append(a, .{
        .id = owned_id,
        .project = try a.dupe(u8, client.launcher),
        .endpoint = try a.dupe(u8, "/nonexistent/thin/owned.sock"),
    });

    // The service never hands another console's epoch to the loser: a revoked
    // controller sees `epoch: 0` (still busy, still running).
    try pair.reply(1, "\"snapshot\":{\"metadata_refresh\":null,\"suggestion\":{\"generation\":0,\"status\":\"idle\",\"text\":\"\"},\"tasks\":{\"revision\":0,\"rows\":[]},\"background\":{\"active_count\":0,\"latest\":null,\"rows\":[]},\"session\":\"0123456789abcdef0123456789abcdef\",\"epoch\":0,\"attached\":false,\"busy\":true,\"memory\":{\"enabled\":false,\"revision\":0,\"active\":null,\"queued_count\":0,\"last_terminal\":null}}");
    client.refreshSnapshot();

    const published = Client.snapshotFn(@ptrCast(client));
    try std.testing.expect(client.conn == null);
    try std.testing.expectEqual(@as(u64, 0), client.epoch);
    try std.testing.expect(client.session == null);
    try std.testing.expect(published.session_id == null);
    try std.testing.expectEqual(@as(u64, 0), published.control_epoch);
    try std.testing.expect(!published.attached);
    try std.testing.expect(!published.busy);
    // Back at the launcher: the next input creates a new session there.
    const projection = try client.exportProjection();
    defer projection.deinit();
    try std.testing.expect(projection.state.session_id == null);
    // Owned work survives: the locator is kept and the launcher still owns it.
    try std.testing.expect(Client.ownsAnyWorker(client));
    try std.testing.expectEqual(owned_id, client.published.items[0].id);
    try std.testing.expectEqualStrings(client.launcher, client.published.items[0].project);
    try std.testing.expectEqual(@as(usize, 1), client.published.items.len);
    try std.testing.expectEqualStrings("/nonexistent/thin/owned.sock", client.published.items[0].endpoint);

    // Exactly the snapshot probe reached the owner, then this view's socket
    // closed: no shutdown, close, detach or cancel frame follows.
    const probe_frame = try readFrameJson(&pair, a);
    defer probe_frame.deinit();
    try std.testing.expectEqualStrings("snapshot", probe_frame.value.object.get("op").?.string);
    if (try pair.server.readFrame(.{ .io = std.testing.io, .timeout_ms = 100 })) |extra| {
        defer a.free(extra);
        return error.TestUnexpectedResult;
    }
}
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
    try testing.expectEqual(@as(usize, 2), rows.len);
    var live_count: usize = 0;
    var saved_count: usize = 0;
    for (rows) |row| {
        if (std.mem.eql(u8, &row.id, &live)) {
            live_count += 1;
            try testing.expectEqualStrings(fixture.home, row.project.?);
        } else {
            saved_count += 1;
            try testing.expectEqual(saved, row.id);
            try testing.expectEqualStrings(fixture.project, row.project.?);
            try testing.expectEqualStrings("Saved elsewhere", row.title.text());
        }
    }
    try testing.expectEqual(@as(usize, 1), live_count);
    try testing.expectEqual(@as(usize, 1), saved_count);
    const wait: unix.Wait = .{ .io = io, .timeout_ms = 250 };
    for (0..2) |_| {
        var peer = try listener.accept(wait);
        defer peer.close();
        const message = try peer.readFrame(wait);
        defer if (message) |bytes| a.free(bytes);
        try testing.expect(message == null);
    }
    try testing.expectError(error.SessionNotFound, client.manageResume(a, .{ .id = foreground, .project = fixture.project }));
    try testing.expect(client.conn == null and client.control == null and client.workers == null);
}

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
test "resume refuses a missing project, wrong project, or daemon target in foreground mode" {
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

test "launcher setup rejection reports settings without detaching display" {
    var pair = try connectClientWithControl(testing.allocator);
    defer pair.deinit();
    try pair.replyErrorNamed(pair.nextId(), "internal", "ConfigurationUnavailable");
    pair.client.refreshSettings();
    try testing.expect(pair.client.control != null and pair.client.poll_error == null);
    try testing.expectEqualStrings(session_client.describe(error.ConfigurationUnavailable), pair.client.pubcfg.notice.?.text);
}

test "control RPC failures refine only exact known category and detail pairs" {
    var pair = try pairOf(std.testing.allocator);
    defer pair.deinit();
    for ([_]struct { code: []const u8, name: []const u8, cause: anyerror }{
        .{ .code = "internal", .name = "DefaultModelUnavailable", .cause = error.DefaultModelUnavailable },
        .{ .code = "internal", .name = "UnknownModelContext", .cause = error.UnknownModelContext },
        .{ .code = "internal", .name = "ProviderNameConflict", .cause = error.ProviderNameConflict },
        .{ .code = "internal", .name = "ReadFailed", .cause = error.ReadFailed },
        .{ .code = "internal", .name = "WriteFailed", .cause = error.WriteFailed },
        .{ .code = "not_found", .name = "FileNotFound", .cause = error.FileNotFound },
        .{ .code = "internal", .name = "FileNotFound", .cause = error.RemoteFailure },
        .{ .code = "busy", .name = "AuthStoreBusy", .cause = error.AuthStoreBusy },
        .{ .code = "internal", .name = "SyntheticPrivateDetail", .cause = error.RemoteFailure },
        .{ .code = "future_category", .name = "DefaultModelUnavailable", .cause = error.RemoteFailure },
        .{ .code = "transport", .name = "DefaultModelUnavailable", .cause = error.Transport },
        .{ .code = "transport", .name = "UnknownSuggestionModel", .cause = error.Transport },
        .{ .code = "protocol", .name = "ConfigurationUnavailable", .cause = error.ProtocolError },
    }) |case| {
        try pair.replyErrorNamed(pair.nextId(), case.code, case.name);
        try testing.expectError(case.cause, pair.client.perform(pair.client.epoch, .{ .model = "owned/example" }));
    }
}

test "current foreground session can wait for a busy worker within the picker deadline" {
    try std.testing.expectEqual(@as(u32, 80), Client.activityWaitMs(true, 1000));
    try std.testing.expectEqual(@as(u32, 12), Client.activityWaitMs(false, 1000));
    for ([_]bool{ true, false }) |current| {
        try std.testing.expectEqual(@as(u32, 0), Client.activityWaitMs(current, 2));
        for (0..1001) |room| {
            const ms = Client.activityWaitMs(current, @intCast(room));
            try std.testing.expect(3 * ms <= room);
        }
    }
}
