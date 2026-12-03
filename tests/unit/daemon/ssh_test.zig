test "SSH handoff exports only view paths and policy, never daemon secrets or shell controls" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(std.testing.io, &buf);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", buf[0..n]);
    try env.put("XDG_RUNTIME_DIR", "/test/runtime dir");
    try env.put("TERM", "xterm-256color");
    try env.put("THIN_SSH_AUTHORIZED_KEYS", "/test/authorized keys");
    try env.put("THIN_SSH_HOST_KEY", "/test/host key");
    try env.put("THIN_SSH_ALLOW_REMOTE_BIND", "1");
    try env.put("PATH", "/untrusted");
    try env.put("BASH_ENV", "/dev/null");
    for ([_][]const u8{ "OPENAI_API_KEY", "CUSTOM_PROVIDER_CANARY", "HTTPS_PROXY", "LD_LIBRARY_PATH", "THIN_SSH_UNKNOWN" }) |name|
        try env.put(name, "synthetic-canary");
    // Use the real Connection.run -> spawn -> /bin/bash path. Only the shell
    // itself can send readiness, after validating its own environment.
    const script = try a.dupe(u8,
        \\[[ $HOME == "$PWD" && $XDG_RUNTIME_DIR == '/test/runtime dir' && $TERM == xterm-256color ]] &&
        \\[[ $THIN_SSH_AUTHORIZED_KEYS == '/test/authorized keys' && $THIN_SSH_HOST_KEY == '/test/host key' && $THIN_SSH_ALLOW_REMOTE_BIND == 1 ]] &&
        \\[[ $PATH == /usr/bin:/bin && ! -v BASH_ENV && ! -v LD_LIBRARY_PATH && ! -v HTTPS_PROXY && ! -v OPENAI_API_KEY && ! -v CUSTOM_PROVIDER_CANARY && ! -v THIN_SSH_UNKNOWN ]] && printf R
    );
    defer a.free(script);
    const fd = std.c.open("/dev/null", .{ .CLOEXEC = true });
    try std.testing.expect(fd >= 0);
    var conn: Connection = .{ .allocator = a, .io = std.testing.io, .environ = &env, .fd = .init(fd), .script = script, .started_ms = 0 };
    conn.run();
    try std.testing.expectEqual(Connection.Auth.authenticated, conn.auth.load(.acquire));
    try std.testing.expect(!conn.failed);
    try std.testing.expectEqualStrings("synthetic-canary", env.get("OPENAI_API_KEY").?);
}

test "clean connection output failure does not poison session ownership" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const script = try a.dupe(u8, "printf invalid");
    defer a.free(script);
    const fd = std.c.open("/dev/null", .{ .CLOEXEC = true });
    try std.testing.expect(fd >= 0);
    var conn: Connection = .{
        .allocator = a,
        .io = std.testing.io,
        .environ = &env,
        .fd = .init(fd),
        .script = script,
        .started_ms = 0,
    };
    defer conn.releaseSocket();
    conn.run();
    try std.testing.expect(conn.done.load(.acquire));
    try std.testing.expectEqual(Connection.Auth.pending, conn.auth.load(.acquire));
    try std.testing.expect(!conn.failed);
    try std.testing.expectEqual(@as(c_int, -1), conn.fd.load(.acquire));
}
test "signed readiness is one byte once and removes the handshake deadline before PTY" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var listener: Listener = .{ .allocator = a, .io = std.testing.io, .environ = &env, .fd = -1, .script = &.{} };
    defer listener.connections.deinit(a);
    const now = std.Io.Clock.awake.now(std.testing.io).toMilliseconds();
    var signed: Connection = .{ .allocator = a, .io = std.testing.io, .environ = &env, .fd = .init(-1), .script = &.{}, .started_ms = now - Listener.ready_timeout_ms };
    var unsigned = signed;
    try listener.connections.appendSlice(a, &.{ &signed, &unsigned });
    try std.testing.expectError(error.InvalidSshReady, Connection.readyBytes(&unsigned, "RR"));
    try Connection.readyBytes(&signed, "R");
    try std.testing.expectError(error.InvalidSshReady, Connection.readyBytes(&signed, "R"));
    try listener.tick();
    try std.testing.expect(!signed.cancel.isRequested());
    try std.testing.expect(unsigned.cancel.isRequested());
    try std.testing.expectError(error.InvalidSshReady, Connection.readyBytes(&unsigned, "R"));
}

test "failed connection admission closes its socket without poisoning listener" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    // The first allocation reserves the list; the second allocates the job.
    for (0..2) |fail_index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        var listener: Listener = .{
            .allocator = failing.allocator(),
            .io = std.testing.io,
            .environ = &env,
            .fd = -1,
            .script = &.{},
        };
        defer listener.connections.deinit(failing.allocator());
        const fd = std.c.open("/dev/null", .{ .CLOEXEC = true });
        try std.testing.expect(fd >= 0);
        listener.admit(fd, 0);
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(@as(usize, 0), listener.connections.items.len);
        try std.testing.expect(!listener.poisoned);
        try std.testing.expectEqual(@as(c_int, -1), std.c.fcntl(fd, std.c.F.GETFD));
    }
}
