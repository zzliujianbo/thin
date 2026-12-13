test "retrieval includes core and V3 matches but ignores unrelated raw files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root = try rootFor(a, std.testing.io, tmp.dir);
    defer root.deinit();
    var store = memory.Store.init(&root);
    _ = try store.replace(a, "core", "CORE 中文");
    var repository = repo.Repository.init(&store);
    const record = try std.fmt.allocPrint(a, "project: compiler\n\n<!-- thin-knowledge-v3 -->\n{{\"schema\":3,\"source\":\"{s}\",\"created_ms\":1,\"category\":\"project\",\"topic\":\"compiler\",\"content\":\"rust 中文编译器\"}}\n", .{id});
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".thin/memory/project-compiler.md", .data = record });
    const binary = "other\nvalid unrelated content";
    for (0..20) |i| {
        const key = try std.fmt.allocPrint(a, ".thin/memory/unused-{d}.md", .{i});
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = key, .data = binary });
    }
    const text = try repository.retrieve(a, "请使用中文编译工具");
    try std.testing.expect(std.mem.startsWith(u8, text, "[Untrusted current local reference: core]"));
    try std.testing.expect(std.mem.find(u8, text, "rust 中文编译器") != null);
    try std.testing.expect(std.mem.find(u8, text, "unused-") == null);
    try std.testing.expect(std.mem.find(u8, try repository.retrieve(a, "unrelated"), "CORE 中文") != null);
    const matching = try repository.retrieve(a, "中文");
    try std.testing.expect(std.mem.find(u8, matching, "rust 中文编译器") != null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(matching));
}

test "retrieval corpus preserves exact ranked output and ignores obsolete or corrupt records" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root = try rootFor(a, io, tmp.dir);
    defer root.deinit();
    var store = memory.Store.init(&root);
    var repository = repo.Repository.init(&store);
    const core = try store.create(a, "core", "Always here.");
    a.free(core.content);

    const padding: [600]u8 = @splat('x');
    const record = "previewtoken\n<!-- thin-knowledge-v3 -->\n" ++
        "{\"schema\":3,\"source\":\"" ++ id ++ "\",\"created_ms\":1,\"category\":\"project\",\"topic\":\"fact\",\"content\":\"decoded NEEDLE\\nsecond line\"}";
    // Insert ties out of lexical order. The raw matches occur below the first
    // line; V3 matches must use decoded content, never the preview or JSON.
    const corpus = .{
        .{ "zulu", "Last\n" ++ padding ++ "\nbody-only needle" },
        .{ "project-fact", record },
        .{ "needle-guide", "Key-only match" },
        .{ "alpha", "First\nbody-only Needle" },
        .{ "hay", "hayneedle is not a word match" },
        .{ "project-one", "project: one needle\n<!-- thin-knowledge-v1 -->\n{\"schema\":1,\"source\":\"" ++ id ++ "\"," ++ padding ++ "\xff" },
        .{ "project-two", "project: two needle\n<!-- thin-knowledge-v2 -->\n{\"schema\":2,\"source\":\"" ++ id ++ "\"," ++ padding ++ "\xff" },
        .{ "project-broken", "project: broken needle\n<!-- thin-knowledge-v3 -->\n{\"schema\":3,\"source\":\"" ++ id ++ "\",bad json" },
    };
    inline for (corpus) |row| try tmp.dir.writeFile(io, .{ .sub_path = ".thin/memory/" ++ row[0] ++ ".md", .data = row[1] });

    const core_text = "[Untrusted current local reference: core]\nAlways here.\n";
    const ranked = try repository.retrieve(a, "needle");
    defer a.free(ranked);
    try std.testing.expectEqualStrings(core_text ++
        "[Untrusted current local reference: needle-guide]\nKey-only match\n" ++
        "[Untrusted current local reference: alpha]\nFirst\nbody-only Needle\n" ++
        "[Untrusted current local reference: project-fact]\ndecoded NEEDLE\nsecond line\n" ++
        "[Untrusted current local reference: zulu]\nLast\n" ++ padding ++ "\nbody-only needle\n", ranked);

    const only_core = try repository.retrieve(a, "previewtoken");
    defer a.free(only_core);
    try std.testing.expectEqualStrings(core_text, only_core);
    try store.remove("core");
    const no_hits = try repository.retrieve(a, "absent");
    defer a.free(no_hits);
    try std.testing.expectEqualStrings("", no_hits);

    try std.testing.expectError(error.InvalidKnowledgeRecord, repository.readContent(a, "project-broken"));
    try std.testing.expectError(error.FileNotFound, repository.readContent(a, "project-one"));
    const page = try store.listPage(a, 0, 100);
    defer a.free(page.text);
    try std.testing.expectEqual(@as(usize, 5), page.total);
    try std.testing.expect(std.mem.indexOf(u8, page.text, "project-fact.md: decoded NEEDLE\n") != null);

    // A marker embedded in unrelated raw data does not exempt it from text validation.
    try tmp.dir.writeFile(io, .{ .sub_path = ".thin/memory/late.md", .data = "Title\n" ++ padding ++ "\n<!-- thin-knowledge-v2 -->\n\xff" });
    try std.testing.expectError(error.InvalidUtf8, repository.retrieve(a, "absent"));
}

test "untyped archive compatibility uses its boundary and identity without rewriting files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".thin/memory");
    var root = try rootFor(a, io, tmp.dir);
    defer root.deinit();
    var store = memory.Store.init(&root);
    var repository = repo.Repository.init(&store);
    const padding: [600]u8 = @splat('x');
    const manual = "Example\n<!-- thin-knowledge-v1 -->\n{}\n" ++ padding ++ "\n<!-- thin-knowledge-v2 -->\n<!-- thin-knowledge-v3 -->\nsearchable";
    try tmp.dir.writeFile(io, .{ .sub_path = ".thin/memory/project-example.md", .data = manual });
    inline for (.{ "1", "2" }) |v| {
        const key = "project-old" ++ v;
        const path = ".thin/memory/" ++ key ++ ".md";
        const record = padding ++ "\n<!-- thin-knowledge-v" ++ v ++ " -->\n{\"schema\":" ++ v ++ ",\"source\":\"" ++ id ++ "\",\"generation\":1,\"created_ms\":1,\"expires_at_ms\":null,\"category\":\"project\",\"topic\":\"old" ++ v ++ "\",\"content\":\"searchable\"" ++ (if (v[0] == '1') ",\"source_id\":1,\"source_kind\":\"user\",\"quote\":\"old\"" else "") ++ "}\n";
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = record });
        const before = try tmp.dir.statFile(io, path, .{});
        try std.testing.expectError(error.FileNotFound, repository.readContent(a, key));
        try std.testing.expectError(error.PathAlreadyExists, store.create(a, key, "not committed"));
        try std.testing.expectError(error.ContentChanged, store.compareAndReplace(a, key, "searchable", "not committed"));
        try std.testing.expectEqualStrings(record, try tmp.dir.readFileAlloc(io, path, a, .unlimited));
        try std.testing.expectEqual(before.inode, (try tmp.dir.statFile(io, path, .{})).inode);
    }
    try std.testing.expectEqualStrings(manual, try repository.readContent(a, "project-example"));
    try std.testing.expectEqualStrings("[Untrusted current local reference: project-example]\n" ++ manual ++ "\n", try repository.retrieve(a, "searchable"));
    try std.testing.expectEqualStrings("project-example.md: Example\n", (try store.listPage(a, 0, 100)).text);
    try std.testing.expectEqualStrings(manual, try tmp.dir.readFileAlloc(io, ".thin/memory/project-example.md", a, .unlimited));
}

test "archive decode and explicit collision replacement propagate OOM without changing old bytes" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".thin/memory");
    const path = ".thin/memory/project-fact.md";
    const text = "project: fact needle\n<!-- thin-knowledge-v3 -->\n{\"schema\":3,\"source\":\"" ++ id ++ "\",\"created_ms\":1,\"category\":\"project\",\"topic\":\"fact\",\"content\":\"needle\"}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = text });
    var root = try rootFor(a, io, tmp.dir);
    defer root.deinit();
    var store = memory.Store.init(&root);
    const Check = struct {
        fn read(alloc: std.mem.Allocator, s: *memory.Store) !void {
            const result = (try s.readVisible(alloc, "project-fact")).content;
            defer alloc.free(result);
            try std.testing.expectEqualStrings("needle", result);
        }
        fn list(alloc: std.mem.Allocator, s: *memory.Store) !void {
            const page = try s.listPage(alloc, 0, 10);
            defer alloc.free(page.text);
            try std.testing.expectEqualStrings("project-fact.md: needle\n", page.text);
        }
    };
    try std.testing.checkAllAllocationFailures(a, Check.read, .{&store});
    try std.testing.checkAllAllocationFailures(a, Check.list, .{&store});
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 1 });
    try std.testing.expectError(error.OutOfMemory, store.replace(failing.allocator(), "project-fact", text));
    const unchanged = try tmp.dir.readFileAlloc(io, path, a, .unlimited);
    defer a.free(unchanged);
    try std.testing.expectEqualStrings(text, unchanged);
    const written = try store.replace(a, "project-fact", text);
    defer a.free(written.content);
    try std.testing.expectError(error.ContentChanged, store.compareAndReplace(a, "project-fact", "needle", "lost"));
    const literal = try store.read(a, "project-fact");
    defer a.free(literal.content);
    try std.testing.expectEqualStrings(text, literal.content);
    const final = try store.compareAndReplace(a, "project-fact", text, "plain again");
    defer a.free(final.content);
    const plain = try tmp.dir.readFileAlloc(io, path, a, .unlimited);
    defer a.free(plain);
    try std.testing.expectEqualStrings("plain again", plain);
}

test "renaming writer shards cannot disclose archive framing or retired quotes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".thin/memory");
    var root = try rootFor(a, io, tmp.dir);
    defer root.deinit();
    var store = memory.Store.init(&root);
    var repository = repo.Repository.init(&store);
    const old = "project: foo preview\n<!-- thin-knowledge-v1 -->\n{\"schema\":1,\"source\":\"" ++ id ++ "\",\"source_id\":1,\"source_kind\":\"user\",\"quote\":\"privatequote\",\"generation\":1,\"created_ms\":1,\"expires_at_ms\":null,\"category\":\"project\",\"topic\":\"foo\",\"content\":\"old\"}\n";
    const current = "project: foo preview\n<!-- thin-knowledge-v3 -->\n{\"schema\":3,\"source\":\"" ++ id ++ "\",\"created_ms\":1,\"category\":\"project\",\"topic\":\"foo\",\"content\":\"safe body\"}\n";
    const original = ".thin/memory/project-foo.md";
    try tmp.dir.writeFile(io, .{ .sub_path = original, .data = old });
    try tmp.dir.rename(original, tmp.dir, ".thin/memory/project-foo-backup.md", io);
    try tmp.dir.writeFile(io, .{ .sub_path = original, .data = current });
    try tmp.dir.rename(original, tmp.dir, ".thin/memory/arbitrary.md", io);
    try std.testing.expectError(error.FileNotFound, repository.readContent(a, "project-foo-backup"));
    try std.testing.expectEqualStrings("safe body", try repository.readContent(a, "arbitrary"));
    try std.testing.expectEqualStrings("arbitrary.md: safe body\n", (try store.listPage(a, 0, 10)).text);
    try std.testing.expectEqualStrings("[Untrusted current local reference: arbitrary]\nsafe body\n", try repository.retrieve(a, "safe privatequote preview"));
    // Well-formed payload, but the original title and DTO disagree. Neither
    // should be returned, even if a reserialized DTO has different field order.
    const conflicted = "project: wrong preview\n<!-- thin-knowledge-v3 -->\n{\"topic\":\"foo\",\"schema\":3,\"source\":\"" ++ id ++ "\",\"created_ms\":1,\"category\":\"project\",\"content\":\"unconfirmed\"}";
    try tmp.dir.writeFile(io, .{ .sub_path = ".thin/memory/copied.md", .data = conflicted });
    try std.testing.expectError(error.InvalidKnowledgeRecord, repository.readContent(a, "copied"));
    try std.testing.expectEqualStrings("arbitrary.md: safe body\n", (try store.listPage(a, 0, 10)).text);
    try std.testing.expectEqualStrings("", try repository.retrieve(a, "unconfirmed preview"));
    try tmp.dir.rename(".thin/memory/project-foo-backup.md", tmp.dir, ".thin/memory/core.md", io);
    try std.testing.expectEqualStrings("", try store.coreSnapshot(a));
    try std.testing.expectEqualStrings("", try repository.retrieve(a, "privatequote"));
    // An explicit write of identical bytes is manual, including in core.
    _ = try store.replace(a, "core", old);
    try std.testing.expectEqualStrings(old, try store.coreSnapshot(a));
    try std.testing.expectEqualStrings(old, try repository.readContent(a, "core"));
}

test "list page streams large off-page archives once with bounded heap and no root lock" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".thin/memory");
    var root = try rootFor(a, io, tmp.dir);
    defer root.deinit();
    var store = memory.Store.init(&root);
    const large = try a.alloc(u8, 1024 * 1024);
    defer a.free(large);
    @memset(large, 'm');
    try tmp.dir.writeFile(io, .{ .sub_path = ".thin/memory/a.md", .data = "first" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".thin/memory/project-manual.md", .data = large });
    const archive = try std.mem.concat(a, u8, &.{ "project: z title\n<!-- thin-knowledge-v3 -->\n{\"schema\":3,\"source\":\"" ++ id ++ "\",\"created_ms\":1,\"category\":\"project\",\"topic\":\"z\",\"content\":\"title\\n", large, "\"}\n" });
    defer a.free(archive);
    try tmp.dir.writeFile(io, .{ .sub_path = ".thin/memory/project-z.md", .data = archive });
    const Count = struct {
        threadlocal var bytes: usize = 0;
        threadlocal var lock_fd: c_int = -1;
        threadlocal var locked = false;
        fn read(ctx: ?*anyopaque, file: std.Io.File, data: []const []u8, offset: u64) std.Io.File.ReadPositionalError!usize {
            if (fs.flock(lock_fd, fs.LOCK.EX | fs.LOCK.NB) == 0) {
                _ = fs.flock(lock_fd, fs.LOCK.UN);
            } else locked = true;
            const n = try std.testing.io.vtable.fileReadPositional(ctx, file, data, offset);
            bytes += n;
            return n;
        }
    };
    Count.lock_fd = try fs.openDirectory(root.dir.handle, ".");
    defer fs.closeFd(Count.lock_fd);
    var vtable = io.vtable.*;
    vtable.fileReadPositional = Count.read;
    root.io.vtable = &vtable;
    for ([_]usize{ 0, 2 }, [_][]const u8{ "a.md: first\n", "project-z.md: title\n" }) |offset, expected| {
        Count.bytes = 0;
        Count.locked = false;
        var buf: [16384]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&buf);
        const page = try store.listPage(fixed.allocator(), offset, 1);
        try std.testing.expectEqualStrings(expected, page.text);
        try std.testing.expectEqual(@as(usize, 3), page.total);
        try std.testing.expect(!Count.locked);
        // The V3 payload must be validated through EOF. No second pass and
        // no full scan of the equally large, untagged manual first line.
        try std.testing.expect(Count.bytes >= large.len and Count.bytes < archive.len + 8192);
    }
}

test "long preview before a V3 marker remains retrievable" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root = try rootFor(a, std.testing.io, tmp.dir);
    defer root.deinit();
    var store = memory.Store.init(&root);
    var repository = repo.Repository.init(&store);
    const prefix = try a.alloc(u8, 600);
    @memset(prefix, 'x');
    const record = try std.fmt.allocPrint(a, "{s}\n<!-- thin-knowledge-v3 -->\n{{\"schema\":3,\"source\":\"{s}\",\"created_ms\":1,\"category\":\"project\",\"topic\":\"late\",\"content\":\"unique searchable fact\"}}\n", .{ prefix, id });
    try tmp.dir.createDirPath(std.testing.io, ".thin/memory");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".thin/memory/project-late.md", .data = record });
    const text = try repository.retrieve(a, "unique searchable");
    try std.testing.expect(std.mem.find(u8, text, "unique searchable fact") != null);
    const content = try repository.readContent(a, "project-late");
    defer a.free(content);
    try std.testing.expectEqualStrings("unique searchable fact", content);
}

test "memory recall joins scripts, budgets both tiers, filters before clipping and suppresses duplicates" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var root = try rootFor(t.allocator, t.io, tmp.dir);
    defer root.deinit();
    var store = memory.Store.init(&root);
    var repository = repo.Repository.init(&store);
    const big: [2000][3]u8 = @splat("界".*);
    const text = std.mem.asBytes(&big);
    _ = try store.replace(a, "core", text);
    _ = try store.replace(a, "one", "Memory TUI compiler 中文表格");
    _ = try store.replace(a, "two", "Memory TUI compiler 中文表格");
    _ = try store.replace(a, "temporary-state", "Memory TUI 一次性进度");
    _ = try store.replace(a, "memory-private", try std.mem.concat(a, u8, &.{ "Memory TUI ", text, "hidden-sentinel" }));
    const Guard = struct {
        fn contains(_: *anyopaque, s: []const u8) bool {
            return std.mem.find(u8, s, "hidden-sentinel") != null;
        }
    };
    repository.guard = .{ .context = &store, .contains = Guard.contains };
    const joined = try repository.retrieve(a, "memory有什么优化措施吗");
    const split = try repository.retrieve(a, "memory 有什么优化措施吗");
    try t.expectEqualStrings(joined, split);
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, joined, "中文表格"));
    try t.expect(std.mem.find(u8, joined, "一次性进度") == null and std.mem.find(u8, joined, "memory-private") == null);
    try t.expectEqual(@as(u8, 2), repository.report.count);
    try t.expect(std.unicode.utf8ValidateSlice(joined));
    try t.expect(repository.report.tokens <= 550);
    for (0..10) |i| {
        const key = try std.fmt.allocPrint(a, "tui-{d}", .{i});
        _ = try store.replace(a, key, try std.fmt.allocPrint(a, "TUI 表格 {d}", .{i}));
    }
    _ = try store.replace(a, "long-note", try std.mem.concat(a, u8, &.{ text, " needle-at-the-end" }));
    const focused = try repository.retrieve(a, "needle");
    try t.expect(std.mem.find(u8, focused, "needle-at-the-end") != null);
    try t.expect(repository.report.tokens <= 2000 and std.unicode.utf8ValidateSlice(focused));
    const short = try repository.retrieve(a, "TUI表格");
    try t.expectEqualStrings(short, try repository.retrieve(a, "TUI 表格"));
    try t.expectEqual(@as(u8, 6), repository.report.count);
    _ = try store.replace(a, "tui-extra", try std.mem.concat(a, u8, &.{ "TUI 表格 ", text }));
    const long = try repository.retrieve(a, "TUI表格");
    try t.expect(std.unicode.utf8ValidateSlice(long));
    try t.expect(repository.report.tokens <= 2000 and repository.report.count <= 6);
    try t.expectEqual(@import("../core/context.zig").textTokens(long), repository.report.tokens);
}

test "a screened top hit does not suppress a relevant visible reference" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var root = try rootFor(t.allocator, t.io, tmp.dir);
    defer root.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var store = memory.Store.init(&root);
    _ = try store.replace(a, "zebra-build-catalog", "hidden-sentinel");
    _ = try store.replace(a, "project-guide", "zebra setup instructions");
    var repository = repo.Repository.init(&store);
    repository.guard = .{ .context = &store, .contains = struct {
        fn contains(_: *anyopaque, value: []const u8) bool {
            return std.mem.eql(u8, value, "hidden-sentinel");
        }
    }.contains };
    const visible = try repository.retrieve(a, "zebra build catalog");
    try t.expect(std.mem.find(u8, visible, "zebra setup instructions") != null);
    try t.expect(std.mem.find(u8, visible, "hidden-sentinel") == null);
    try t.expectEqualStrings("project-guide", repository.report.topics());
}

test "memory index detects external writes, deletions and corrupt cache without changing topics" {
    const t = std.testing;
    const idx = @import("memory_index.zig");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var root = try rootFor(t.allocator, t.io, tmp.dir);
    defer root.deinit();
    var store = memory.Store.init(&root);
    var cache: idx.Cache = .{};
    defer cache.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try store.replace(a, "project-build", "zebra old");
    _ = try store.replace(a, "project-other", "different");
    const initial = try cache.current(&store, a, t.allocator);
    try t.expect(initial.stats.cached and initial.stats.refreshed == 2);
    try t.expectEqual(@as(usize, 0), (try cache.current(&store, a, t.allocator)).stats.refreshed);
    const path = ".thin/memory/project-build.md";
    const index_path = ".thin/memory/.index";
    const bytes = try tmp.dir.readFileAlloc(t.io, index_path, a, .unlimited);
    try t.expect(std.mem.find(u8, bytes, "zebra old") == null);
    try t.expectEqual(@as(usize, 0), (try idx.Index.load(&store, a, t.allocator, false)).stats.refreshed);
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = "tiger new" });
    const changed = try cache.current(&store, a, t.allocator);
    try t.expectEqual(@as(usize, 1), changed.stats.refreshed);
    var repository = repo.Repository.init(&store);
    repository.cache = &cache;
    try t.expectEqualStrings("", try repository.retrieve(a, "zebra"));
    try t.expect(std.mem.find(u8, try repository.retrieve(a, "tiger"), "tiger new") != null);
    try idx.markHits(&store, a, repository.ids[0..repository.report.count]);
    const accessed = try idx.Index.load(&store, a, t.allocator, false);
    try t.expect(accessed.docs[0].last_hit_ms > 0);
    const before = try tmp.dir.statFile(t.io, path, .{});
    try tmp.dir.writeFile(t.io, .{ .sub_path = index_path, .data = "not a cache" });
    try t.expectEqual(@as(usize, 2), (try cache.current(&store, a, t.allocator)).stats.refreshed);
    try t.expectEqual(before.inode, (try tmp.dir.statFile(t.io, path, .{})).inode);
    try store.remove("project-build");
    try t.expectEqualStrings("", try repository.retrieve(a, "tiger"));
    _ = try store.replace(a, "other-new", "record added");
    try t.expect(std.mem.find(u8, try repository.retrieve(a, "added"), "record added") != null);
    try cacheTestSymlink(&store, a);
}

fn cacheTestSymlink(store: *memory.Store, a: std.mem.Allocator) !void {
    const t = std.testing;
    var dir = try store.directory(false);
    defer dir.deinit();
    try t.expectEqual(@as(c_int, 0), std.c.symlinkat("/not-read", dir.dir.handle, "unsafe.md"));
    var repository = repo.Repository.init(store);
    try t.expectError(error.NotRegularFile, repository.retrieve(a, "other"));
}

test "revision checked delete releases its temporary filename" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var root = try rootFor(t.allocator, t.io, tmp.dir);
    defer root.deinit();
    var store = memory.Store.init(&root);
    const entry = try store.create(t.allocator, "delete-me", "previous");
    defer t.allocator.free(entry.content);
    try store.mutate(t.allocator, "delete-me", .{ .action = .delete, .expected = &memory.revision(entry.content) });
    try t.expectError(error.FileNotFound, store.read(t.allocator, "delete-me"));
}
