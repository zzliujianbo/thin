test "managed sessions probe verifies peer and session before accepting a compact status" {
    const a = testing.allocator;
    const wait: unix.Wait = .{ .io = testing.io, .timeout_ms = 1000 };
    const id: ids.Id = "0123456789abcdef0123456789abcdef".*;
    const prefix = std.fmt.comptimePrint("{{\"v\":{d},\"id\":1,\"ok\":true,", .{protocol.version});
    const me: u32 = @intCast(c.getpid());
    const valid = prefix ++ "\"session\":\"0123456789abcdef0123456789abcdef\",\"state\":\"waiting_approval\",\"title\":\"当前标题\"";
    const expected = [_]?bool{ null, true, false };
    for ([_][]const u8{
        valid ++ "}", // Older worker: attachment is unknown, not detached.
        valid ++ ",\"attached\":true}",
        valid ++ ",\"attached\":false}",
        valid ++ ",\"attached\":\"false\"}",
        prefix ++ "\"session\":\"1123456789abcdef0123456789abcdef\",\"state\":\"idle\",\"title\":\"other\"}",
        prefix ++ "\"snapshot\":{\"busy\":false}}",
        prefix ++ "\"session\":\"0123456789abcdef0123456789abcdef\",\"state\":\"dead\",\"title\":\"\"}",
    }, 0..) |reply, index| {
        const fds = try unix.socketPair();
        const peer: unix.Credentials = .{ .pid = @intCast(me), .uid = @intCast(c.geteuid()), .gid = 0 };
        var client = unix.Connection.init(a, fds[0], peer);
        defer client.close();
        var responder = unix.Connection.init(a, fds[1], peer);
        defer responder.close();
        try testing.expectError(error.PeerPidMismatch, exchangeManaged(&client, wait, me + 1, id, .summary));
        try testing.expect((try responder.readStep()) == .pending);
        try responder.writeFrame(reply, wait);
        if (index < expected.len) {
            const row = try exchangeManaged(&client, wait, me, id, .summary);
            try testing.expectEqual(expected[index], row.attached);
            try testing.expectEqual(protocol.ManagedState.waiting_approval, row.state);
            try testing.expectEqualStrings("当前标题", row.title.text());
        } else try testing.expectError(error.ProtocolError, exchangeManaged(&client, wait, me, id, .summary));
        const bytes = (try responder.readFrame(wait)).?;
        defer a.free(bytes);
        var request = try protocol.parseRequest(a, bytes);
        defer request.deinit();
        try testing.expectEqual(protocol.Op.snapshot, request.op);
        try testing.expect(try request.requiredBool("managed_summary"));
    }
}

test "managed picker requests only parent activity and requires exact identity and title-free fields" {
    const a = testing.allocator;
    const wait: unix.Wait = .{ .io = testing.io, .timeout_ms = 500 };
    const id: ids.Id = "0123456789abcdef0123456789abcdef".*;
    const project = "/active/project";
    const projection: ManagedProjection = .{ .activity = project };
    const prefix = std.fmt.comptimePrint("{{\"v\":{d},\"id\":1,\"ok\":true,", .{protocol.version});
    const session = "\"session\":\"" ++ id ++ "\",";
    const base = prefix ++ session ++ "\"project\":\"" ++ project ++ "\",\"state\":\"waiting_approval\"";
    const me: u32 = @intCast(c.getpid());
    for ([_][]const u8{
        base ++ ",\"attached\":true}",
        base ++ ",\"attached\":false,\"title\":\"not for the picker\"}",
        base ++ "}",
        base ++ ",\"attached\":null}",
        prefix ++ session ++ "\"project\":\"/other/project\",\"state\":\"idle\",\"attached\":false}",
        prefix ++ "\"session\":\"1123456789abcdef0123456789abcdef\",\"project\":\"" ++ project ++ "\",\"state\":\"idle\",\"attached\":true}",
        prefix ++ session ++ "\"state\":\"running\",\"title\":\"old summary\",\"attached\":true}",
        prefix ++ "\"snapshot\":{\"busy\":true}}",
    }, 0..) |reply, i| {
        const fds = try unix.socketPair();
        const peer: unix.Credentials = .{ .pid = @intCast(me), .uid = @intCast(c.geteuid()), .gid = 0 };
        var client = unix.Connection.init(a, fds[0], peer);
        defer client.close();
        var server = unix.Connection.init(a, fds[1], peer);
        defer server.close();
        try testing.expectError(error.PeerPidMismatch, exchangeManaged(&client, wait, me + 1, id, projection));
        try testing.expect((try server.readStep()) == .pending);
        try server.writeFrame(reply, wait);
        if (i == 0) {
            const row = try exchangeManaged(&client, wait, me, id, projection);
            try testing.expectEqual(protocol.ManagedState.waiting_approval, row.state);
            try testing.expect(row.attached.?);
            try testing.expectEqualStrings("", row.title.text());
        } else try testing.expectError(error.ProtocolError, exchangeManaged(&client, wait, me, id, projection));
        const bytes = (try server.readFrame(wait)).?;
        defer a.free(bytes);
        var request = try protocol.parseRequest(a, bytes);
        defer request.deinit();
        try testing.expectEqual(protocol.Op.snapshot, request.op);
        try testing.expectEqualStrings("activity", try request.stringField("managed_summary", null));
        try testing.expectEqual(@as(usize, 4), request.body.object.count());
        try testing.expect((try server.readStep()) == .pending); // No fallback snapshot or title request.
    }
}

test "endpoint hello refuses a claimed PID different from kernel peer" {
    const a = testing.allocator;
    const fds = try unix.socketPair();
    const uid: u32 = @intCast(c.geteuid());
    var client_conn = unix.Connection.init(a, fds[0], .{ .pid = 31415, .uid = uid, .gid = 0 });
    defer client_conn.close();
    var responder = unix.Connection.init(a, fds[1], .{ .pid = 31415, .uid = uid, .gid = 0 });
    defer responder.close();
    var out = protocol.Out.init(a);
    defer out.deinit();
    try out.ok(1);
    try out.field("session", "0123456789abcdef0123456789abcdef");
    try out.field("owner", "foreground");
    try out.field("pid", @as(u32, 31416));
    try out.field("protocol", protocol.version);
    const bytes = try out.finish();
    defer a.free(bytes);
    const wait: unix.Wait = .{ .io = testing.io, .timeout_ms = 1000 };
    try responder.writeFrame(bytes, wait);
    try testing.expectError(error.PeerPidMismatch, EndpointClient.init(a, testing.io, uid).exchangeHello(&client_conn, 1000));
}
test "registry publishes schema v1 id strings and resolves across projects" {
    const a = testing.allocator;
    var test_env = try TestEnv.init(a);
    defer test_env.deinit(a);

    var registry = try Registry.init(a, testing.io, &test_env.env);
    defer registry.deinit();

    {
        const st = try metadata.statFd(registry.index_fd);
        try testing.expectEqual(@as(u16, 0o700), @as(u16, @intCast(st.mode & 0o777)));
    }

    const id: ids.Id = "0123456789abcdef0123456789abcdef".*;
    const project = "/tmp/project-one";
    var record = try testRecord(&registry, id, project, "aaaaaaaaaaaaaaaa");
    defer freeRecord(a, &record);
    try registry.register(record);

    // On-disk schema: `id` is a 32-hex JSON string, not an array of numbers.
    const key = projectKey(project);
    var key_z_buf: [33]u8 = undefined;
    @memcpy(key_z_buf[0..32], &key);
    key_z_buf[32] = 0;
    const key_fd = try fs.openDirectory(registry.index_fd, key_z_buf[0..32 :0]);
    defer fs.closeFd(key_fd);
    var file_z_buf: [64]u8 = undefined;
    const file_z = try std.fmt.bufPrintSentinel(&file_z_buf, "{s}.json", .{id[0..]}, 0);
    const fd = fs.openAt(key_fd, file_z, .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0);
    try testing.expect(fd >= 0);
    defer fs.closeFd(fd);
    var raw_buf: [4096]u8 = undefined;
    const n = try fs.fileFromFd(fd).readPositionalAll(testing.io, &raw_buf, 0);
    const raw = raw_buf[0..n];
    try testing.expect(std.mem.indexOf(u8, raw, "\"id\":\"0123456789abcdef0123456789abcdef\"") != null);
    try testing.expect(std.mem.indexOf(u8, raw, "\"v\":1") != null);
    try testing.expect(std.mem.indexOf(u8, raw, "\"owner\":\"foreground\"") != null);

    const resolved = (try registry.resolve(a, id, project)) orelse return error.TestUnexpectedResult;
    defer {
        var owned = resolved;
        freeRecord(a, &owned);
    }
    try testing.expectEqual(id, resolved.id);
    try testing.expectEqualStrings(project, resolved.project);
    try testing.expectEqual(cli.WorkerOwner.foreground, resolved.owner);

    // Same id in another project must be refused as ambiguous, not guessed.
    var other = try testRecord(&registry, id, "/tmp/project-two", "bbbbbbbbbbbbbbbb");
    defer freeRecord(a, &other);
    try registry.register(other);
    try testing.expectError(error.AmbiguousSession, registry.resolve(a, id, null));
    const scoped = (try registry.resolve(a, id, project)) orelse return error.TestUnexpectedResult;
    defer {
        var owned = scoped;
        freeRecord(a, &owned);
    }
    try testing.expectEqualStrings(project, scoped.project);

    const page = try registry.list(a, false, 0);
    defer freeRecords(a, page);
    try testing.expectEqual(@as(usize, 2), page.len);

    // A hostile page index (UI/RPC supplied) must clamp to an empty tail page
    // instead of overflowing `page * max_page`.
    const past_end = try registry.list(a, false, std.math.maxInt(usize));
    defer freeRecords(a, past_end);
    try testing.expectEqual(@as(usize, 0), past_end.len);

    try registry.unpublish(id, "/tmp/project-two", other.endpoint);
    const remaining = (try registry.resolve(a, id, null)) orelse return error.TestUnexpectedResult;
    defer {
        var owned = remaining;
        freeRecord(a, &owned);
    }
    try testing.expectEqualStrings(project, remaining.project);
    try registry.unpublish(id, project, record.endpoint);
    const after = try registry.resolve(a, id, null);
    if (after) |value| {
        var owned = value;
        freeRecord(a, &owned);
        return error.TestUnexpectedResult;
    }
}
test "resume catalog spans owners, projects and pages without dialing even an existing listener" {
    const a = testing.allocator;
    var env = try TestEnv.init(a);
    defer env.deinit(a);
    var reg = try Registry.init(a, testing.io, &env.env);
    defer reg.deinit();

    var workers = try unix.Directory.resolveUnder(a, reg.runtime.path, "workers", reg.uid);
    defer workers.deinit();
    var listener = try unix.Listener.bind(a, &workers, "ab.sock", .{});
    defer listener.deinit();

    const count = max_page + 2;
    for (0..count + 1) |i| {
        var id: ids.Id = undefined;
        _ = try std.fmt.bufPrint(&id, "{x:0>32}", .{i});
        var record = try testRecord(&reg, id, if (i == 0) "/tmp/a" else "/tmp/b", "ab");
        defer freeRecord(a, &record);
        record.owner = if (i == count) .foreground else .daemon;
        try reg.register(record);
    }
    const records = try reg.resumeRecords(a);
    defer freeRecords(a, records);
    try testing.expectEqual(@as(usize, count + 1), records.len);
    for (records, 0..) |record, i| {
        var id: ids.Id = undefined;
        _ = try std.fmt.bufPrint(&id, "{x:0>32}", .{i});
        try testing.expectEqual(id, record.id);
        try testing.expectEqual(if (i == count) cli.WorkerOwner.foreground else cli.WorkerOwner.daemon, record.owner);
        try testing.expectEqualStrings(if (i == 0) "/tmp/a" else "/tmp/b", record.project);
    }
    if (try listener.acceptStep()) |accepted| {
        var unexpected = accepted;
        unexpected.close();
        return error.UnexpectedProbe;
    }
}

test "daemon locator survives a different runtime root but never offers the old endpoint" {
    const a = testing.allocator;
    var env = try TestEnv.init(a);
    defer env.deinit(a);
    var first = try Registry.init(a, testing.io, &env.env);
    defer first.deinit();
    const id: ids.Id = "0123456789abcdef0123456789abcdef".*;
    var original = try testRecord(&first, id, env.home_path, "ab");
    defer freeRecord(a, &original);
    original.owner = .daemon;
    try first.register(original);

    try env.tmp.dir.createDir(testing.io, "boot2", .fromMode(0o700));
    const base = try std.fmt.allocPrint(a, "{s}/boot2", .{std.fs.path.dirname(env.runtime_base).?});
    defer a.free(base);
    try env.env.put("XDG_RUNTIME_DIR", base);
    var second = try Registry.init(a, testing.io, &env.env);
    defer second.deinit();
    // Even an explicit stale cleanup with the old path cannot remove it.
    try second.unpublish(id, original.project, original.endpoint);
    const records = try second.resumeRecords(a);
    defer freeRecords(a, records);
    try testing.expectEqual(@as(usize, 1), records.len);
    try testing.expectEqualStrings("", records[0].endpoint);
    const selected = (try second.resolve(a, id, original.project)) orelse return error.TestExpectedRecord;
    defer freeRecord(a, &selected);
    try testing.expectEqual(id, selected.id);
    try testing.expectEqualStrings(original.project, selected.project);
    try testing.expectEqual(cli.WorkerOwner.daemon, selected.owner);
    try testing.expectEqualStrings("", selected.endpoint);
    try testing.expect(!second.isLive(selected, 20));

    // Both resume entry points accept the history but not its old socket.
    var old_workers = try unix.Directory.resolveUnder(a, first.runtime.path, "workers", first.uid);
    defer old_workers.deinit();
    var listener = try unix.Listener.bind(a, &old_workers, "ab.sock", .{});
    defer listener.deinit();
    original.owner = .foreground;
    try first.register(original);
    const historical = (try second.resolveForResume(a, id, original.project)) orelse return error.TestExpectedRecord;
    defer freeRecord(a, &historical);
    try testing.expectEqual(cli.WorkerOwner.foreground, historical.owner);
    try testing.expectEqualStrings("", historical.endpoint);
    const restored = try second.resumeRecords(a);
    defer freeRecords(a, restored);
    try testing.expectEqual(@as(usize, 1), restored.len);
    try testing.expectEqual(cli.WorkerOwner.foreground, restored[0].owner);
    try testing.expectEqualStrings("", restored[0].endpoint);
    try testing.expectError(error.ProtocolError, second.resolve(a, id, original.project));
    try testing.expect(!second.isLive(historical, 20));
    if (try listener.acceptStep()) |accepted| {
        var unexpected = accepted;
        unexpected.close();
        return error.UnexpectedProbe;
    }

    // Reject an unrelated socket, or a self-consistent JSON project_key
    // that does not hash the claimed project. Neither grants a cold locator.
    const key = projectKey(original.project);
    const key_fd = try second.openKeyDir(key, false);
    defer fs.closeFd(key_fd);
    var name_buf: [64]u8 = undefined;
    const name = try std.fmt.bufPrintSentinel(&name_buf, "{s}.json", .{id}, 0);
    var forged = original;
    for (0..4) |i| {
        forged.owner = if (i < 2) .daemon else .foreground;
        if (i % 2 == 0) {
            forged.project = original.project;
            forged.endpoint = "/tmp/foreign.sock";
        } else {
            forged.endpoint = original.endpoint;
            forged.project = "/tmp/foreign-project";
        }
        const encoded = try second.encode(forged, key);
        defer a.free(encoded);
        try fs.publishPrivate(testing.io, key_fd, name, encoded, .replace);
        try testing.expectError(error.ProtocolError, second.resolve(a, id, null));
        try testing.expectError(error.ProtocolError, second.resolveForResume(a, id, original.project));
        const empty = try second.resumeRecords(a);
        defer freeRecords(a, empty);
        try testing.expectEqual(@as(usize, 0), empty.len);
    }
}

test "trailing XDG slashes publish one separator and legacy daemon records are metadata only" {
    const a = testing.allocator;
    var env = try TestEnv.init(a);
    defer env.deinit(a);
    const with_slashes = try std.fmt.allocPrint(a, "{s}//", .{env.runtime_base});
    defer a.free(with_slashes);
    try env.env.put("XDG_RUNTIME_DIR", with_slashes);
    var reg = try Registry.init(a, testing.io, &env.env);
    defer reg.deinit();
    const expected = try std.fmt.allocPrint(a, "{s}/thin", .{env.runtime_base});
    defer a.free(expected);
    try testing.expectEqualStrings(expected, reg.runtime.path);

    // The legacy spelling reaches this listener if anyone tries to dial it.
    var workers = try unix.Directory.resolveUnder(a, reg.runtime.path, "workers", reg.uid);
    defer workers.deinit();
    var listener = try unix.Listener.bind(a, &workers, "ab.sock", .{});
    defer listener.deinit();
    const id: ids.Id = "0123456789abcdef0123456789abcdef".*;
    const legacy = try std.fmt.allocPrint(a, "{s}/thin/workers/ab.sock", .{with_slashes});
    defer a.free(legacy);
    const record: Record = .{
        .id = id,
        .project = env.home_path,
        .owner = .daemon,
        .owner_instance = "ab",
        .endpoint = legacy,
        .state = "running",
        .pid = 4242,
        .generation = 1,
    };
    try testing.expectError(error.InvalidInput, reg.register(record));
    const key = projectKey(record.project);
    const fd = try reg.openKeyDir(key, true);
    defer fs.closeFd(fd);
    const bytes = try reg.encode(record, key);
    defer a.free(bytes);
    var name_buf: [64]u8 = undefined;
    const name = try std.fmt.bufPrintSentinel(&name_buf, "{s}.json", .{id}, 0);
    try fs.publishPrivate(testing.io, fd, name, bytes, .replace);
    // The same record must remain discoverable after moving the runtime.
    try env.tmp.dir.createDir(testing.io, "boot2", .fromMode(0o700));
    const moved_base = try std.fmt.allocPrint(a, "{s}/boot2", .{std.fs.path.dirname(env.runtime_base).?});
    defer a.free(moved_base);
    try env.env.put("XDG_RUNTIME_DIR", moved_base);
    var moved = try Registry.init(a, testing.io, &env.env);
    defer moved.deinit();
    const catalog = try moved.resumeRecords(a);
    defer freeRecords(a, catalog);
    try testing.expectEqual(@as(usize, 1), catalog.len);
    try testing.expectEqual(id, catalog[0].id);
    try testing.expectEqualStrings("", catalog[0].endpoint);
    const selected = (try reg.resolve(a, id, record.project)) orelse return error.TestExpectedRecord;
    defer freeRecord(a, &selected);
    try testing.expectEqualStrings("", selected.endpoint);
    try testing.expect(!reg.isLive(selected, 20));
    if (try listener.acceptStep()) |accepted| {
        var unexpected = accepted;
        unexpected.close();
        return error.UnexpectedProbe;
    }

    for ([_][]const u8{
        "/old//base//thin/workers/ab.sock", "/old/.//thin/workers/ab.sock",
        "/old/..//thin/workers/ab.sock",    "/old//thin//workers/ab.sock",
        "/old//thin/workers/ff.sock",
    }) |invalid| try testing.expect(!reg.historicalEndpoint("ab", invalid));
}

test "registry distinguishes absent entries from invalid or unreadable records" {
    const a = testing.allocator;
    var test_env = try TestEnv.init(a);
    defer test_env.deinit(a);
    var registry = try Registry.init(a, testing.io, &test_env.env);
    defer registry.deinit();

    const id: ids.Id = "1234567890abcdef1234567890abcdef".*;
    const good_id: ids.Id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".*;
    const missing_id: ids.Id = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb".*;
    const project = "/tmp/strict-project";

    // Neither a missing project directory nor a missing entry is an error.
    try testing.expect((try registry.resolve(a, id, project)) == null);
    try testing.expect((try registry.resolve(a, id, null)) == null);
    // A project-key path that exists but is not a directory is not absent.
    const blocked_project = "/tmp/not-a-directory";
    const blocked_key = projectKey(blocked_project);
    var blocked_name_buf: [33]u8 = undefined;
    @memcpy(blocked_name_buf[0..32], &blocked_key);
    blocked_name_buf[32] = 0;
    const blocked_name = blocked_name_buf[0..32 :0];
    const index_dir: std.Io.Dir = .{ .handle = registry.index_fd };
    try index_dir.writeFile(testing.io, .{ .sub_path = blocked_name, .data = "" });
    try testing.expectError(error.NotDir, registry.resolve(a, id, blocked_project));
    try testing.expectEqual(@as(c_int, 0), c.unlinkat(registry.index_fd, blocked_name, 0));
    var good = try testRecord(&registry, good_id, project, "aaaaaaaaaaaaaaaa");
    defer freeRecord(a, &good);
    try registry.register(good);
    try testing.expect((try registry.resolve(a, missing_id, project)) == null);
    try testing.expect((try registry.resolve(a, missing_id, null)) == null);

    var record = try testRecord(&registry, id, project, "bbbbbbbbbbbbbbbb");
    defer freeRecord(a, &record);
    try registry.register(record);
    const key = projectKey(project);
    const key_fd = try registry.openKeyDir(key, false);
    defer fs.closeFd(key_fd);
    const key_dir: std.Io.Dir = .{ .handle = key_fd };
    var name_buf: [64]u8 = undefined;
    const name = try std.fmt.bufPrintSentinel(&name_buf, "{s}{s}", .{ id[0..], index_suffix }, 0);

    try key_dir.writeFile(testing.io, .{ .sub_path = name, .data = "" });
    try expectResolveError(&registry, id, project, error.ProtocolError);
    try key_dir.writeFile(testing.io, .{ .sub_path = name, .data = "{\"v\":" });
    try expectResolveError(&registry, id, project, error.ProtocolError);
    try key_dir.writeFile(testing.io, .{ .sub_path = name, .data = "{}" });
    try expectResolveError(&registry, id, project, error.ProtocolError);
    {
        const page = try registry.list(a, false, 0);
        defer freeRecords(a, page);
        try testing.expectEqual(@as(usize, 1), page.len);
        try testing.expectEqual(good_id, page[0].id);
    }

    // Exactly the limit is allowed, but a valid JSON prefix at the limit
    // must not hide any extra byte in the actual file.
    const encoded = try registry.encode(record, key);
    defer a.free(encoded);
    try testing.expect(encoded.len < max_index_bytes);
    var padded: [max_index_bytes + 1]u8 = undefined;
    @memset(&padded, ' ');
    @memcpy(padded[0..encoded.len], encoded);
    try key_dir.writeFile(testing.io, .{ .sub_path = name, .data = padded[0..max_index_bytes] });
    {
        var resolved = (try registry.resolve(a, id, project)) orelse return error.TestUnexpectedResult;
        defer freeRecord(a, &resolved);
        try testing.expectEqual(id, resolved.id);
    }
    padded[max_index_bytes] = '!';
    try key_dir.writeFile(testing.io, .{ .sub_path = name, .data = &padded });
    try expectResolveError(&registry, id, project, error.FileTooLarge);
    {
        const page = try registry.list(a, false, 0);
        defer freeRecords(a, page);
        try testing.expectEqual(@as(usize, 1), page.len);
        try testing.expectEqual(good_id, page[0].id);
    }

    try testing.expectEqual(@as(c_int, 0), c.unlinkat(key_fd, name, 0));
    try testing.expectEqual(@as(c_int, 0), c.mkdirat(key_fd, name, 0o700));
    try expectResolveError(&registry, id, project, error.NotRegularFile);
    try testing.expectEqual(@as(c_int, 0), c.unlinkat(key_fd, name, c.AT.REMOVEDIR));
    try testing.expectEqual(@as(c_int, 0), mkfifoat(key_fd, name, 0o600));
    try expectResolveError(&registry, id, project, error.NotRegularFile);
    try testing.expectEqual(@as(c_int, 0), c.unlinkat(key_fd, name, 0));
    try testing.expectEqual(@as(c_int, 0), c.symlinkat("missing-target", key_fd, name));
    try expectResolveError(&registry, id, project, error.SymlinkNotAllowed);

    // Open and metadata failures are not reclassified as a missing entry.
    try testing.expectError(error.FileSystemError, registry.readOneLocked(a, id, key, -1, project, .normal));
    try testing.expectError(error.FileSystemError, metadata.statFd(-1));
}
test "registry read allocation failures propagate and release partial records" {
    const a = testing.allocator;
    var test_env = try TestEnv.init(a);
    defer test_env.deinit(a);
    var registry = try Registry.init(a, testing.io, &test_env.env);
    defer registry.deinit();

    const id: ids.Id = "abcdefabcdefabcdefabcdefabcdefab".*;
    const project = "/tmp/allocation-one";
    var first = try testRecord(&registry, id, project, "cccccccccccccccc");
    defer freeRecord(a, &first);
    first.owner = .daemon;
    try registry.register(first);

    // Exercise JSON parsing and every separately owned record field, as well
    // as list's allocation-failure cleanup after a record was accumulated.
    try testing.checkAllAllocationFailures(a, resolveAllocationCase, .{ &registry, id, @as(?[]const u8, project) });
    try testing.checkAllAllocationFailures(a, resolveAllocationCase, .{ &registry, id, @as(?[]const u8, null) });
    try testing.checkAllAllocationFailures(a, listAllocationCase, .{&registry});
    try testing.checkAllAllocationFailures(a, resumeRecordsAllocationCase, .{&registry});

    // If a later project fails or is ambiguous, the first result must be freed.
    const other_project = "/tmp/allocation-two";
    var second = try testRecord(&registry, id, other_project, "dddddddddddddddd");
    defer freeRecord(a, &second);
    try registry.register(second);
    try testing.checkAllAllocationFailures(a, ambiguousAllocationCase, .{ &registry, id });

    const key_fd = try registry.openKeyDir(projectKey(other_project), false);
    defer fs.closeFd(key_fd);
    const key_dir: std.Io.Dir = .{ .handle = key_fd };
    var name_buf: [64]u8 = undefined;
    const name = try std.fmt.bufPrintSentinel(&name_buf, "{s}{s}", .{ id[0..], index_suffix }, 0);
    try key_dir.writeFile(testing.io, .{ .sub_path = name, .data = "{" });
    var counted = testing.FailingAllocator.init(a, .{});
    try testing.expectError(error.ProtocolError, registry.resolve(counted.allocator(), id, null));
    try testing.expectEqual(counted.allocated_bytes, counted.freed_bytes);
}
test "registry rejects records outside the runtime endpoint shape" {
    const a = testing.allocator;
    var test_env = try TestEnv.init(a);
    defer test_env.deinit(a);
    var registry = try Registry.init(a, testing.io, &test_env.env);
    defer registry.deinit();

    const id: ids.Id = "ffffffffffffffffffffffffffffffff".*;
    var record = try testRecord(&registry, id, "/tmp/project", "cccccccccccccccc");
    // Swap the endpoint for one outside `<runtime>/workers`.
    a.free(record.endpoint);
    record.endpoint = try a.dupe(u8, "/tmp/elsewhere.sock");
    defer freeRecord(a, &record);
    try testing.expectError(error.InvalidInput, registry.register(record));

    // Non-hex owner-instance is also refused before publication.
    a.free(record.endpoint);
    record.endpoint = try a.dupe(u8, "/tmp/elsewhere.sock");
    a.free(record.owner_instance);
    record.owner_instance = try a.dupe(u8, "NOTHEX");
    try testing.expectError(error.InvalidInput, registry.register(record));
}
test "registry keeps liveness independent of pid and index entry" {
    const a = testing.allocator;
    var test_env = try TestEnv.init(a);
    defer test_env.deinit(a);
    var registry = try Registry.init(a, testing.io, &test_env.env);
    defer registry.deinit();

    // An index record whose endpoint does not exist must never appear live,
    // even though its pid belongs to a real process and the file exists.
    const id: ids.Id = "11111111111111111111111111111111".*;
    var record = try testRecord(&registry, id, "/tmp/project", "dddddddddddddddd");
    defer freeRecord(a, &record);
    try registry.register(record);
    try testing.expect(!registry.isLive(record, 20));
    try testing.expectEqual(Probe.State.dead, registry.probe(record, 20).state);

    // A mismatched instance/endpoint pair is refused without any connection.
    var forged = record;
    forged.owner_instance = "eeeeeeeeeeeeeeee";
    try testing.expect(!registry.isLive(forged, 20));
}
test "list reports probed state instead of the frozen index text" {
    const a = testing.allocator;
    var test_env = try TestEnv.init(a);
    defer test_env.deinit(a);
    var registry = try Registry.init(a, testing.io, &test_env.env);
    defer registry.deinit();

    const id: ids.Id = "22222222222222222222222222222222".*;
    // The index says "running" for every entry; only the probe may correct it.
    var record = try testRecord(&registry, id, "/tmp/project", "ffffffffffffffff");
    defer freeRecord(a, &record);
    try testing.expectEqualStrings("running", record.state);
    try registry.register(record);

    // No endpoint exists, so both listings must report `unreachable`; a dead
    // record is never surfaced as running and is excluded from `--running`.
    {
        const page = try registry.list(a, false, 0);
        defer freeRecords(a, page);
        try testing.expectEqual(@as(usize, 1), page.len);
        try testing.expectEqualStrings("unreachable", page[0].state);
        try testing.expectEqualStrings("/tmp/project", page[0].project);
    }
    {
        const page = try registry.list(a, true, 0);
        defer freeRecords(a, page);
        try testing.expectEqual(@as(usize, 0), page.len);
    }

    // The display state was never written back to the index.
    try testing.expectEqualStrings("running", record.state);
    const resolved = (try registry.resolve(a, id, null)) orelse return error.TestUnexpectedResult;
    defer {
        var owned = resolved;
        freeRecord(a, &owned);
    }
    try testing.expectEqualStrings("running", resolved.state);
}
test "probe state labels and running filter are explicit" {
    // Idle and dead are never presented as work in flight; a live owner whose
    // snapshot timed out stays explicitly unknown.
    try testing.expectEqualStrings("running", stateLabel(.running));
    try testing.expectEqualStrings("waiting_approval", stateLabel(.waiting_approval));
    try testing.expectEqualStrings("idle", stateLabel(.idle));
    try testing.expectEqualStrings("unknown", stateLabel(.unknown));
    try testing.expectEqualStrings("unreachable", stateLabel(.dead));

    try testing.expect(probeVisible(.running, true));
    try testing.expect(probeVisible(.waiting_approval, true));
    try testing.expect(probeVisible(.unknown, true));
    try testing.expect(!probeVisible(.idle, true));
    try testing.expect(!probeVisible(.dead, true));

    inline for (std.meta.tags(Probe.State)) |state| try testing.expect(probeVisible(state, false));
}
test "probe state reads the pending approval id the wire actually publishes" {
    const a = testing.allocator;
    const id: ids.Id = "0123456789abcdef0123456789abcdef".*;
    var out = protocol.Out.init(a);
    defer out.deinit();
    try out.ok(2);
    try protocol.encodeSnapshot(&out, .{
        .session = id,
        .project = "/tmp/project",
        .owner = .daemon,
        .busy = true,
        .pending_permission = 7,
    });
    const bytes = try out.finish();
    defer a.free(bytes);
    var doc = try std.json.parseFromSlice(std.json.Value, a, bytes, .{ .allocate = .alloc_always });
    defer doc.deinit();
    const object = doc.value.object.get("snapshot").?.object;

    // The approval id travels as `pending`; reading any other name reported a
    // permanently idle session even while a command waited for approval.
    try testing.expect(object.get("pending_permission") == null);
    try testing.expectEqual(Probe.State.waiting_approval, readSnapshotProbe(doc.value.object).?.state);

    // A busy task without an approval id is running, not waiting.
    try testing.expectEqual(Probe.State.running, probeState(true, false));
    try testing.expectEqual(Probe.State.idle, probeState(false, false));
}
test "probe reads the nested snapshot object a real reply carries" {
    const a = testing.allocator;
    const id: ids.Id = "0123456789abcdef0123456789abcdef".*;

    const Case = struct { busy: bool, pending: ?u64, state: Probe.State };
    const cases = [_]Case{
        .{ .busy = true, .pending = null, .state = .running },
        .{ .busy = false, .pending = null, .state = .idle },
        .{ .busy = false, .pending = 7, .state = .waiting_approval },
        .{ .busy = true, .pending = std.math.maxInt(u64), .state = .waiting_approval },
    };
    for (cases) |case| {
        var out = protocol.Out.init(a);
        defer out.deinit();
        try out.ok(2);
        try protocol.encodeSnapshot(&out, .{
            .session = id,
            .project = "/tmp/project",
            .owner = .daemon,
            .busy = case.busy,
            .pending_permission = case.pending,
            .attached = true,
        });
        const bytes = try out.finish();
        defer a.free(bytes);

        // The root object never carries a probe field; only `snapshot` does.
        var frame = try parseTestFrame(a, bytes, 2);
        defer frame.deinit();
        try testing.expect(frame.root.get("busy") == null);
        try testing.expect(frame.root.get("snapshot") != null);

        const probe = try probeFromReply(a, bytes);
        try testing.expect(probe.live);
        try testing.expectEqual(@as(u32, 4242), probe.pid);
        try testing.expectEqual(case.busy, probe.busy);
        try testing.expectEqual(case.pending != null, probe.pending_permission);
        try testing.expect(probe.attached);
        try testing.expectEqual(case.state, probe.state);
        // Only real work stays listed when probing live sessions.
        try testing.expectEqual(case.state != .idle, probeVisible(probe.state, true));
    }
}
test "probe keeps unknown for missing or malformed pending approval ids" {
    const a = testing.allocator;
    for ([_][]const u8{ "", ",\"pending\":0", ",\"pending\":-1", ",\"pending\":1.5", ",\"pending\":1e3", ",\"pending\":\"null\"", ",\"pending\":\"7\"", ",\"pending\":true", ",\"pending\":[]", ",\"pending\":18446744073709551616" }) |fragment| {
        const wire = try std.fmt.allocPrint(a, "{{\"v\":{d},\"id\":2,\"ok\":true,\"snapshot\":{{\"busy\":true{s}}}}}", .{ protocol.version, fragment });
        defer a.free(wire);
        const probe = try probeFromReply(a, wire);
        try testing.expect(probe.live and !probe.pending_permission);
        try testing.expectEqual(Probe.State.unknown, probe.state);
    }
}
test "probe stays unknown when the reply has no usable snapshot" {
    const a = testing.allocator;
    const id: ids.Id = "0123456789abcdef0123456789abcdef".*;

    // 1. `ok` reply with no nested `snapshot` object at all.
    var bare = protocol.Out.init(a);
    defer bare.deinit();
    try bare.ok(2);
    const bare_bytes = try bare.finish();
    defer a.free(bare_bytes);
    const bare_probe = try probeFromReply(a, bare_bytes);
    try testing.expect(bare_probe.live);
    try testing.expectEqual(Probe.State.unknown, bare_probe.state);
    try testing.expect(!bare_probe.busy);
    try testing.expect(!bare_probe.pending_permission);
    try testing.expect(!bare_probe.attached);

    // 2. `snapshot` present but not an object.
    var wrong_type = protocol.Out.init(a);
    defer wrong_type.deinit();
    try wrong_type.ok(2);
    try wrong_type.field("snapshot", @as(?u8, null));
    const wrong_type_bytes = try wrong_type.finish();
    defer a.free(wrong_type_bytes);
    try testing.expectEqual(Probe.State.unknown, (try probeFromReply(a, wrong_type_bytes)).state);

    // 3. Nested object whose `busy` flag is not a bool: never default to idle.
    var bad_busy = protocol.Out.init(a);
    defer bad_busy.deinit();
    try bad_busy.ok(2);
    try bad_busy.beginObject("snapshot");
    try bad_busy.field("busy", @as(?u8, null));
    try bad_busy.field("pending", @as(?u64, null));
    try bad_busy.field("attached", true);
    try bad_busy.endObject();
    const bad_busy_bytes = try bad_busy.finish();
    defer a.free(bad_busy_bytes);
    const bad_busy_probe = try probeFromReply(a, bad_busy_bytes);
    try testing.expectEqual(Probe.State.unknown, bad_busy_probe.state);
    try testing.expect(!bad_busy_probe.busy);

    // 4. A real encoded snapshot with `busy` stripped keeps `unknown` too.
    var stripped = protocol.Out.init(a);
    defer stripped.deinit();
    try stripped.ok(2);
    try stripped.beginObject("snapshot");
    try stripped.field("session", id[0..]);
    try stripped.field("attached", true);
    try stripped.endObject();
    const stripped_bytes = try stripped.finish();
    defer a.free(stripped_bytes);
    try testing.expectEqual(Probe.State.unknown, (try probeFromReply(a, stripped_bytes)).state);
}
