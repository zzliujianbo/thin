test "git review rejects malformed or mixed full object IDs, including non-first parents" {
    const h = "0123456789abcdef0123456789abcdef01234567";
    const raw = "commit " ++ h ++ "\ntree " ++ h ++ "\nparent " ++ h ++ "\nparent {s}\nauthor A <a@b> 0 +0000\ncommitter A <a@b> 0 +0000\n\n    x\n";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "abc", h ++ h[0..24], "G" ++ h[1..], h ++ " " }) |bad| {
        try std.testing.expectError(error.InvalidGitHistory, parse(a, try std.fmt.allocPrint(a, raw, .{bad})));
    }
    const valid = try std.fmt.allocPrint(a, raw, .{h});
    const repeated = try std.mem.join(a, "\x00", &@as([limit + 1][]const u8, @splat(valid)));
    try std.testing.expectError(error.InvalidGitHistory, parse(a, repeated));
}

test "git review reads one-line safe subjects, preserves scalar boundaries and accepts empty messages" {
    const h = "0123456789abcdef0123456789abcdef01234567";
    const header = "commit " ++ h ++ "\ntree " ++ h ++ "\nauthor A <a@b> 0 +0000\ncommitter A <a@b> 0 +0000\n";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = try parse(a, header ++ "\n    A\tB\x1b\xff\u{202e}\u{2028}中文\n    parent fake\n\x00" ++ header);
    try std.testing.expectEqualStrings("A B����中文", rows[0].subject);
    try std.testing.expectEqualStrings("1970-01-01", rows[0].date);
    try std.testing.expectEqualStrings("", rows[1].subject);
    const big: [159]u8 = @splat('x');
    const clipped = try parse(a, header ++ "\n    " ++ big ++ "中z\n");
    try std.testing.expectEqualStrings(&big, clipped[0].subject);
}

test "git review pipe EOF is not child exit and timeout reaps the owned PID" {
    const t = std.testing;
    // Both streams reach EOF before the child exits: EOF is immediate,
    // but a blocking Child.wait here would take 10 s instead of the 50 ms budget.
    const stdout = try std.Io.Dir.openFileAbsolute(t.io, "/dev/null", .{});
    const stderr = std.Io.Dir.openFileAbsolute(t.io, "/dev/null", .{}) catch |err| {
        stdout.close(t.io);
        return err;
    };
    var child = std.process.spawn(t.io, .{ .argv = &.{ "/bin/sleep", "10" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch |err| {
        stdout.close(t.io);
        stderr.close(t.io);
        return err;
    };
    child.stdout = stdout;
    child.stderr = stderr;
    try t.expectError(error.Timeout, collect(t.allocator, t.io, child, .fromNow(t.io, .{ .clock = .awake, .raw = .fromMilliseconds(50) })));
    try t.expectEqual(std.c.E.CHILD, std.posix.errno(std.c.waitpid(child.id.?, null, std.c.W.NOHANG)));
}

test "git review times out on an unresponsive local Git reader" {
    const C = struct {
        extern "c" fn mkfifoat(c_int, [*:0]const u8, c_uint) c_int;
    };
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, ".git/refs/heads");
    try tmp.dir.createDirPath(t.io, ".git/objects");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".git/HEAD", .data = "ref: refs/heads/unborn\n" });
    try t.expectEqual(@as(c_int, 0), C.mkfifoat(tmp.dir.handle, ".git/config", 0o600));
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const project = path[0..try tmp.dir.realPath(t.io, &path)];
    try t.expectError(error.Timeout, load(t.allocator, t.io, project));
}

test "git review discovers nested cwd and retains the physical parent of a shallow merge" {
    const t = std.testing;
    const io = t.io;
    const Fixture = struct {
        fn git(a: std.mem.Allocator, dir: std.Io.Dir, args: []const []const u8) ![]const u8 {
            const command = try std.mem.concat(a, []const u8, &.{ &.{"/usr/bin/git"}, args });
            var env = std.process.Environ.Map.init(a);
            try env.put("GIT_CONFIG_NOSYSTEM", "1");
            try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
            const r = try std.process.run(a, t.io, .{ .argv = command, .cwd = .{ .dir = dir }, .environ_map = &env, .stdout_limit = .limited(1024), .stderr_limit = .limited(8192) });
            if (!r.term.success()) return error.FixtureFailed;
            return std.mem.trimEnd(u8, r.stdout, "\n");
        }
        fn object(a: std.mem.Allocator, dir: std.Io.Dir, kind: []const u8, bytes: []const u8) ![]const u8 {
            try dir.writeFile(t.io, .{ .sub_path = "object", .data = bytes });
            return git(a, dir, &.{ "hash-object", "-t", kind, "-w", "object" });
        }
    };
    for ([_][]const u8{ "sha1", "sha256" }) |algorithm| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const dir = tmp.dir;
        try dir.createDirPath(io, "a/b ; literal");
        const project = try dir.realPathFileAlloc(io, "a/b ; literal", a);
        _ = try Fixture.git(a, dir, &.{ "init", "-q", "--template=", try std.mem.concat(a, u8, &.{ "--object-format=", algorithm }) });
        try t.expectError(error.EmptyGitHistory, load(a, io, project));
        _ = try Fixture.git(a, dir, &.{ "config", "log.showSignature", "true" });
        _ = try Fixture.git(a, dir, &.{ "config", "color.ui", "always" });
        const tree = try Fixture.object(a, dir, "tree", "");
        const tree_line = try std.fmt.allocPrint(a, "tree {s}\n", .{tree});
        const person = "author A <a@b> 1700000000 +0000\ncommitter A <a@b> 1700000000 +0000\n\n";
        const root = try Fixture.object(a, dir, "commit", try std.mem.concat(a, u8, &.{ tree_line, person, "root\n" }));
        const parent_line = try std.fmt.allocPrint(a, "parent {s}\n", .{root});
        const side = try Fixture.object(a, dir, "commit", try std.mem.concat(a, u8, &.{ tree_line, parent_line, person, "side\n" }));
        const merge = try Fixture.object(a, dir, "commit", try std.fmt.allocPrint(a, "{s}{s}parent {s}\n{s}merge\x1b\t中\n\nbody\n", .{ tree_line, parent_line, side, person }));
        const tip = try std.mem.concat(a, u8, &.{ merge, "\n" });
        try dir.writeFile(io, .{ .sub_path = ".git/HEAD", .data = tip });
        const all = try load(a, io, project);
        try t.expectEqual(@as(usize, 3), all.len);
        try t.expectEqualStrings(merge, all[0].id);
        try t.expectEqualStrings(root, all[0].parent.?);
        try t.expectEqualStrings("merge� 中", all[0].subject);
        try t.expectEqualStrings("2023-11-14", all[0].date);
        var found_root = false;
        for (all) |row| if (std.mem.eql(u8, row.id, root)) {
            found_root = row.parent == null;
        };
        try t.expect(found_root);

        try dir.writeFile(io, .{ .sub_path = ".git/shallow", .data = tip });
        try dir.deleteFile(io, try std.fmt.allocPrint(a, ".git/objects/{s}/{s}", .{ root[0..2], root[2..] }));
        const shallow = try load(a, io, project);
        try t.expectEqual(@as(usize, 1), shallow.len);
        try t.expectEqualStrings(merge, shallow[0].id);
        try t.expectEqualStrings(root, shallow[0].parent.?);

        // A single huge body is rejected, not returned as a partial history.
        const body = try a.alloc(u8, stdout_limit + 1);
        @memset(body, 'x');
        const huge = try Fixture.object(a, dir, "commit", try std.mem.concat(a, u8, &.{ tree_line, person, body, "\n" }));
        try dir.writeFile(io, .{ .sub_path = ".git/HEAD", .data = try std.mem.concat(a, u8, &.{ huge, "\n" }) });
        try t.expectError(error.StreamTooLong, load(a, io, project));
    }
}
