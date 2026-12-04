test "public grammar separates Unix-only and SSH daemon forms" {
    const plain = try parse(&.{"thin"});
    try std.testing.expectEqual(Mode.foreground, plain.mode);
    try std.testing.expect(plain.auto_refresh_models and !plain.continue_latest);
    for ([_][:0]const u8{ "--continue", "-c" }) |flag| {
        const options = try parse(&.{ "thin", flag });
        try std.testing.expect(options.continue_latest and options.mode.requiresTty());
        try std.testing.expectEqual(Mode.foreground, options.mode);
        for ([_][:0]const u8{ "--daemon", "--sessions", "--continue", "-c", "some-dir" }) |extra| {
            try std.testing.expectError(error.InvalidArguments, parse(&.{ "thin", flag, extra }));
            try std.testing.expectError(error.InvalidArguments, parse(&.{ "thin", extra, flag }));
        }
    }
    const sessions = try parse(&.{ "thin", "--sessions" });
    try std.testing.expectEqual(Mode.sessions, sessions.mode);
    try std.testing.expect(!sessions.mode.requiresTty());
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "thin", "--sessions", "--daemon" }));
    try std.testing.expectError(error.InvalidArguments, parse(&.{ "thin", "--daemon", "--sessions" }));
    const daemon = try parse(&.{ "thin", "--daemon" });
    try std.testing.expectEqual(Mode.daemon, daemon.mode);
    try std.testing.expect(plain.ssh_listen == null and daemon.ssh_listen == null);
    for ([_][:0]const u8{ "--help", "-h" }) |flag| {
        const options = try parse(&.{ "thin", flag });
        try std.testing.expectEqual(Mode.help, options.mode);
        try std.testing.expect(!options.mode.requiresTty());
    }
    for ([_][:0]const u8{ "127.0.0.1:2222", "[::1]:65535" }) |address| {
        const enabled = try parse(&.{ "thin", "--ssh-listen", address });
        try std.testing.expectEqual(Mode.daemon, enabled.mode);
        try std.testing.expectEqualStrings(address, enabled.ssh_listen.?);
    }
    for ([_][:0]const u8{ "", "127.0.0.1", "localhost:22", "::1:22", "[::1]", "[::1]:0", "127.0.0.1:65536", "127.0.0.1:+22", "127.0.0.1:2_2", "127.0.0.1:000022" }) |address|
        try std.testing.expectError(error.InvalidArguments, parse(&.{ "thin", "--ssh-listen", address }));

    const id = "0123456789abcdef0123456789abcdef";
    for ([_][]const [:0]const u8{
        &.{},                                     &.{ "thin", "" },                                         &.{ "thin", "prompt" },                                     &.{ "thin", "--" },
        &.{ "thin", "--help", "extra" },          &.{ "thin", "-h", "-c" },                                 &.{ "thin", "--version" },                                  &.{ "thin", "--print", "hello" },
        &.{ "thin", "-p", "hello" },              &.{ "thin", "--attach", id },                             &.{ "thin", "--takeover" },                                 &.{ "thin", "--connect" },
        &.{ "thin", "--restore-selection", id },  &.{ "thin", "--resume", id },                             &.{ "thin", "--daemon", "--ssh-listen", "127.0.0.1:2222" }, &.{ "thin", "--ssh-listen" },
        &.{ "thin", "--no-model-auto-refresh" },  &.{ "thin", "--daemon", "--no-model-auto-refresh" },      &.{ "thin", "--daemon", "--daemon" },                       &.{ "thin", "--daemon", "extra" },
        &.{ "thin", "--help", "--daemon" },       &.{ "thin", "--daemon", "--help" },                       &.{ "thin", "--worker-resume" },                            &.{ "thin", "--worker-restore-selection", id },
        &.{ "thin", "--daemon", "--ssh-listen" }, &.{ "thin", "--ssh-listen", "127.0.0.1:22", "--daemon" }, &.{ "thin", "--ssh-listen", "127.0.0.1:22", "extra" },
    }) |args| try std.testing.expectError(error.InvalidArguments, parse(args));
}

test "private worker layouts match spawner positional arguments" {
    const id = "0123456789abcdef0123456789abcdef";
    const old = "fedcba9876543210fedcba9876543210";
    const socket = "/run/user/1000/thin/worker.sock";
    const fresh = try parse(&.{ "thin", "--internal-worker", socket, id, "daemon" });
    try std.testing.expectEqual(Mode.worker, fresh.mode);
    try std.testing.expectEqual(WorkerOwner.daemon, fresh.worker_owner);
    try std.testing.expectEqualStrings(socket, fresh.worker_endpoint.?);
    try std.testing.expectEqualStrings(id, &fresh.worker_session.?);
    try std.testing.expect(fresh.auto_refresh_models and !fresh.worker_resume and fresh.worker_restore_selection == null);
    const resumed = try parse(&.{ "thin", "--internal-worker", socket, id, "foreground", "--worker-resume", "--no-model-auto-refresh" });
    try std.testing.expectEqual(WorkerOwner.foreground, resumed.worker_owner);
    try std.testing.expect(resumed.worker_resume and !resumed.auto_refresh_models);
    const restored = try parse(&.{ "thin", "--internal-worker", socket, id, "foreground", "--worker-restore-selection", old });
    try std.testing.expectEqualStrings(old, &restored.worker_restore_selection.?);

    for ([_][]const [:0]const u8{
        &.{ "thin", "--internal-worker" },
        &.{ "thin", "--internal-worker", "relative", id, "daemon" },
        &.{ "thin", "--internal-worker", socket, id, "other" },
        &.{ "thin", "--worker-resume", "--internal-worker", socket, id, "daemon" },
        &.{ "thin", "--internal-worker", socket, id, "daemon", "--worker-resume", "--worker-restore-selection", old },
        &.{ "thin", "--internal-worker", socket, id, "daemon", "--no-model-auto-refresh", "--worker-resume" },
        &.{ "thin", "--internal-worker", socket, id, "daemon", "--no-model-auto-refresh", "--no-model-auto-refresh" },
        &.{ "thin", "--internal-worker", socket, id, "daemon", "--restore-selection", old },
        &.{ "thin", "--internal-worker", socket, id, "daemon", "--daemon" },
    }) |args| try std.testing.expectError(error.InvalidArguments, parse(args));
    try std.testing.expectError(error.InvalidSessionID, parse(&.{ "thin", "--internal-worker", socket, "bad", "daemon" }));
    try std.testing.expectError(error.InvalidSessionID, parse(&.{ "thin", "--internal-worker", socket, id, "daemon", "--worker-restore-selection", "0123456789ABCDEF0123456789ABCDEF" }));
}

test "private SSH child requires an exact live-owner PID layout" {
    const child = try parse(&.{ "thin", "--internal-ssh", "1234" });
    try std.testing.expectEqual(Mode.ssh_view, child.mode);
    try std.testing.expectEqual(@as(?u32, 1234), child.ssh_owner);
    try std.testing.expect(child.ssh_listen == null and child.auto_refresh_models);
    try std.testing.expect(!(try parse(&.{ "thin", "--internal-ssh", "1234", "--no-model-auto-refresh" })).auto_refresh_models);
    const init_child = try parse(&.{ "thin", "--internal-ssh", "1" });
    try std.testing.expectEqual(@as(?u32, 1), init_child.ssh_owner);
    for ([_][:0]const u8{ "", "0", "-8", "+2", "1_23", "2147483648" }) |bad|
        try std.testing.expectError(error.InvalidArguments, parse(&.{ "thin", "--internal-ssh", bad }));
    for ([_][]const [:0]const u8{
        &.{ "thin", "--internal-ssh" },
        &.{ "thin", "--internal-ssh", "1234", "--daemon" },
        &.{ "thin", "--daemon", "--internal-ssh", "1234" },
    }) |args| try std.testing.expectError(error.InvalidArguments, parse(args));
}
