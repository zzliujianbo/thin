test "resume save classification waits for the worker result" {
    try classifySave(true, null);
    try std.testing.expectError(error.ResumeConflict, classifySave(true, error.ResumeConflict));
    try std.testing.expectError(error.Canceled, classifySave(true, error.Canceled));
    try std.testing.expectError(error.ResumeSaveTimeout, classifySave(false, null));
    try std.testing.expectError(error.ResumeSaveTimeout, classifySave(false, error.ResumeConflict));
}
test "snapshot verification notices changes even when EOF stays put" {
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    var lease = try Lease.create(&sandbox.root, test_id);
    defer lease.deinit();
    try lease.save(&sandbox.root, "same size");
    const snap = (try openSnapshot(&sandbox.root, lease.directory_fd, test_id)).?;
    defer fs.closeFd(snap.file.handle);
    try checkEnd(&sandbox.root, snap);
    const times = [2]std.c.timespec{ .{ .sec = 100, .nsec = 0 }, .{ .sec = 100, .nsec = 0 } };
    try std.testing.expectEqual(@as(c_int, 0), std.c.utimensat(lease.directory_fd, test_id ++ ".session", &times, 0));
    try std.testing.expectError(error.FileChanged, checkEnd(&sandbox.root, snap));
}

test "resume listing is read only sorted and ignores invalid entries" {
    const a = std.testing.allocator;
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    const empty = try list(&sandbox.root, a);
    defer a.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
    try std.testing.expectError(error.FileNotFound, fs.openDirectory(sandbox.root.dir.handle, ".thin"));

    const second: ids.Id = "fedcba9876543210fedcba9876543210".*;
    var first_lease = try Lease.create(&sandbox.root, test_id);
    defer first_lease.deinit();
    try first_lease.save(&sandbox.root, "first");
    var second_lease = try Lease.create(&sandbox.root, second);
    defer second_lease.deinit();
    try second_lease.save(&sandbox.root, "second");
    const dir = first_lease.directory_fd;
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlinkat("0123456789abcdef0123456789abcdef.session", dir, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.session"));
    try std.testing.expectEqual(@as(c_int, 0), std.c.mkdirat(dir, "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.session", 0o700));
    try std.testing.expectEqual(@as(c_int, 0), mkfifoat(dir, "cccccccccccccccccccccccccccccccc.session", 0o600));
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlinkat("missing", dir, "dddddddddddddddddddddddddddddddd.session"));
    const equal_times = [2]std.c.timespec{ .{ .sec = 100, .nsec = 0 }, .{ .sec = 100, .nsec = 0 } };
    try std.testing.expectEqual(@as(c_int, 0), std.c.utimensat(dir, test_id ++ ".session", &equal_times, 0));
    try std.testing.expectEqual(@as(c_int, 0), std.c.utimensat(dir, second ++ ".session", &equal_times, 0));
    const unreadable = fs.openAt(dir, test_id ++ ".session", .{ .NOFOLLOW = true, .CLOEXEC = true }, 0);
    if (unreadable < 0) return fs.osError();
    defer fs.closeFd(unreadable);
    try std.testing.expectEqual(@as(c_int, 0), std.c.fchmod(unreadable, 0));
    const junk = fs.openAt(dir, "INVALID.session", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, 0o600);
    if (junk < 0) return fs.osError();
    fs.closeFd(junk);
    const result = try list(&sandbox.root, a);
    defer a.free(result);
    try std.testing.expectEqual(@as(usize, 2), result.len);
    try std.testing.expectEqual(@as(i64, 100_000), result[0].modified_ms);
    try std.testing.expectEqual(result[0].modified_ms, result[1].modified_ms);
    try std.testing.expectEqualSlices(u8, &test_id, &result[0].id);
    try std.testing.expectEqualSlices(u8, &second, &result[1].id);
    const later_times = [2]std.c.timespec{ .{ .sec = 200, .nsec = 0 }, .{ .sec = 200, .nsec = 0 } };
    try std.testing.expectEqual(@as(c_int, 0), std.c.utimensat(dir, second ++ ".session", &later_times, 0));
    const later = try list(&sandbox.root, a);
    defer a.free(later);
    try std.testing.expectEqual(@as(usize, 2), later.len);
    try std.testing.expectEqualSlices(u8, &second, &later[0].id);
    try std.testing.expectEqual(@as(i64, 200_000), later[0].modified_ms);
    try std.testing.expectEqualSlices(u8, &test_id, &later[1].id);
}
test "latest ignores missing namespaces and anything but nonempty project checkpoints" {
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    try sandbox.tmp.dir.createDirPath(sandbox.root.io, "nested/.thin/sessions");
    try sandbox.tmp.dir.writeFile(sandbox.root.io, .{ .sub_path = "nested/.thin/sessions/" ++ test_id ++ ".session", .data = "nested" });
    try std.testing.expectEqual(@as(?ids.Id, null), try latest(&sandbox.root));
    try std.testing.expectError(error.FileNotFound, sandbox.tmp.dir.statFile(sandbox.root.io, ".thin", .{}));
    try sandbox.tmp.dir.createDir(sandbox.root.io, ".thin", .fromMode(0o700));
    try std.testing.expectEqual(@as(?ids.Id, null), try latest(&sandbox.root));
    try std.testing.expectError(error.FileNotFound, sandbox.tmp.dir.statFile(sandbox.root.io, ".thin/sessions", .{}));

    const fd = try logs.openCheckpointDirectory(&sandbox.root);
    defer fs.closeFd(fd);
    const dir: std.Io.Dir = .{ .handle = fd };
    try dir.writeFile(sandbox.root.io, .{ .sub_path = test_id ++ ".session", .data = "" });
    for ([_][]const u8{ test_id ++ ".title", test_id ++ "0.session", test_id[0..31] ++ ".session", "G" ++ test_id[1..] ++ ".session" }) |invalid| {
        try dir.writeFile(sandbox.root.io, .{ .sub_path = invalid, .data = "not a checkpoint" });
    }
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlinkat(test_id ++ ".title", fd, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.session"));
    try std.testing.expectEqual(@as(c_int, 0), std.c.mkdirat(fd, "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.session", 0o700));
    try std.testing.expectEqual(@as(c_int, 0), mkfifoat(fd, "cccccccccccccccccccccccccccccccc.session", 0o600));
    try std.testing.expectEqual(@as(?ids.Id, null), try latest(&sandbox.root));
}

test "latest uses nanosecond mtime before lexical ID while picker keeps millisecond ordering" {
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    const fd = try logs.openCheckpointDirectory(&sandbox.root);
    defer fs.closeFd(fd);
    const dir: std.Io.Dir = .{ .handle = fd };
    const second: ids.Id = "fedcba9876543210fedcba9876543210".*;
    try dir.writeFile(sandbox.root.io, .{ .sub_path = second ++ ".session", .data = "\xff" });
    try dir.writeFile(sandbox.root.io, .{ .sub_path = test_id ++ ".session", .data = "\x00" });
    const older = [2]std.c.timespec{ .{ .sec = 100, .nsec = 0 }, .{ .sec = 100, .nsec = 123_456 } };
    const newer = [2]std.c.timespec{ older[0], .{ .sec = 100, .nsec = 123_457 } };
    try std.testing.expectEqual(@as(c_int, 0), std.c.utimensat(fd, test_id ++ ".session", &older, 0));
    try std.testing.expectEqual(@as(c_int, 0), std.c.utimensat(fd, second ++ ".session", &newer, 0));
    try std.testing.expectEqual(@as(?ids.Id, second), try latest(&sandbox.root));
    const picker = try list(&sandbox.root, std.testing.allocator);
    defer std.testing.allocator.free(picker);
    try std.testing.expectEqual(test_id, picker[0].id);
    try std.testing.expectEqual(@as(c_int, 0), std.c.utimensat(fd, test_id ++ ".session", &newer, 0));
    try std.testing.expectEqual(@as(?ids.Id, test_id), try latest(&sandbox.root));
}

test "title sidecars are optional bounded and do not change checkpoint order" {
    const a = std.testing.allocator;
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    const second: ids.Id = "fedcba9876543210fedcba9876543210".*;
    var first = try Lease.create(&sandbox.root, test_id);
    defer first.deinit();
    try std.testing.expectError(error.ResumeNotFound, first.saveTitle(&sandbox.root, session_metadata.Title.fromText("early")));
    try std.testing.expectError(error.FileNotFound, sandbox.tmp.dir.statFile(sandbox.root.io, ".thin/sessions/" ++ test_id ++ ".title", .{}));
    try first.save(&sandbox.root, "one");
    var other = try Lease.create(&sandbox.root, second);
    defer other.deinit();
    try other.save(&sandbox.root, "two");
    const before = try list(&sandbox.root, a);
    defer a.free(before);
    try std.testing.expectEqualStrings("", first.getTitle(&sandbox.root).text());
    try first.saveTitle(&sandbox.root, session_metadata.Title.fromText("中文标题"));
    var reader = try Lease.open(&sandbox.root, test_id, false);
    defer reader.deinit();
    try std.testing.expectEqualStrings("中文标题", reader.getTitle(&sandbox.root).text());
    try std.testing.expectError(error.ResumeReadOnly, reader.saveTitle(&sandbox.root, session_metadata.Title.fromText("no")));
    try std.testing.expectEqualStrings("中文标题", first.getTitle(&sandbox.root).text());
    const after = try list(&sandbox.root, a);
    defer a.free(after);
    try std.testing.expectEqualSlices(u8, &before[0].id, &after[0].id);
    try std.testing.expectEqualSlices(u8, &before[1].id, &after[1].id);
    try std.testing.expectEqual(before[0].modified_ms, after[0].modified_ms);
    for (after) |item| {
        try std.testing.expectEqualStrings(if (std.mem.eql(u8, &item.id, &test_id)) "中文标题" else "", item.title.text());
    }
    try sandbox.tmp.dir.writeFile(sandbox.root.io, .{ .sub_path = ".thin/sessions/" ++ test_id ++ ".title", .data = "\xff" });
    try std.testing.expectEqualStrings("", reader.getTitle(&sandbox.root).text());
    const invalid = try list(&sandbox.root, a);
    defer a.free(invalid);
    for (invalid) |item| try std.testing.expectEqualStrings("", item.title.text());
    try sandbox.tmp.dir.deleteFile(sandbox.root.io, ".thin/sessions/" ++ test_id ++ ".title");
    const missing = try list(&sandbox.root, a);
    defer a.free(missing);
    for (missing) |item| try std.testing.expectEqualStrings("", item.title.text());
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlinkat("missing", first.directory_fd, test_id ++ ".title"));
    try std.testing.expectEqualStrings("", reader.getTitle(&sandbox.root).text());
}
test "resume store atomic private writes concurrent read-only view and interrupted owner" {
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    try std.testing.expectError(error.ResumeNotFound, Lease.open(&sandbox.root, test_id, false));
    try std.testing.expectError(error.FileNotFound, fs.openDirectory(sandbox.root.dir.handle, ".thin"));
    {
        var lease = try Lease.create(&sandbox.root, test_id);
        defer lease.deinit();
        try std.testing.expectEqual(@as(u64, 0), (try fs.fileFromFd(lease.lock_fd).stat(sandbox.root.io)).size);
        try lease.save(&sandbox.root, "fake authenticated bytes\x00\xff");
        try std.testing.expectEqual(@as(u64, 0), (try fs.fileFromFd(lease.lock_fd).stat(sandbox.root.io)).size);
        try std.testing.expectError(error.SessionInUse, Lease.open(&sandbox.root, test_id, true));
        var view = try Lease.open(&sandbox.root, test_id, false);
        defer view.deinit();
        const bytes = try view.load(&sandbox.root);
        defer sandbox.root.allocator.free(bytes);
        try std.testing.expectEqualStrings("fake authenticated bytes\x00\xff", bytes);
        try std.testing.expectError(error.ResumeReadOnly, view.save(&sandbox.root, "never"));
    }
    {
        var lease = try Lease.open(&sandbox.root, test_id, false);
        defer lease.deinit();
        const bytes = try lease.load(&sandbox.root);
        defer sandbox.root.allocator.free(bytes);
        try std.testing.expectEqualSlices(u8, "fake authenticated bytes\x00\xff", bytes);
        try std.testing.expect(!lease.writable);
        try std.testing.expectError(error.ResumeReadOnly, lease.save(&sandbox.root, "different"));
    }
    for ([_][]const u8{ ".session", ".resume-lock" }) |suffix| {
        const path = try std.fmt.allocPrint(sandbox.root.allocator, ".thin/sessions/{s}{s}", .{ test_id, suffix });
        defer sandbox.root.allocator.free(path);
        const stat = try sandbox.tmp.dir.statFile(sandbox.root.io, path, .{});
        try std.testing.expectEqual(@as(u32, 0o600), stat.permissions.toMode() & 0o777);
    }
    {
        var lease = try Lease.open(&sandbox.root, test_id, true);
        defer lease.deinit();
        try std.testing.expect(lease.writable);
        // Release ownership without a final save.
    }
    var recovered = try Lease.open(&sandbox.root, test_id, true);
    defer recovered.deinit();
    const recovered_bytes = try recovered.load(&sandbox.root);
    defer sandbox.root.allocator.free(recovered_bytes);
    try std.testing.expectEqualStrings("fake authenticated bytes\x00\xff", recovered_bytes);
}
test "multi-chunk overwrite checks the tail digest without allocating the old file" {
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    var lease = try Lease.create(&sandbox.root, test_id);
    defer lease.deinit();
    const blob = try std.testing.allocator.alloc(u8, 3 * 32 * 1024 + 7);
    defer std.testing.allocator.free(blob);
    @memset(blob, 'a');
    try lease.save(&sandbox.root, blob);
    // The old-file digest must not allocate, even on the success path.
    const original = sandbox.root.allocator;
    var scratch: [0]u8 = .{};
    var fixed = std.heap.FixedBufferAllocator.init(&scratch);
    sandbox.root.allocator = fixed.allocator();
    defer sandbox.root.allocator = original;
    try checkPrevious(&sandbox.root, lease.directory_fd, test_id, lease.expected);
    blob[blob.len - 1] = 'b';
    try sandbox.tmp.dir.writeFile(sandbox.root.io, .{ .sub_path = ".thin/sessions/" ++ test_id ++ ".session", .data = blob });
    try std.testing.expectError(error.ResumeConflict, lease.save(&sandbox.root, "replacement"));
}

test "resume store detects changed snapshot and refuses unsafe paths" {
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    var lease = try Lease.create(&sandbox.root, test_id);
    defer lease.deinit();
    try lease.save(&sandbox.root, "original");
    const path = ".thin/sessions/" ++ test_id ++ ".session";
    try sandbox.tmp.dir.writeFile(sandbox.root.io, .{ .sub_path = path, .data = "changed" });
    try std.testing.expectError(error.ResumeConflict, lease.save(&sandbox.root, "next"));
    const changed = try lease.load(&sandbox.root);
    defer sandbox.root.allocator.free(changed);
    try std.testing.expectEqualStrings("changed", changed);
    try lease.save(&sandbox.root, "next");
    try sandbox.tmp.dir.deleteFile(sandbox.root.io, path);
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlinkat("missing", lease.directory_fd, test_id ++ ".session"));
    if (lease.load(&sandbox.root)) |bytes| {
        sandbox.root.allocator.free(bytes);
        return error.AcceptedSymlink;
    } else |_| {}
    try sandbox.tmp.dir.deleteFile(sandbox.root.io, path);
    if (mkfifoat(lease.directory_fd, test_id ++ ".session", 0o600) != 0) return error.FixtureFailed;
    try std.testing.expectError(error.UnsafeResumeFile, lease.load(&sandbox.root));
}
test "resume store ignores arbitrary legacy markers and permission bits at load" {
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    {
        var lease = try Lease.create(&sandbox.root, test_id);
        defer lease.deinit();
        try lease.save(&sandbox.root, "complete JSON-shaped history");
        try fs.fileFromFd(lease.lock_fd).writePositionalAll(sandbox.root.io, "Aobsolete digest", 0);
        try std.testing.expectEqual(@as(c_int, 0), std.c.fchmod(lease.lock_fd, 0o644));
        const fd = fs.openAt(lease.directory_fd, test_id ++ ".session", .{ .NOFOLLOW = true, .CLOEXEC = true }, 0);
        if (fd < 0) return fs.osError();
        defer fs.closeFd(fd);
        try std.testing.expectEqual(@as(c_int, 0), std.c.fchmod(fd, 0o644));
    }
    var resumed = try Lease.open(&sandbox.root, test_id, true);
    defer resumed.deinit();
    for ([_][]const u8{ "Aobsolete digest", "Cwrong digest", "arbitrary marker" }) |marker| {
        try fs.fileFromFd(resumed.lock_fd).writePositionalAll(sandbox.root.io, marker, 0);
        const bytes = try resumed.load(&sandbox.root);
        defer sandbox.root.allocator.free(bytes);
        try std.testing.expectEqualStrings("complete JSON-shaped history", bytes);
    }
    try resumed.save(&sandbox.root, "next complete history");
    const updated = try resumed.load(&sandbox.root);
    defer sandbox.root.allocator.free(updated);
    try std.testing.expectEqualStrings("next complete history", updated);
    const stat = try sandbox.tmp.dir.statFile(sandbox.root.io, ".thin/sessions/" ++ test_id ++ ".session", .{});
    try std.testing.expectEqual(@as(u32, 0o600), stat.permissions.toMode() & 0o777);
}

test "touch marks a checkpoint as used without rewriting its bytes" {
    const a = std.testing.allocator;
    var sandbox = try TempProject.init();
    defer sandbox.deinit();
    const second: ids.Id = "fedcba9876543210fedcba9876543210".*;
    var first = try Lease.create(&sandbox.root, test_id);
    defer first.deinit();
    try first.save(&sandbox.root, "first-bytes");
    var other = try Lease.create(&sandbox.root, second);
    defer other.deinit();
    try other.save(&sandbox.root, "second-bytes");
    const older = [2]std.c.timespec{ .{ .sec = 10, .nsec = 0 }, .{ .sec = 10, .nsec = 0 } };
    const newer = [2]std.c.timespec{ .{ .sec = 20, .nsec = 0 }, .{ .sec = 20, .nsec = 0 } };
    try std.testing.expectEqual(@as(c_int, 0), std.c.utimensat(first.directory_fd, test_id ++ ".session", &older, 0));
    try std.testing.expectEqual(@as(c_int, 0), std.c.utimensat(first.directory_fd, second ++ ".session", &newer, 0));
    const before = try list(&sandbox.root, a);
    defer a.free(before);
    try std.testing.expectEqualSlices(u8, &second, &before[0].id);

    // Use alone promotes the older checkpoint; content stays byte-identical.
    try touch(&sandbox.root, test_id);
    const after = try list(&sandbox.root, a);
    defer a.free(after);
    try std.testing.expectEqualSlices(u8, &test_id, &after[0].id);
    const bytes = try first.load(&sandbox.root);
    defer a.free(bytes);
    try std.testing.expectEqualStrings("first-bytes", bytes);

    // A missing checkpoint is not created by a use stamp.
    const missing: ids.Id = "00112233445566778899aabbccddeeff".*;
    try touch(&sandbox.root, missing);
    try std.testing.expect(fs.openAt(first.directory_fd, missing ++ ".session", .{ .NOFOLLOW = true, .CLOEXEC = true }, 0) < 0);
}
