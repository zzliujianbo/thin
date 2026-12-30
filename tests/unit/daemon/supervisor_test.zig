test "cold resume create rolls back only this owner on reply OOM or publication failure" {
    const Tx = struct {
        record: registry.Record,
        started: bool = false,
        closed: bool = false,

        fn create(self: *@This(), params: spawn.Params) !registry.Record {
            try std.testing.expectEqual(self.record.id, params.@"resume".?);
            self.started = true;
            return self.record;
        }

        fn close(self: *@This(), id: ids.Id, project: []const u8, endpoint: []const u8) !void {
            try std.testing.expect(self.started and !self.closed);
            try std.testing.expectEqual(self.record.id, id);
            try std.testing.expectEqualStrings(self.record.project, project);
            try std.testing.expectEqualStrings(self.record.endpoint, endpoint);
            self.closed = true;
        }

        fn exercise(a: std.mem.Allocator, reject_registration: bool) !void {
            const backing = std.testing.allocator;
            const rig = try TestRig.create(backing, std.testing.io);
            defer rig.deinit(backing);
            const s = &rig.supervisor;
            s.allocator = a;
            const id: ids.Id = "abcdefabcdefabcdefabcdefabcdefab".*;
            const old = try publishTestRecord(backing, &rig.reg, id, rig.project, "aa");
            defer backing.free(old);
            const endpoint = try std.fmt.allocPrint(backing, "{s}/workers/bb.sock", .{rig.reg.runtime.path});
            defer backing.free(endpoint);
            var owner = @This(){ .record = .{ .id = id, .project = rig.project, .owner = .daemon, .owner_instance = "bb", .endpoint = endpoint, .pid = if (reject_registration) 0 else 4242, .state = "running", .generation = 1 } };
            const reply = s.createTracked(&owner, 17, .{ .project = rig.project, .owner = .daemon, .@"resume" = id }) catch |err| {
                try std.testing.expectEqual(owner.started, owner.closed);
                try std.testing.expect(s.first_project == null and s.last_dispatch == 0 and s.created.items.len == 0);
                const saved = (try rig.reg.resolve(backing, id, rig.project)).?;
                defer registry.freeRecord(backing, &saved);
                try std.testing.expectEqualStrings(old, saved.endpoint);
                if (!reject_registration) return err;
                try std.testing.expect(owner.closed);
                return std.testing.expectEqual(error.InvalidInput, err);
            };
            defer a.free(reply);
            try std.testing.expect(!reject_registration and owner.started and !owner.closed);
            try std.testing.expectEqualStrings(endpoint, s.created.items[0].endpoint);
            const doc = try std.json.parseFromSlice(std.json.Value, backing, reply, .{});
            defer doc.deinit();
            try std.testing.expectEqualStrings(endpoint, doc.value.object.get("endpoint").?.string);
            try std.testing.expectEqualStrings(&id, doc.value.object.get("session").?.string);
            try std.testing.expectEqual(@as(i64, 17), doc.value.object.get("id").?.integer);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Tx.exercise, .{false});
    try Tx.exercise(std.testing.allocator, true);
}

test "supervisor keeps one private setup host per socket without registering a session" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buf);
    const base = path_buf[0..n];
    try tmp.dir.createDir(io, "home", .default_dir);
    try tmp.dir.createDir(io, "runtime", .fromMode(0o700));
    try tmp.dir.createDir(io, "project", .default_dir);
    try tmp.dir.createDir(io, "elsewhere", .default_dir);

    const home = try std.fmt.allocPrint(a, "{s}/home", .{base});
    defer a.free(home);
    const runtime = try std.fmt.allocPrint(a, "{s}/runtime", .{base});
    defer a.free(runtime);
    const project = try std.fmt.allocPrint(a, "{s}/project", .{base});
    defer a.free(project);
    const elsewhere = try std.fmt.allocPrint(a, "{s}/elsewhere", .{base});
    defer a.free(elsewhere);

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("XDG_RUNTIME_DIR", runtime);

    var reg = try registry.Registry.init(a, io, &env);
    defer reg.deinit();
    var workers = try spawn.Workers.init(a, io, &env);
    defer workers.deinit();

    var lock = try unix.Lock.acquire(a, reg.runtimeDirectory(), daemon_lock);
    defer lock.release();
    var listener = try unix.Listener.bind(a, reg.runtimeDirectory(), daemon_socket, .{ .lock = &lock });
    defer listener.deinit();

    var supervisor = Supervisor{
        .allocator = a,
        .io = io,
        .environ = &env,
        .registry = &reg,
        .workers = &workers,
        .listener = &listener,
        .auto_refresh_models = false,
    };
    defer supervisor.deinit();

    const me: u32 = @intCast(c.geteuid());
    var client = try unix.connect(a, listener.socketPath(), me, testWait());
    defer client.close();

    supervisor.acceptTick();
    try std.testing.expect(supervisor.slots[0] != null);
    // Nothing is built until a setup request arrives.
    try std.testing.expect(supervisor.slots[0].?.setup == null);

    // 1. `settings` creates the slot's private host, with no worker/registry row.
    {
        const body = try std.fmt.allocPrint(a, ",\"project\":\"{s}\"", .{project});
        defer a.free(body);
        const frame = try setupOpFrame(a, 1, "settings", body);
        defer a.free(frame);
        const reply = try controlRoundTrip(&supervisor, &client, frame);
        defer a.free(reply);
        try std.testing.expect(std.mem.indexOf(u8, reply, "\"ok\":true") != null);
        try std.testing.expect(std.mem.indexOf(u8, reply, "\"session\":\"") != null);
    }
    const setup_host = supervisor.slots[0].?.setup.?.host;
    try std.testing.expectEqualStrings(project, supervisor.slots[0].?.setup.?.project);
    try std.testing.expect(supervisor.slots[0].?.setup.?.epoch != 0);
    try std.testing.expectEqual(@as(usize, 0), supervisor.created.items.len);
    try std.testing.expectEqual(@as(usize, 0), workers.list.items.len);
    {
        const records = try reg.list(a, false, 0);
        defer registry.freeRecords(a, records);
        try std.testing.expectEqual(@as(usize, 0), records.len);
    }

    // 2. `login` with a fake key mutates the same host; no registration and no
    //    automatic metadata refresh (the setup host never auto-refreshes).
    {
        const body = try std.fmt.allocPrint(
            a,
            ",\"key\":\"fake-owner-key\",\"provider\":\"deepseek\",\"project\":\"{s}\"",
            .{project},
        );
        defer a.free(body);
        const frame = try setupOpFrame(a, 2, "login", body);
        defer a.free(frame);
        const reply = try controlRoundTrip(&supervisor, &client, frame);
        defer a.free(reply);
        try std.testing.expect(std.mem.indexOf(u8, reply, "\"ok\":true") != null);
    }
    // Cross-request survival: the very same host answered login.
    try std.testing.expect(supervisor.slots[0].?.setup.?.host == setup_host);
    try std.testing.expectEqual(@as(usize, 0), workers.list.items.len);

    // 3. `poll_metadata` is served by the same host and starts no worker/network.
    {
        const body = try std.fmt.allocPrint(a, ",\"wait\":true,\"project\":\"{s}\"", .{project});
        defer a.free(body);
        const frame = try setupOpFrame(a, 3, "poll_metadata", body);
        defer a.free(frame);
        const reply = try controlRoundTrip(&supervisor, &client, frame);
        defer a.free(reply);
        try std.testing.expect(std.mem.indexOf(u8, reply, "\"ok\":true") != null);
    }
    try std.testing.expect(supervisor.slots[0].?.setup.?.host == setup_host);
    try std.testing.expectEqual(@as(usize, 0), supervisor.created.items.len);
    try std.testing.expectEqual(@as(usize, 0), workers.list.items.len);

    // 4. Setup never becomes a task endpoint: `submit` stays unsupported.
    {
        const body = try std.fmt.allocPrint(a, ",\"project\":\"{s}\",\"text\":\"x\",\"epoch\":9", .{project});
        defer a.free(body);
        const frame = try setupOpFrame(a, 4, "submit", body);
        defer a.free(frame);
        const reply = try controlRoundTrip(&supervisor, &client, frame);
        defer a.free(reply);
        try std.testing.expect(std.mem.indexOf(u8, reply, "\"ok\":false") != null);
        try std.testing.expect(std.mem.indexOf(u8, reply, "unsupported") != null);
    }
    try std.testing.expect(supervisor.slots[0].?.setup.?.host == setup_host);

    // 5. A real project switch rebuilds the setup context from scratch.
    {
        const body = try std.fmt.allocPrint(a, ",\"project\":\"{s}\"", .{elsewhere});
        defer a.free(body);
        const frame = try setupOpFrame(a, 5, "settings", body);
        defer a.free(frame);
        const reply = try controlRoundTrip(&supervisor, &client, frame);
        defer a.free(reply);
        try std.testing.expect(std.mem.indexOf(u8, reply, "\"ok\":true") != null);
    }
    try std.testing.expectEqualStrings(elsewhere, supervisor.slots[0].?.setup.?.project);
    try std.testing.expect(supervisor.slots[0].?.setup.?.host != setup_host);
    try std.testing.expectEqual(@as(usize, 0), workers.list.items.len);

    // 6. Proxy allowlist mutations route to the private setup host, not to a
    //    worker. The owner refuses without a configured proxy endpoint, but the
    //    control router no longer answers `unsupported`.
    {
        const body = try std.fmt.allocPrint(a, ",\"name\":\"\",\"enabled\":true,\"project\":\"{s}\"", .{elsewhere});
        defer a.free(body);
        const frame = try setupOpFrame(a, 6, "proxy_model", body);
        defer a.free(frame);
        const reply = try controlRoundTrip(&supervisor, &client, frame);
        defer a.free(reply);
        try std.testing.expect(std.mem.indexOf(u8, reply, "\"ok\":false") != null);
        // The host already validates the id, so routing is proven without
        // depending on the owner's proxy-configuration refusal code.
        try std.testing.expect(std.mem.indexOf(u8, reply, "invalid_input") != null);
        try std.testing.expect(std.mem.indexOf(u8, reply, "unsupported") == null);
    }
    {
        const body = try std.fmt.allocPrint(a, ",\"name\":\"p/m\",\"enabled\":true,\"project\":\"{s}\"", .{elsewhere});
        defer a.free(body);
        const frame = try setupOpFrame(a, 7, "proxy_model", body);
        defer a.free(frame);
        const reply = try controlRoundTrip(&supervisor, &client, frame);
        defer a.free(reply);
        // Any host answer proves routing; the exact refusal stays the owner's
        // proxy-configuration decision, not this test's assumption.
        try std.testing.expect(std.mem.indexOf(u8, reply, "\"ok\":") != null);
        try std.testing.expect(std.mem.indexOf(u8, reply, "unsupported") == null);
    }
    try std.testing.expectEqual(@as(usize, 0), supervisor.created.items.len);
    try std.testing.expectEqual(@as(usize, 0), workers.list.items.len);
    // 7. The public settings projection carries the proxy fields.
    {
        const body = try std.fmt.allocPrint(a, ",\"project\":\"{s}\"", .{elsewhere});
        defer a.free(body);
        const frame = try setupOpFrame(a, 8, "settings", body);
        defer a.free(frame);
        const reply = try controlRoundTrip(&supervisor, &client, frame);
        defer a.free(reply);
        try std.testing.expect(std.mem.indexOf(u8, reply, "\"proxy_configured\":false") != null);
        try std.testing.expect(std.mem.indexOf(u8, reply, "\"proxy_address\":null") != null);
        try std.testing.expect(std.mem.indexOf(u8, reply, "\"proxy_port\":0") != null);
        try std.testing.expect(std.mem.indexOf(u8, reply, "\"proxy_models\":[]") != null);
    }

    // 8. Proxy endpoint edits route to the private setup host. An invalid
    //    endpoint is rejected by the host itself, so routing is proven without
    //    depending on whether this owner also wired its save callback.
    {
        const body = try std.fmt.allocPrint(a, ",\"value\":\"user@host:8080\",\"epoch\":1,\"project\":\"{s}\"", .{elsewhere});
        defer a.free(body);
        const frame = try setupOpFrame(a, 9, "proxy_address", body);
        defer a.free(frame);
        const reply = try controlRoundTrip(&supervisor, &client, frame);
        defer a.free(reply);
        try std.testing.expect(std.mem.indexOf(u8, reply, "\"ok\":false") != null);
        try std.testing.expect(std.mem.indexOf(u8, reply, "invalid_input") != null);
        try std.testing.expect(std.mem.indexOf(u8, reply, "unsupported") == null);
    }
    try std.testing.expectEqual(@as(usize, 0), supervisor.created.items.len);
    try std.testing.expectEqual(@as(usize, 0), workers.list.items.len);

    // 9. EOF destroys the slot and its setup host; nothing was ever listed.
    client.close();
    try supervisor.serveTick();
    try std.testing.expect(supervisor.slots[0] == null);
    try std.testing.expectEqual(@as(usize, 0), supervisor.created.items.len);
    {
        const records = try reg.list(a, false, 0);
        defer registry.freeRecords(a, records);
        try std.testing.expectEqual(@as(usize, 0), records.len);
    }
}
test "setup quota detach and daemon shutdown both cancel and join the private fetch" {
    const Fake = struct {
        var entered: std.atomic.Value(bool) = .init(false);
        var left: std.atomic.Value(bool) = .init(false);
        fn fetch(job: *@import("../app/quota_refresh.zig").Job, _: @import("../app/provider_quota.zig").Credential) !@import("../core/quota.zig").View {
            entered.store(true, .release);
            while (!job.cancel.isRequested()) try std.Io.sleep(job.root.io, .fromMilliseconds(1), .awake);
            left.store(true, .release);
            return error.Canceled;
        }
    };
    const a = std.testing.allocator;
    const io = std.testing.io;
    for ([_]bool{ false, true }) |shutdown| {
        Fake.entered.store(false, .release);
        Fake.left.store(false, .release);
        const rig = try TestRig.create(a, io);
        defer rig.deinit(a);
        var socket = try rig.connect(a);
        defer socket.close();
        rig.supervisor.acceptTick();
        const slot = &rig.supervisor.slots[0].?;
        try rig.supervisor.ensureSetupHost(slot, rig.project);
        const host = slot.setup.?.host;
        try std.testing.expect(host.session.setup_only);
        host.session.quota_fetch = Fake.fetch;
        const body = try std.fmt.allocPrint(a, ",\"project\":\"{s}\",\"key\":\"setup-fixture-key\",\"provider\":\"deepseek\"", .{rig.project});
        defer a.free(body);
        const login = try setupOpFrame(a, 1, "login", body);
        defer a.free(login);
        const reply = try controlRoundTrip(&rig.supervisor, &socket, login);
        defer a.free(reply);
        try std.testing.expect(std.mem.find(u8, reply, "\"ok\":true") != null);
        host.pump(0);
        const start = std.Io.Clock.awake.now(io);
        while (!Fake.entered.load(.acquire)) {
            if (start.untilNow(io, .awake).toMilliseconds() > 3000) return error.QuotaTestTimeout;
            try std.Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        if (shutdown) {
            try rig.supervisor.shutdownOwned();
        } else {
            const detach = try setupOpFrame(a, 2, "detach", "");
            defer a.free(detach);
            const ack = try controlRoundTrip(&rig.supervisor, &socket, detach);
            defer a.free(ack);
            try std.testing.expect(std.mem.find(u8, ack, "\"accepted\":true") != null);
            try std.testing.expect(slot.setup == null);
        }
        try std.testing.expect(Fake.left.load(.acquire));
        try std.testing.expectEqual(@as(usize, 0), rig.supervisor.created.items.len);
    }
}

test "setup host is private per connection and rejects a client-supplied epoch" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const rig = try TestRig.create(a, io);
    defer rig.deinit(a);

    var first = try rig.connect(a);
    defer first.close();
    var second = try rig.connect(a);
    defer second.close();
    rig.supervisor.acceptTick();
    rig.supervisor.acceptTick();
    try std.testing.expect(rig.supervisor.slots[0] != null and rig.supervisor.slots[1] != null);

    const body = try std.fmt.allocPrint(a, ",\"project\":\"{s}\"", .{rig.project});
    defer a.free(body);
    const one = try setupOpFrame(a, 1, "settings", body);
    defer a.free(one);
    const reply_one = try controlRoundTrip(&rig.supervisor, &first, one);
    defer a.free(reply_one);
    try std.testing.expect(std.mem.indexOf(u8, reply_one, "\"ok\":true") != null);

    const two = try setupOpFrame(a, 2, "settings", body);
    defer a.free(two);
    const reply_two = try controlRoundTrip(&rig.supervisor, &second, two);
    defer a.free(reply_two);
    try std.testing.expect(std.mem.indexOf(u8, reply_two, "\"ok\":true") != null);

    const slot_a = rig.supervisor.slots[0].?.setup.?;
    const slot_b = rig.supervisor.slots[1].?.setup.?;
    try std.testing.expect(slot_a.host != slot_b.host);
    try std.testing.expect(slot_a.epoch != 0 and slot_b.epoch != 0);

    // A client-supplied epoch never becomes the setup host's control epoch.
    const spoof = try std.fmt.allocPrint(
        a,
        ",\"key\":\"fake-owner-key\",\"provider\":\"deepseek\",\"epoch\":999,\"project\":\"{s}\"",
        .{rig.project},
    );
    defer a.free(spoof);
    const login = try setupOpFrame(a, 3, "login", spoof);
    defer a.free(login);
    const reply_login = try controlRoundTrip(&rig.supervisor, &first, login);
    defer a.free(reply_login);
    try std.testing.expect(std.mem.indexOf(u8, reply_login, "\"ok\":true") != null);
    try std.testing.expect(rig.supervisor.slots[0].?.setup.?.host == slot_a.host);
    try std.testing.expect(rig.supervisor.slots[1].?.setup == null or rig.supervisor.slots[1].?.setup.?.host == slot_b.host);

    try std.testing.expectEqual(@as(usize, 0), rig.supervisor.created.items.len);
    try std.testing.expectEqual(@as(usize, 0), rig.workers.list.items.len);
}
test "setup host honors first user input directory then explicit project hint" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const rig = try TestRig.create(a, io);
    defer rig.deinit(a);

    var client = try rig.connect(a);
    defer client.close();
    rig.supervisor.acceptTick();
    try std.testing.expect(rig.supervisor.slots[0] != null);

    // No hint and no accepted input yet: the owner's HOME is the fallback.
    {
        const frame = try setupOpFrame(a, 1, "settings", "");
        defer a.free(frame);
        const reply = try controlRoundTrip(&rig.supervisor, &client, frame);
        defer a.free(reply);
        try std.testing.expect(std.mem.indexOf(u8, reply, "\"ok\":true") != null);
    }
    try std.testing.expectEqualStrings(rig.home, rig.supervisor.slots[0].?.setup.?.project);

    // Simulate the first accepted user input (a created session's directory)
    // without spawning a worker.
    rig.supervisor.first_project = try a.dupe(u8, rig.project);

    {
        const frame = try setupOpFrame(a, 2, "settings", "");
        defer a.free(frame);
        const reply = try controlRoundTrip(&rig.supervisor, &client, frame);
        defer a.free(reply);
        try std.testing.expect(std.mem.indexOf(u8, reply, "\"ok\":true") != null);
    }
    try std.testing.expectEqualStrings(rig.project, rig.supervisor.slots[0].?.setup.?.project);

    const body = try std.fmt.allocPrint(a, ",\"project\":\"{s}\"", .{rig.elsewhere});
    defer a.free(body);
    const frame = try setupOpFrame(a, 2, "settings", body);
    defer a.free(frame);
    const reply = try controlRoundTrip(&rig.supervisor, &client, frame);
    defer a.free(reply);
    try std.testing.expect(std.mem.indexOf(u8, reply, "\"ok\":true") != null);
    try std.testing.expectEqualStrings(rig.elsewhere, rig.supervisor.slots[0].?.setup.?.project);
    // The remembered first input directory is not overwritten by a hint.
    try std.testing.expectEqualStrings(rig.project, rig.supervisor.first_project.?);
}
test "closed worker keeps a resumable locator and drops an empty session" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const rig = try TestRig.create(a, io);
    defer rig.deinit(a);

    const keep_id = try ids.generate(io);
    const drop_id = try ids.generate(io);
    const diagnostics_id = try ids.generate(io);

    const keep_ep = try publishTestRecord(a, &rig.reg, keep_id, rig.project, "aaaaaaaaaaaaaaa1");
    defer a.free(keep_ep);
    const drop_ep = try publishTestRecord(a, &rig.reg, drop_id, rig.project, "aaaaaaaaaaaaaaa2");
    defer a.free(drop_ep);
    const diagnostics_ep = try publishTestRecord(a, &rig.reg, diagnostics_id, rig.project, "aaaaaaaaaaaaaaa3");
    defer a.free(diagnostics_ep);

    try rig.supervisor.created.append(a, try ownedCreated(a, rig.project, keep_id, keep_ep));
    try rig.supervisor.created.append(a, try ownedCreated(a, rig.project, drop_id, drop_ep));
    try rig.supervisor.created.append(a, try ownedCreated(a, rig.project, diagnostics_id, diagnostics_ep));

    // One clean join with a complete checkpoint, one empty session, and one
    // session that only ever wrote a diagnostic log.
    try writeTestCheckpoint(a, io, rig.project, keep_id);
    try writeTestDiagnostic(a, io, rig.project, diagnostics_id);

    try rig.supervisor.shutdownOwned();

    // The checkpointed session keeps its locator metadata for resume and list.
    var kept = (try rig.reg.resolve(a, keep_id, rig.project)) orelse return error.TestExpectedRecord;
    defer registry.freeRecord(a, &kept);
    try std.testing.expectEqualStrings(keep_ep, kept.endpoint);
    try std.testing.expectEqualStrings(rig.project, kept.project);
    const catalog = try rig.reg.resumeRecords(a);
    defer registry.freeRecords(a, catalog);
    try std.testing.expectEqual(@as(usize, 1), catalog.len);
    try std.testing.expectEqual(keep_id, catalog[0].id);
    try std.testing.expect(!rig.reg.isLive(catalog[0], 20));
    // A session with nothing to resume loses exactly its own record.
    try std.testing.expect((try rig.reg.resolve(a, drop_id, rig.project)) == null);
    // Diagnostics are never treated as history.
    try std.testing.expect((try rig.reg.resolve(a, diagnostics_id, rig.project)) == null);
    try std.testing.expectEqual(@as(usize, 0), rig.supervisor.created.items.len);
}
test "daemon cold resume rechecks selected ownership before spawning" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const rig = try TestRig.create(a, io);
    defer rig.deinit(a);
    const id = try ids.generate(io);
    try writeTestCheckpoint(a, io, rig.project, id);
    const wire = try std.fmt.allocPrint(a, "{{\"v\":{d},\"id\":1,\"op\":\"create\",\"project\":{f},\"resume\":\"{s}\"}}", .{ protocol.version, std.json.fmt(rig.project, .{}), id });
    defer a.free(wire);
    var request = try protocol.parseRequest(a, wire);
    defer request.deinit();
    try std.testing.expectError(error.SessionNotFound, rig.supervisor.handleCreate(&request));

    const ep = try publishTestRecord(a, &rig.reg, id, rig.project, "ab");
    defer a.free(ep);
    var replacement = (try rig.reg.resolve(a, id, rig.project)).?;
    defer registry.freeRecord(a, &replacement);
    replacement.owner = .foreground;
    try rig.reg.register(replacement);
    try std.testing.expectError(error.SessionNotFound, rig.supervisor.handleCreate(&request));
    // A picker that saw an unindexed checkpoint may not override an owner
    // which published between selection and create.
    for ([_][]const u8{ "unindexed", "bogus" }) |source| {
        const stale_wire = try std.fmt.allocPrint(a, "{{\"v\":{d},\"id\":1,\"op\":\"create\",\"project\":{f},\"resume\":\"{s}\",\"resume_source\":\"{s}\"}}", .{ protocol.version, std.json.fmt(rig.project, .{}), id, source });
        defer a.free(stale_wire);
        var stale = try protocol.parseRequest(a, stale_wire);
        defer stale.deinit();
        const expected = if (std.mem.eql(u8, source, "unindexed")) error.SessionNotFound else error.InvalidArguments;
        try std.testing.expectError(expected, rig.supervisor.handleCreate(&stale));
    }
    try std.testing.expectEqual(@as(usize, 0), rig.workers.list.items.len);
}

test "daemon rejects a missing archive before importing a foreground or unindexed session" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const rig = try TestRig.create(a, io);
    defer rig.deinit(a);
    const id = try ids.generate(io);
    try writeTestDiagnostic(a, io, rig.project, id);
    for ([_][]const u8{ "unindexed", "foreground" }) |source| {
        if (std.mem.eql(u8, source, "foreground")) {
            const endpoint = try publishTestRecord(a, &rig.reg, id, rig.project, "ab");
            defer a.free(endpoint);
            var record = (try rig.reg.resolve(a, id, rig.project)).?;
            defer registry.freeRecord(a, &record);
            record.owner = .foreground;
            try rig.reg.register(record);
        }
        const wire = try std.fmt.allocPrint(a, "{{\"v\":{d},\"id\":1,\"op\":\"create\",\"project\":{f},\"resume\":\"{s}\",\"resume_source\":\"{s}\"}}", .{ protocol.version, std.json.fmt(rig.project, .{}), id, source });
        defer a.free(wire);
        var request = try protocol.parseRequest(a, wire);
        defer request.deinit();
        try std.testing.expectError(error.SessionNotFound, rig.supervisor.handleCreate(&request));
        try std.testing.expectEqual(@as(usize, 0), rig.workers.list.items.len);
    }
}

test "a retired worker never deletes a locator a later owner republished" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const rig = try TestRig.create(a, io);
    defer rig.deinit(a);

    const id = try ids.generate(io);
    const old_ep = try publishTestRecord(a, &rig.reg, id, rig.project, "bbbbbbbbbbbbbbb1");
    defer a.free(old_ep);
    // A later owner (a foreground resume of the same id) republished the entry.
    const new_ep = try publishTestRecord(a, &rig.reg, id, rig.project, "bbbbbbbbbbbbbbb2");
    defer a.free(new_ep);

    // The older worker exits with no checkpoint; its retirement must leave the
    // newer record untouched instead of unpublishing by id alone.
    rig.supervisor.retireWorker(id, rig.project, old_ep);

    var kept = (try rig.reg.resolve(a, id, rig.project)) orelse return error.TestExpectedRecord;
    defer registry.freeRecord(a, &kept);
    try std.testing.expectEqualStrings(new_ep, kept.endpoint);
    try std.testing.expectEqualStrings("bbbbbbbbbbbbbbb2", kept.owner_instance);
}
test "ID-only attach and forced close refuse duplicates; qualified close selects exactly one owner" {
    const a = std.testing.allocator;
    const rig = try TestRig.create(a, std.testing.io);
    defer rig.deinit(a);
    const id = try ids.generate(std.testing.io);
    const ep_a = try publishTestRecord(a, &rig.reg, id, rig.project, "aaaaaaaaaaaaaaa1");
    defer a.free(ep_a);
    const ep_b = try publishTestRecord(a, &rig.reg, id, rig.elsewhere, "bbbbbbbbbbbbbbb2");
    defer a.free(ep_b);
    try rig.supervisor.created.append(a, try ownedCreated(a, rig.project, id, ep_a));
    try rig.supervisor.created.append(a, try ownedCreated(a, rig.elsewhere, id, ep_b));
    for ([_][]const u8{ "close", "attach" }) |op| {
        const wire = try std.fmt.allocPrint(a, "{{\"v\":{d},\"id\":1,\"op\":\"{s}\",\"session\":\"{s}\",\"force\":true}}", .{ protocol.version, op, id });
        defer a.free(wire);
        var request = try protocol.parseRequest(a, wire);
        defer request.deinit();
        if (request.op == .close) {
            try std.testing.expectError(error.AmbiguousSession, rig.supervisor.handleClose(&request));
        } else try std.testing.expectError(error.AmbiguousSession, rig.supervisor.handleAttach(&request));
    }
    const qualified = try std.fmt.allocPrint(a, "{{\"v\":{d},\"id\":1,\"op\":\"close\",\"session\":\"{s}\",\"project\":{f}}}", .{ protocol.version, id, std.json.fmt(rig.elsewhere, .{}) });
    defer a.free(qualified);
    var request = try protocol.parseRequest(a, qualified);
    defer request.deinit();
    var record = try rig.supervisor.resolveTarget(&request, id);
    defer registry.freeRecord(a, &record);
    try std.testing.expectEqualStrings(ep_b, record.endpoint);
    try std.testing.expectEqual(@as(usize, 1), rig.supervisor.createdIndex(record).?);
    const reply = try rig.supervisor.handleClose(&request);
    defer a.free(reply);
    try std.testing.expect(std.mem.indexOf(u8, reply, "\"accepted\":false") != null);
    try std.testing.expectEqual(@as(usize, 2), rig.supervisor.created.items.len);
}
test "managed sessions pages only owned live workers and survive removal before cursor" {
    const a = std.testing.allocator;
    const rig = try TestRig.create(a, std.testing.io);
    defer rig.deinit(a);
    const s = &rig.supervisor;
    const id = try ids.generate(std.testing.io);
    const foreign = try publishTestRecord(a, &rig.reg, try ids.generate(std.testing.io), rig.elsewhere, "abcdef");
    defer a.free(foreign);
    // Only the fields used by Workers.isAlive are meaningful for these
    // process-free records; remove them before Workers.deinit takes ownership.
    const WorkerPtr = std.meta.Elem(@TypeOf(rig.workers.list.items));
    var workers: [3]@typeInfo(WorkerPtr).pointer.child = undefined;
    defer rig.workers.list.clearRetainingCapacity();
    const segment: [225]u8 = @splat('x');
    const path = "/very/long/project/" ++ segment ++ "/" ++ segment ++ "\"目录";
    for (&workers, 0..) |*worker, i| {
        var entry = try ownedCreated(a, path, id, ([_][]const u8{ "/no-such-a", "/no-such-b", "/no-such-c" })[i]);
        entry.sequence = 3 + i * 5;
        try s.created.append(a, entry);
        worker.id = id;
        worker.project.path = entry.project;
        worker.endpoint = entry.endpoint;
        worker.done = .init(i == 1);
        try rig.workers.list.append(a, worker);
    }
    var client = try rig.connect(a);
    defer client.close();
    s.acceptTick();
    for ([_][]const u8{ ",\"page\":0", ",\"page\":8,\"include_attachment\":true", ",\"page\":18446744073709551615", "", ",\"page\":\"0\"", ",\"page\":8,\"include_attachment\":\"false\"" }, 0..) |body, i| {
        const request = try setupOpFrame(a, 9, "managed_sessions", body);
        defer a.free(request);
        const reply = try controlRoundTrip(s, &client, request);
        defer a.free(reply);
        const doc = try std.json.parseFromSlice(std.json.Value, a, reply, .{});
        defer doc.deinit();
        const obj = doc.value.object;
        try std.testing.expectEqual(i < 3, obj.get("ok").?.bool);
        if (i >= 3) continue;
        try std.testing.expectEqual(i == 0, obj.get("more").?.bool);
        try std.testing.expectEqual(@as(i64, if (i == 0) 8 else 0), obj.get("next").?.integer);
        const rows = obj.get("sessions").?.array.items;
        try std.testing.expectEqual(@as(usize, if (i == 2) 0 else 1), rows.len);
        if (i == 2) {
            try std.testing.expectEqualStrings("18446744073709551615", obj.get("page").?.number_string);
            continue;
        }
        try std.testing.expectEqual(@as(i64, if (i == 0) 0 else 8), obj.get("page").?.integer);
        const row = rows[0].object;
        try std.testing.expectEqual(@as(usize, 4), row.count());
        if (i == 0) {
            try std.testing.expectEqualStrings("", row.get("title").?.string);
            try std.testing.expect(row.get("attached") == null);
        } else {
            try std.testing.expect(row.get("title") == null);
            try std.testing.expect(row.get("attached").? == .null); // Worker endpoint is unreachable.
        }
        try std.testing.expectEqualStrings(&id, row.get("id").?.string);
        try std.testing.expectEqualStrings(path, row.get("project").?.string);
        try std.testing.expectEqualStrings("unknown", row.get("state").?.string);
        if (i == 0) {
            _ = rig.workers.list.orderedRemove(0);
            const retired = s.created.orderedRemove(0);
            a.free(retired.project);
            a.free(retired.endpoint);
        }
    }
    try std.testing.expect(s.slots[0].?.setup == null);
}

test "an owner lifecycle stop is never probed and then killed without force" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const rig = try TestRig.create(a, io);
    defer rig.deinit(a);

    const id = try ids.generate(io);
    const endpoint = try publishTestRecord(a, &rig.reg, id, rig.project, "ccccccccccccccc1");
    defer a.free(endpoint);
    try rig.supervisor.created.append(a, try ownedCreated(a, rig.project, id, endpoint));

    var client = try rig.connect(a);
    defer client.close();
    rig.supervisor.acceptTick();

    const frame = try std.fmt.allocPrint(
        a,
        "{{\"v\":{d},\"id\":1,\"op\":\"close\",\"session\":\"{s}\"}}",
        .{ protocol.version, id },
    );
    defer a.free(frame);
    const reply = try controlRoundTrip(&rig.supervisor, &client, frame);
    defer a.free(reply);
    // A probe-then-stop could kill a task submitted between the probe and the
    // kill, so `force` is required instead of probing at all.
    try std.testing.expect(std.mem.indexOf(u8, reply, "\"accepted\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, reply, "\"busy\"") != null);
    try std.testing.expectEqual(@as(usize, 1), rig.supervisor.created.items.len);
    try std.testing.expectEqual(@as(usize, 0), rig.workers.list.items.len);
    var kept = (try rig.reg.resolve(a, id, rig.project)) orelse return error.TestExpectedRecord;
    defer registry.freeRecord(a, &kept);
    try std.testing.expectEqualStrings(endpoint, kept.endpoint);
}

test "control poll keeps partial reads local and expires idle connections" {
    const a = std.testing.allocator;
    const rig = try TestRig.create(a, std.testing.io);
    defer rig.deinit(a);
    const supervisor = &rig.supervisor;
    var slow = try rig.connect(a);
    defer slow.close();
    try supervisor.serveTick();
    try std.testing.expectEqual(1, std.c.write(slow.fd, "\x00", 1));
    var client = try rig.connect(a);
    defer client.close();
    try supervisor.serveTick();
    try std.testing.expectEqual(1, supervisor.slots[0].?.conn.header_read);
    try std.testing.expect(supervisor.slots[1] != null);
    supervisor.slots[0].?.last_active_ms = supervisor.now() - idle_timeout_ms - 1;
    client.close();
    try supervisor.serveTick();
    try std.testing.expect(supervisor.slots[0] == null and supervisor.slots[1] == null);
}
