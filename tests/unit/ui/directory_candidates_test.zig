test "directory candidates preserve spellings and resolve against the selected project or explicit HOME" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "project/src/ui", "project/ 两 端 ", "project/.hidden", "project/~", "home/projects", "home/~nested/sub" }) |path|
        try tmp.dir.createDirPath(t.io, path);
    try tmp.dir.symLink(t.io, "../home/projects", "project/link", .{});
    try tmp.dir.symLink(t.io, "missing", "project/broken", .{});
    try tmp.dir.symLink(t.io, "loop", "project/loop", .{});
    try tmp.dir.writeFile(t.io, .{ .sub_path = "project/file", .data = "" });
    try tmp.dir.symLink(t.io, "file", "project/not-dir", .{});
    for ([_][]const u8{ "bad\tname", "bad\x7f", "bad\xff", "bad\u{202e}", "bad\u{200d}" }) |bad| {
        // Some filesystems (e.g. APFS) reject invalid UTF-8 at creation.
        var buf: [64]u8 = undefined;
        tmp.dir.createDir(t.io, try std.fmt.bufPrint(&buf, "project/{s}", .{bad}), .default_dir) catch |err| {
            if (!std.unicode.utf8ValidateSlice(bad) and @import("builtin").os.tag == .macos) continue;
            return err;
        };
    }
    var pbuf: [Dir.max_path_bytes]u8 = undefined;
    var hbuf: [Dir.max_path_bytes]u8 = undefined;
    const project = pbuf[0..try tmp.dir.realPathFile(t.io, "project", &pbuf)];
    const home = hbuf[0..try tmp.dir.realPathFile(t.io, "home", &hbuf)];
    try expectCandidates(project, home, "", &.{ " 两 端 ", "link", "src" });
    try expectCandidates(project, null, " 两", &.{" 两 端 "});
    try expectCandidates(project, home, ".", &.{ ".", ".hidden" });
    try expectCandidates(project, home, "..", &.{".."});
    try expectCandidates(project, home, "./~", &.{"./~"});
    try expectCandidates(project, home, "src/", &.{"src/ui"});
    try expectCandidates(project, home, "./src//u", &.{"./src//ui"});
    try expectCandidates(project, home, "../pr", &.{"../project"});
    try expectCandidates(project, home, "link/../pr", &.{"link/../projects"});
    try expectCandidates(project, home, "~", &.{"~"});
    try expectCandidates(project, home, "~/pr", &.{"~/projects"});
    try expectCandidates(project, home, "~//~nested/s", &.{"~//~nested/sub"});
    try expectCandidates(project, null, "~/", &.{});
    try expectCandidates(project, "relative", "~", &.{});
    try expectCandidates(project, home, "missing/../", &.{});
    try expectCandidates(project, home, "file/", &.{});
    const prefix = try std.fs.path.join(t.allocator, &.{ project, "sr" });
    defer t.allocator.free(prefix);
    const match = try std.fs.path.join(t.allocator, &.{ project, "src" });
    defer t.allocator.free(match);
    try expectCandidates(project, null, prefix, &.{match});
    try t.expectError(error.InvalidPath, list(t.allocator, t.io, ".", null, ""));
    try t.expectError(error.InvalidPath, list(t.allocator, t.io, project, null, "bad\x00"));
}

test "directory candidates cap the sorted result and still match a narrow prefix" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path: [Dir.max_path_bytes]u8 = undefined;
    const project = path[0..try tmp.dir.realPath(t.io, &path)];
    for (0..result_limit + 8) |i| {
        var buf: [8]u8 = undefined;
        try tmp.dir.createDir(t.io, try std.fmt.bufPrint(&buf, "d{d:0>3}", .{result_limit + 7 - i}), .default_dir);
    }
    const items = try list(t.allocator, t.io, project, null, "");
    defer free(t.allocator, items);
    try t.expectEqual(result_limit, items.len);
    for (items, 0..) |item, i| {
        var buf: [8]u8 = undefined;
        try t.expectEqualStrings(try std.fmt.bufPrint(&buf, "d{d:0>3}", .{i}), item);
    }
    try expectCandidates(project, null, "d071", &.{"d071"});
}

test "directory candidates check search permission on symlink targets" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(t.io, "target", .fromMode(0o700));
    const target = try tmp.dir.openDir(t.io, "target", .{ .iterate = true });
    defer target.close(t.io);
    defer target.setPermissions(t.io, .fromMode(0o700)) catch {};
    try tmp.dir.symLink(t.io, "target", "alias", .{});
    var path: [Dir.max_path_bytes]u8 = undefined;
    const project = path[0..try tmp.dir.realPath(t.io, &path)];
    try target.setPermissions(t.io, .fromMode(0o100));
    try expectCandidates(project, null, "a", &.{"alias"});
    try target.setPermissions(t.io, .fromMode(0o000));
    // A privileged test runner may still traverse a mode-000 directory.
    const traversable = if (tmp.dir.access(t.io, "target/.", .{ .execute = true })) true else |_| false;
    try expectCandidates(project, null, "a", if (traversable) &.{"alias"} else &.{});
}
