const OutputTestGuard = struct {
    needle: []const u8 = "synthetic-needle",
    calls: usize = 0,
    revision: std.atomic.Value(u64) = .init(0),

    fn guard(self: *@This()) Guard {
        return .{ .context = self, .contains_fn = check, .revision = &self.revision, .generation = self.revision.load(.acquire) };
    }
    fn check(ctx: *anyopaque, bytes: []const u8) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        return std.mem.indexOf(u8, bytes, self.needle) != null;
    }
};

test "output store Darwin temp filename preserves every hex digit and the terminating NUL" {
    const id = try randomId(std.testing.io);
    const leaf = tempFileName(id);
    const bytes: [*]const u8 = &leaf;
    try std.testing.expectEqualSlices(u8, &id, bytes[0..id.len]);
    try std.testing.expectEqual(@as(u8, 0), bytes[id.len]);
}

test "credential registration during capture suppresses the reference" {
    var fixture: OutputTestGuard = .{};
    var revision = std.atomic.Value(u64).init(1);
    var guard = fixture.guard();
    guard.revision = &revision;
    guard.generation = 1;
    var capture: Capture = .{ .guard = guard };
    defer capture.deinit();
    capture.add(.stdout, "otherwise harmless");
    revision.store(2, .release);
    guard.generation = 2;
    var store: Store = .{};
    defer store.deinit();
    try std.testing.expect(store.save(std.testing.io, &capture, guard) == null);
}

test "output store read requires the issuing guard identity and live generation" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var g: OutputTestGuard = .{};
    var other: OutputTestGuard = .{};
    const issued = g.guard();
    var capture: Capture = .{ .guard = issued };
    defer capture.deinit();
    capture.add(.stdout, "clean");
    var store: Store = .{};
    defer store.deinit();
    const ref = store.save(io, &capture, issued) orelse return error.SaveFailed;
    var changed = issued;
    changed.context = &other;
    try std.testing.expectError(error.SensitiveOutput, store.read(io, a, &ref.id, .stdout, 0, 1, changed));
    changed = issued;
    changed.revision = &other.revision;
    try std.testing.expectError(error.SensitiveOutput, store.read(io, a, &ref.id, .stdout, 0, 1, changed));
    changed = issued;
    changed.contains_fn = struct {
        fn clean(_: *anyopaque, _: []const u8) bool {
            return false;
        }
    }.clean;
    try std.testing.expectError(error.SensitiveOutput, store.read(io, a, &ref.id, .stdout, 0, 1, changed));
    g.revision.store(1, .release);
    // Neither the stale snapshot nor a newly sampled guard can authorize this id.
    for ([_]Guard{ issued, g.guard() }) |guard| {
        try std.testing.expectError(error.SensitiveOutput, store.read(io, a, &ref.id, .stdout, 0, 1, guard));
    }
}

test "output store raw pages, range validation, anonymous close-on-exec fd and cold ownership" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var g: OutputTestGuard = .{};
    var capture: Capture = .{};
    defer capture.deinit();
    var store: Store = .{};
    defer store.deinit();
    var cold: Store = .{};
    defer cold.deinit();
    try std.testing.expect(store.save(io, &capture, g.guard()) == null);
    const body: [page_cap]u8 = @splat(0xff);
    capture.add(.stdout, &body);
    capture.add(.stderr, "err\x00");
    capture.add(.stdout, "tail");
    const ref = store.save(io, &capture, g.guard()) orelse return error.SaveFailed;
    const other = cold.save(io, &capture, g.guard()) orelse return error.SaveFailed;
    try std.testing.expect(!std.mem.eql(u8, &ref.id, &other.id));
    for (ref.id) |c| try std.testing.expect((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'));
    capture.deinit(); // File owns its bytes now.
    try std.testing.expectEqual(page_cap + 4, ref.stdout_bytes);
    try std.testing.expectEqual(4, ref.stderr_bytes);
    const fd = store.find(&ref.id).?.fd;
    const stat = try meta.statFd(fd);
    try std.testing.expectEqual(0, stat.nlink);
    try std.testing.expectEqual(ref.stdout_bytes + ref.stderr_bytes, stat.size);
    const flags = std.c.fcntl(fd, std.c.F.GETFD);
    try std.testing.expect(flags >= 0 and flags & std.c.FD_CLOEXEC != 0);
    const first = try store.read(io, a, &ref.id, .stdout, 0, std.math.maxInt(usize), g.guard());
    defer a.free(first.bytes);
    try std.testing.expectEqualSlices(u8, &body, first.bytes);
    try std.testing.expectEqual(ref.stdout_bytes, first.stored_bytes);
    try std.testing.expectEqual(@as(?usize, page_cap), first.next_offset);
    const last = try store.read(io, a, &ref.id, .stdout, first.next_offset.?, page_cap, g.guard());
    defer a.free(last.bytes);
    try std.testing.expectEqualSlices(u8, "tail", last.bytes);
    try std.testing.expect(last.next_offset == null);
    const err = try store.read(io, a, &ref.id, .stderr, 0, 8, g.guard());
    defer a.free(err.bytes);
    try std.testing.expectEqualSlices(u8, "err\x00", err.bytes);
    const eof = try store.read(io, a, &ref.id, .stderr, 4, 1, g.guard());
    defer a.free(eof.bytes);
    try std.testing.expect(eof.bytes.len == 0 and eof.next_offset == null);
    try std.testing.expectError(error.InvalidOffset, store.read(io, a, &ref.id, .stderr, std.math.maxInt(usize), 1, g.guard()));
    try std.testing.expectError(error.InvalidLimit, store.read(io, a, &ref.id, .stdout, 0, 0, g.guard()));
    try std.testing.expectError(error.OutputNotFound, store.read(io, a, "../../elsewhere", .stdout, 0, 1, g.guard()));
    try std.testing.expectError(error.OutputNotFound, cold.read(io, a, &ref.id, .stdout, 0, 1, g.guard()));
    store.deinit();
    try std.testing.expectEqual(@as(c_int, -1), std.c.fcntl(fd, std.c.F.GETFD));
    try std.testing.expectError(error.OutputNotFound, store.read(io, a, &ref.id, .stdout, 0, 1, g.guard()));
}

test "output store checks whole streams across chunks and pages before copying anything" {
    const io = std.testing.io;
    var g: OutputTestGuard = .{};
    var capture: Capture = .{};
    defer capture.deinit();
    var store: Store = .{};
    defer store.deinit();
    const pad: [page_cap - 3]u8 = @splat('x');
    capture.add(.stdout, &pad);
    capture.add(.stdout, "syn");
    capture.add(.stdout, "thetic-needle");
    capture.add(.stderr, "other stream");
    try std.testing.expect(store.save(io, &capture, g.guard()) == null);
    g.needle = "not present";
    const ref = store.save(io, &capture, g.guard()) orelse return error.SaveFailed;
    g.needle = "synthetic-needle";
    var buf: [16]u8 = @splat(17);
    var output = std.heap.FixedBufferAllocator.init(&buf);
    for ([_]Stream{ .stdout, .stderr }) |stream| {
        try std.testing.expectError(error.SensitiveOutput, store.read(io, output.allocator(), &ref.id, stream, 0, 1, g.guard()));
    }
    const untouched: [16]u8 = @splat(17);
    try std.testing.expectEqualSlices(u8, &untouched, &buf);
    g.needle = "other stream";
    try std.testing.expectError(error.SensitiveOutput, store.read(io, output.allocator(), &ref.id, .stdout, page_cap, 1, g.guard()));
    try std.testing.expect(store.save(io, &capture, g.guard()) == null);
}

test "output store 340 KiB raw streams have bounded evidence and independently readable 256 KiB prefixes" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var g: OutputTestGuard = .{};
    var capture: Capture = .{ .guard = g.guard() };
    defer capture.deinit();
    var store: Store = .{};
    defer store.deinit();
    const data = try a.alloc(u8, 340 * 1024);
    defer a.free(data);
    @memset(data, 'x');
    const mid = 149 * 1024;
    @memcpy(data[mid..][0..6], "middle");
    data[stream_cap - 1] = '!';
    capture.add(.stdout, data);
    @memset(data, 'y');
    // Even a one-byte feed spanning several tail windows scans by block.
    capture.add(.stderr, data[0..evidence_cap]);
    for (data[evidence_cap..]) |_| capture.add(.stderr, "y");
    const ref = store.save(io, &capture, g.guard()) orelse return error.SaveFailed;
    try std.testing.expect(g.calls < 20);
    var different: OutputTestGuard = .{ .needle = "other" };
    try std.testing.expect(store.save(io, &capture, different.guard()) == null); // Cannot recheck discarded windows.
    try std.testing.expectEqual(stream_cap, ref.stdout_bytes);
    try std.testing.expectEqual(stream_cap, ref.stderr_bytes);
    const st = try meta.statFd(store.find(&ref.id).?.fd);
    try std.testing.expectEqual(2 * evidence_cap, st.size);
    try std.testing.expect(st.size < 2 * data.len);
    const middle = try store.read(io, a, &ref.id, .stdout, mid, 6, g.guard());
    defer a.free(middle.bytes);
    try std.testing.expectEqualSlices(u8, "middle", middle.bytes);
    try std.testing.expectEqual(stream_cap, middle.stored_bytes);
    try std.testing.expectEqual(@as(?usize, mid + 6), middle.next_offset);
    for ([_]Stream{ .stdout, .stderr }, "!y") |stream, expected| {
        const last = try store.read(io, a, &ref.id, stream, stream_cap - 1, page_cap, g.guard());
        defer a.free(last.bytes);
        try std.testing.expectEqualSlices(u8, &.{expected}, last.bytes);
        try std.testing.expect(last.next_offset == null);
        const eof = try store.read(io, a, &ref.id, stream, stream_cap, 1, g.guard());
        defer a.free(eof.bytes);
        try std.testing.expect(eof.bytes.len == 0 and eof.next_offset == null);
        try std.testing.expectError(error.InvalidOffset, store.read(io, a, &ref.id, stream, stream_cap + 1, 1, g.guard()));
    }
}

test "output store credential anywhere in oversized stderr denies whole ref including clean stdout" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var key: [max_key_bytes]u8 = @splat('K');
    key[0] = '<';
    key[key.len - 1] = '>';
    var g: OutputTestGuard = .{ .needle = &key };
    var store: Store = .{};
    defer store.deinit();
    const data = try a.alloc(u8, evidence_cap + 3 * scan_step + 7);
    defer a.free(data);
    // Public cutoff, evidence-to-scan seam, full block seam, and unfinished
    // final block. In every case the key is also split across pipe reads.
    for ([_]usize{ stream_cap - 1, evidence_cap - 1, evidence_cap + scan_step - overlap, data.len - key.len }) |at| {
        @memset(data, 'x');
        @memcpy(data[at..][0..key.len], &key);
        var capture: Capture = .{ .guard = g.guard() };
        defer capture.deinit();
        capture.add(.stdout, "ok");
        capture.add(.stderr, data[0 .. at + 1]);
        capture.add(.stderr, data[at + 1 ..]);
        try std.testing.expect(store.save(io, &capture, g.guard()) == null);
    }
    try std.testing.expectEqual(0, store.len);
}

test "output store rescans for maximum-length key starting at last readable byte" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var key: [max_key_bytes]u8 = @splat('K');
    key[0] = '<';
    key[key.len - 1] = '>';
    var old: OutputTestGuard = .{};
    var fresh: OutputTestGuard = .{ .needle = &key };
    var store: Store = .{};
    defer store.deinit();
    var capture: Capture = .{ .guard = old.guard() };
    defer capture.deinit();
    const pad = try a.alloc(u8, stream_cap - 1);
    defer a.free(pad);
    @memset(pad, '.');
    capture.add(.stdout, pad);
    capture.add(.stdout, &key);
    capture.add(.stderr, "ok");
    try std.testing.expect(store.save(io, &capture, fresh.guard()) == null);
    capture.add(.stdout, "past evidence");
    const ref = store.save(io, &capture, old.guard()) orelse return error.SaveFailed;
    capture.deinit();
    // Isolate the retained-evidence check: a different binding would fail earlier.
    old.needle = &key;
    try std.testing.expectError(error.SensitiveOutput, store.read(io, a, &ref.id, .stdout, stream_cap - 1, 1, old.guard()));
    try std.testing.expectError(error.SensitiveOutput, store.read(io, a, &ref.id, .stderr, 0, 1, old.guard()));
}

test "output store small capture grows on demand and unbound overflow denies whole ref" {
    const io = std.testing.io;
    var g: OutputTestGuard = .{};
    var capture: Capture = .{};
    defer capture.deinit();
    var store: Store = .{};
    defer store.deinit();
    capture.add(.stderr, "ok");
    try std.testing.expect(capture.stderr.buf.len < 4096 and capture.stderr.window.len == 0);
    const block: [4096]u8 = @splat('x');
    for (0..stream_cap / block.len) |_| capture.add(.stdout, &block);
    const exact = store.save(io, &capture, g.guard()) orelse return error.SaveFailed;
    try std.testing.expectEqual(stream_cap, exact.stdout_bytes);
    capture.add(.stdout, "!");
    try std.testing.expect(store.save(io, &capture, g.guard()) == null);
    try std.testing.expectEqual(1, store.len);
}

test "output store FIFO does not evict on failed partial write and closes discarded descriptors" {
    const io = std.testing.io;
    var g: OutputTestGuard = .{};
    var capture: Capture = .{};
    defer capture.deinit();
    var store: Store = .{};
    defer store.deinit();
    capture.add(.stdout, "ok");
    capture.add(.stderr, "more");
    var ids: [32][32]u8 = undefined;
    for (&ids) |*id| id.* = (store.save(io, &capture, g.guard()) orelse return error.SaveFailed).id;
    const oldest_fd = store.find(&ids[0]).?.fd;
    const Fault = struct {
        var partial_fd: c_int = -1;
        fn write(_: ?*anyopaque, f: std.Io.File, _: []const u8, data: []const []const u8, _: usize, offset: u64) std.Io.File.WritePositionalError!usize {
            if (offset == 0) {
                try f.writePositionalAll(std.testing.io, data[0], 0);
                return data[0].len;
            }
            partial_fd = f.handle;
            try f.writePositionalAll(std.testing.io, data[0][0..1], offset);
            return error.NoSpaceLeft;
        }
    };
    var vtable = io.vtable.*;
    vtable.fileWritePositional = Fault.write;
    var broken = io;
    broken.vtable = &vtable;
    try std.testing.expect(store.save(broken, &capture, g.guard()) == null);
    try std.testing.expect(Fault.partial_fd >= 0);
    try std.testing.expectEqual(@as(c_int, -1), std.c.fcntl(Fault.partial_fd, std.c.F.GETFD));
    for (&ids) |*id| try std.testing.expect(store.find(id) != null);
    const replacement = store.save(io, &capture, g.guard()) orelse return error.SaveFailed;
    try std.testing.expect(store.find(&replacement.id) != null);
    try std.testing.expectEqual(@as(c_int, -1), std.c.fcntl(oldest_fd, std.c.F.GETFD));
    try std.testing.expectError(error.OutputNotFound, store.read(io, std.testing.allocator, &ids[0], .stdout, 0, 1, g.guard()));
    for (ids[1..]) |id| try std.testing.expect(store.find(&id) != null);
    _ = store.save(io, &capture, g.guard()) orelse return error.SaveFailed;
    try std.testing.expect(store.find(&ids[1]) == null and store.find(&ids[2]) != null);
}

test "output store growth and discarded-window allocation failures clear partial capture" {
    const a = std.testing.allocator;
    const data = try a.alloc(u8, evidence_cap + 1);
    defer a.free(data);
    @memset(data, '.');
    var g: OutputTestGuard = .{};
    // Fail the second allocation: either growing a small prefix, or starting
    // the rolling scanner after the full evidence allocation succeeded.
    for ([_]usize{ 1, evidence_cap }) |first| {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 1 });
        var p: Prefix = .{};
        defer p.discard(failing.allocator());
        p.add(failing.allocator(), data[0..first], g.guard());
        try std.testing.expect(!p.failed);
        p.add(failing.allocator(), data[first..], g.guard());
        try std.testing.expect(p.failed and p.buf.len == 0 and p.window.len == 0);
        try std.testing.expect(!p.permits(g.guard(), g.guard()));
    }
}

test "output store capture OOM is sticky and optional; page OOM and short file return no bytes" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var g: OutputTestGuard = .{};
    var capture: Capture = .{};
    defer capture.deinit();
    var store: Store = .{};
    defer store.deinit();
    var zero: [0]u8 = .{};
    var failing = std.heap.FixedBufferAllocator.init(&zero);
    capture.stderr.add(failing.allocator(), "missing", null);
    capture.add(.stderr, "later");
    capture.add(.stdout, "ok");
    try std.testing.expect(store.save(io, &capture, g.guard()) == null);
    capture.deinit();
    capture.add(.stdout, "ok");
    capture.add(.stderr, "12");
    const ref = store.save(io, &capture, g.guard()) orelse return error.SaveFailed;
    try std.testing.expectError(error.OutOfMemory, store.read(io, failing.allocator(), &ref.id, .stdout, 0, 1, g.guard()));
    const page = try store.read(io, a, &ref.id, .stdout, 0, 2, g.guard());
    defer a.free(page.bytes);
    try std.testing.expectEqualSlices(u8, "ok", page.bytes);
    try file(store.find(&ref.id).?.fd).setLength(io, 3);
    try std.testing.expectError(error.IncompleteOutput, store.read(io, failing.allocator(), &ref.id, .stdout, 0, 1, g.guard()));
}
