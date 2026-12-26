fn commandTestRoot(dir: std.Io.Dir) !fs.Root {
    var buffer: [4096]u8 = undefined;
    const n = try dir.realPath(std.testing.io, &buffer);
    return fs.Root.open(std.testing.allocator, std.testing.io, buffer[0..n]);
}

const ledger_id: ids.Id = @splat('a');
const ledger_leaf = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.commands";

fn expectCommands(root: *fs.Root, expected: []const Command) !void {
    const actual = try read(root, ledger_id, std.testing.allocator);
    defer std.testing.allocator.free(actual);
    try std.testing.expectEqualSlices(Command, expected, actual);
}

test "slash history missing read and invalid id do not create a namespace" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root = try commandTestRoot(tmp.dir);
    defer root.deinit();
    const bad: ids.Id = @splat('/');
    try std.testing.expectError(error.InvalidSessionID, append(&root, bad, .cd));
    try std.testing.expectError(error.InvalidSessionID, read(&root, bad, std.testing.allocator));
    try expectCommands(&root, &.{});
    try std.testing.expectError(error.FileNotFound, fs.openDirectory(root.dir.handle, ".thin"));
    const dir = try dirs.openCheckpointDirectory(&root);
    defer fs.closeFd(dir);
    try expectCommands(&root, &.{});
    try std.testing.expectError(error.FileNotFound, meta.statAt(dir, ledger_leaf, true));
}

test "slash history restores committed codes newest last and does not wait for another writer" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root = try commandTestRoot(tmp.dir);
    defer root.deinit();
    const wanted = [_]Command{ .settings, .review_git, .settings, .cd };
    for (wanted) |cmd| try append(&root, ledger_id, cmd);
    try expectCommands(&root, &wanted);
    const dir = try dirs.openExistingDirectory(&root);
    defer fs.closeFd(dir);
    const fd = fs.openAt(dir, ledger_leaf, .{ .NOFOLLOW = true }, 0);
    if (fd < 0) return fs.osError();
    defer fs.closeFd(fd);
    var raw: [8]u8 = undefined;
    const n = try fs.fileFromFd(fd).readPositionalAll(root.io, &raw, 0);
    try std.testing.expectEqualSlices(u8, &.{ 5, 2, 5, 11 }, raw[0..n]);
    try std.testing.expectEqual(@as(c_int, 0), fs.flock(fd, fs.LOCK.EX | fs.LOCK.NB));
    try std.testing.expectError(error.CommandHistoryBusy, append(&root, ledger_id, .retry));
    try std.testing.expectError(error.CommandHistoryBusy, read(&root, ledger_id, std.testing.allocator));
    try std.testing.expectEqual(@as(c_int, 0), fs.flock(fd, fs.LOCK.UN));
    try expectCommands(&root, &wanted);
}

test "slash history ignores invalid codes and reads only the bounded tail" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root = try commandTestRoot(tmp.dir);
    defer root.deinit();
    try append(&root, ledger_id, .usage);
    const dir = try dirs.openExistingDirectory(&root);
    defer fs.closeFd(dir);
    const fd = fs.openAt(dir, ledger_leaf, .{ .ACCMODE = .WRONLY, .NOFOLLOW = true }, 0);
    if (fd < 0) return fs.osError();
    defer fs.closeFd(fd);
    var bytes: [tail_limit - 1]u8 = @splat(255);
    bytes[0] = @backingInt(Command.model_refresh);
    bytes[4] = 0;
    try fs.fileFromFd(fd).writePositionalAll(root.io, &bytes, 1);
    try append(&root, ledger_id, .retry);
    try expectCommands(&root, &.{ .model_refresh, .retry });
}

test "slash history refuses symlinks hardlinks nonregular and nonprivate files without mutation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root = try commandTestRoot(tmp.dir);
    defer root.deinit();
    const dir = try dirs.openCheckpointDirectory(&root);
    defer fs.closeFd(dir);
    const other = fs.openAt(dir, "other", .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true }, 0o600);
    if (other < 0) return fs.osError();
    defer fs.closeFd(other);
    try fs.fileFromFd(other).writePositionalAll(root.io, "unchanged", 0);

    for (0..2) |i| {
        const rc = if (i == 0) std.c.symlinkat("other", dir, ledger_leaf) else std.c.linkat(dir, "other", dir, ledger_leaf, 0);
        try std.testing.expectEqual(@as(c_int, 0), rc);
        try std.testing.expectError(error.UnsafeCommandFile, append(&root, ledger_id, .login));
        try std.testing.expectError(error.UnsafeCommandFile, read(&root, ledger_id, std.testing.allocator));
        try std.testing.expectEqual(@as(c_int, 0), std.c.unlinkat(dir, ledger_leaf, 0));
    }
    var check: [16]u8 = undefined;
    const n = try fs.fileFromFd(other).readPositionalAll(root.io, &check, 0);
    try std.testing.expectEqualStrings("unchanged", check[0..n]);
    try std.testing.expectEqual(@as(c_int, 0), std.c.mkdirat(dir, ledger_leaf, 0o700));
    try std.testing.expectError(error.UnsafeCommandFile, append(&root, ledger_id, .login));
    try std.testing.expectEqual(@as(c_int, 0), std.c.unlinkat(dir, ledger_leaf, std.c.AT.REMOVEDIR));
    try std.testing.expectEqual(@as(c_int, 0), std.c.renameat(dir, "other", dir, ledger_leaf));
    try std.testing.expectEqual(@as(c_int, 0), std.c.fchmod(other, 0o644));
    try std.testing.expectError(error.UnsafeCommandFile, append(&root, ledger_id, .login));
    try std.testing.expectError(error.UnsafeCommandFile, read(&root, ledger_id, std.testing.allocator));
}

test "slash history codes map to fixed display labels" {
    for (std.enums.values(Command), [_][]const u8{ "/review", "/review git", "/usage", "/jobs", "/settings", "/login", "/model", "/model --refresh", "/new", "/resume", "/cd", "/compact", "/retry", "/agents", "/memory", "/todo", "/logout", "/help", "/rename" }) |cmd, text|
        try std.testing.expectEqualStrings(text, cmd.label());
}
