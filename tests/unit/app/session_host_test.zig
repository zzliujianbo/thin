test "live ring compacts large selective acknowledgements stably" {
    const a = std.testing.allocator;
    var ring = LiveRing{ .allocator = a };
    defer ring.deinit();
    var identities: [4096][*]u8 = undefined;
    var payload: [17]u8 = @splat('x');
    for (1..4097) |seq| {
        payload[0] = @intCast(seq % 251);
        const json = try a.dupe(u8, payload[0 .. 1 + seq % payload.len]);
        identities[seq - 1] = json.ptr;
        ring.push(seq, json) catch |err| {
            a.free(json);
            return err;
        };
    }
    const capacity = ring.items.capacity;
    // Retire a middle interval first, leaving an earlier hole, then a prefix
    // and a suffix. Repeating a proof must not free or count entries twice.
    try ring.acknowledgeRange(4, 4, 1200, 2400, 4096);
    try std.testing.expectEqual(@as(u64, 0), ring.reclaimed_through);
    try ring.acknowledgeRange(4, 4, 0, 300, 4096);
    try ring.acknowledgeRange(4, 4, 3500, 4096, 4096);
    try ring.acknowledgeRange(4, 4, 1200, 2400, 4096);
    try std.testing.expectEqual(@as(u64, 300), ring.reclaimed_through);
    try std.testing.expectEqual(@as(u64, 4096), ring.highest_acknowledged);
    try std.testing.expectEqual(capacity, ring.items.capacity);
    var index: usize = 0;
    for (1..4097) |seq| {
        if (seq <= 300 or (seq >= 1200 and seq <= 2400) or seq >= 3500) continue;
        const entry = ring.items.items[index];
        try std.testing.expectEqual(@as(u64, seq), entry.seq);
        try std.testing.expect(entry.json.ptr == identities[seq - 1]);
        try std.testing.expectEqual(@as(u8, @intCast(seq % 251)), entry.json[0]);
        try std.testing.expectEqual(@as(usize, 1 + seq % payload.len), entry.json.len);
        index += 1;
    }
    try std.testing.expectEqual(index, ring.items.items.len);
    try std.testing.expect(ring.contains(301));
    try std.testing.expect(!ring.contains(1200));
    const appended = try a.dupe(u8, "new");
    ring.push(4097, appended) catch |err| {
        a.free(appended);
        return err;
    };
    try std.testing.expectEqual(@as(u64, 4097), ring.newestSeq().?);
    try std.testing.expectEqual(index + 1, ring.items.items.len);
    try ring.acknowledgeRange(4, 4, 301, 3499, 4097);
    try std.testing.expectEqual(@as(u64, 4096), ring.reclaimed_through);
    try std.testing.expectEqual(@as(usize, 1), ring.items.items.len);
    try std.testing.expect(ring.items.items[0].json.ptr == appended.ptr);
    try std.testing.expectEqualStrings("new", ring.items.items[0].json);
}

test "draft mark pruning keeps the exact floor and both cuts" {
    const a = std.testing.allocator;
    var host: SessionHost = undefined;
    host.allocator = a;
    host.events = .{ .allocator = a };
    host.draft_marks = .empty;
    host.draft_marks_exact = true;
    defer host.draft_marks.deinit(a);
    host.pruneDraftMarks(); // empty
    try host.draft_marks.append(a, .{ .seq = 10, .text = 2, .reasoning = 3 });
    host.events.reclaimed_through = 100;
    host.pruneDraftMarks(); // one
    try std.testing.expectEqual(@as(usize, 1), host.draft_marks.items.len);
    try host.draft_marks.appendSlice(a, &.{
        .{ .seq = 20, .text = 5, .reasoning = 7 },
        .{ .seq = 30, .text = 9, .reasoning = 11 },
        .{ .seq = 40, .text = 13, .reasoning = 17 },
    });
    host.events.reclaimed_through = 5;
    host.pruneDraftMarks(); // no floor
    try std.testing.expectEqual(@as(usize, 4), host.draft_marks.items.len);
    host.events.reclaimed_through = 15;
    host.pruneDraftMarks(); // floor already first
    try std.testing.expectEqual(@as(usize, 4), host.draft_marks.items.len);
    host.events.reclaimed_through = 25;
    host.pruneDraftMarks();
    try std.testing.expectEqual(@as(usize, 3), host.draft_marks.items.len);
    try std.testing.expectEqual(@as(u64, 20), host.draft_marks.items[0].seq);
    try std.testing.expectEqual(@as(usize, 5), host.draftCut(25).?.text);
    try std.testing.expectEqual(@as(usize, 7), host.draftCut(25).?.reasoning);
    try std.testing.expectEqual(@as(usize, 13), host.draftCut(40).?.text);
    try std.testing.expectEqual(@as(usize, 17), host.draftCut(40).?.reasoning);
    host.events.reclaimed_through = 30;
    host.pruneDraftMarks(); // exact floor
    try std.testing.expectEqual(@as(u64, 30), host.draft_marks.items[0].seq);
    try std.testing.expectEqual(@as(usize, 9), host.draftCut(30).?.text);
    try std.testing.expectEqual(@as(usize, 11), host.draftCut(30).?.reasoning);
    host.events.reclaimed_through = 100;
    host.pruneDraftMarks(); // beyond all marks
    try std.testing.expectEqual(@as(usize, 1), host.draft_marks.items.len);
    try std.testing.expectEqual(@as(u64, 40), host.draft_marks.items[0].seq);
    try std.testing.expectEqual(@as(usize, 13), host.draftCut(100).?.text);
    try std.testing.expectEqual(@as(usize, 17), host.draftCut(100).?.reasoning);
    host.draft_marks_exact = false;
    host.pruneDraftMarks();
    try std.testing.expect(host.draftCut(100) == null);
}

test "live acknowledgement and draft pruning allocate nothing" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const a = failing.allocator();
    {
        var host: SessionHost = undefined;
        host.allocator = a;
        host.events = .{ .allocator = a };
        host.draft_marks = .empty;
        host.draft_marks_exact = true;
        defer host.events.deinit();
        defer host.draft_marks.deinit(a);
        for (1..5) |seq| {
            const json = try a.dupe(u8, "x");
            host.events.push(seq, json) catch |err| {
                a.free(json);
                return err;
            };
            try host.draft_marks.append(a, .{ .seq = seq, .text = seq, .reasoning = seq * 2 });
        }
        const allocations = failing.alloc_index;
        failing.fail_index = allocations;
        try host.events.acknowledgeRange(1, 1, 0, 3, 4);
        host.pruneDraftMarks();
        try std.testing.expectEqual(allocations, failing.alloc_index);
        try std.testing.expect(!failing.has_induced_failure);
        try std.testing.expectEqual(@as(u64, 3), host.draft_marks.items[0].seq);
        try std.testing.expectEqual(@as(usize, 6), host.draftCut(3).?.reasoning);
    }
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}

test "live ring retains events until explicitly reclaimed" {
    const a = std.testing.allocator;
    var ring = LiveRing{ .allocator = a };
    defer ring.deinit();
    try ring.push(1, try a.dupe(u8, "ab"));
    try ring.push(3, try a.dupe(u8, "cd"));
    try ring.push(4, try a.dupe(u8, "e"));
    try std.testing.expectEqual(@as(usize, 3), ring.items.items.len);
    try std.testing.expectEqualStrings("ab", ring.items.items[0].json);
    try ring.acknowledgeRange(2, 2, 0, 2, 4);
    try std.testing.expectEqual(@as(u64, 2), ring.reclaimed_through);
    try ring.acknowledgeRange(2, 2, 0, 4, 4);
    try std.testing.expectEqual(@as(usize, 0), ring.items.items.len);
    try std.testing.expectEqual(@as(u64, 4), ring.reclaimed_through);
}
test "live ring and canonical ring retain beyond old count and byte bounds" {
    const a = std.testing.allocator;
    var live = LiveRing{ .allocator = a };
    defer live.deinit();
    var history = Ring{ .allocator = a };
    defer history.deinit();
    const payload: [2049]u8 = @splat('x');
    for (1..1101) |seq| {
        try live.push(seq, try a.dupe(u8, &payload));
        try history.push(seq, try a.dupe(u8, &payload));
    }
    try std.testing.expectEqual(@as(usize, 1100), live.items.items.len);
    try std.testing.expectEqual(@as(usize, 1100), history.items.items.len);
    for (live.items.items, history.items.items, 1..) |left, right, seq| {
        try std.testing.expectEqual(@as(u64, seq), left.seq);
        try std.testing.expectEqual(left.seq, right.seq);
        try std.testing.expectEqualSlices(u8, &payload, left.json);
        try std.testing.expectEqualSlices(u8, &payload, right.json);
    }
    try live.acknowledgeRange(7, 7, 501, 1100, 1100);
    try std.testing.expectEqual(@as(usize, 500), live.items.items.len);
    try std.testing.expectEqual(@as(u64, 0), live.reclaimed_through);
    try live.acknowledge(7, 7, 500, 1100);
    try std.testing.expectEqual(@as(usize, 0), live.items.items.len);
    try std.testing.expectEqual(@as(u64, 1100), live.reclaimed_through);
    try std.testing.expectEqual(@as(usize, 1100), history.items.items.len);
    try std.testing.expectEqualSlices(u8, &payload, history.items.items[0].json);
}
test "live ring acknowledgement validates authority and future watermark" {
    const a = std.testing.allocator;
    var ring = LiveRing{ .allocator = a };
    defer ring.deinit();
    try ring.push(3, try a.dupe(u8, "a"));
    try ring.push(5, try a.dupe(u8, "b"));
    try std.testing.expectError(error.StaleControl, ring.acknowledge(2, 1, 3, 5));
    try std.testing.expectError(error.InvalidSequence, ring.acknowledge(2, 2, 6, 5));
    try std.testing.expectEqual(@as(usize, 2), ring.items.items.len);
    try ring.acknowledge(2, 2, 3, 5);
    try ring.acknowledge(2, 2, 2, 5);
    try std.testing.expectEqual(@as(u64, 3), ring.reclaimed_through);
    try std.testing.expectEqual(@as(u64, 5), ring.items.items[0].seq);
}
test "live ring retires only proven ranges and keeps an earlier hole" {
    const a = std.testing.allocator;
    var ring = LiveRing{ .allocator = a };
    defer ring.deinit();
    for (1..6) |seq| try ring.push(seq, try a.dupe(u8, "e"));
    const rejected = [_]struct { expected: anyerror, epoch: u64, first: u64, last: u64 }{
        .{ .expected = error.StaleControl, .epoch = 1, .first = 2, .last = 3 },
        .{ .expected = error.StaleControl, .epoch = 0, .first = 2, .last = 3 },
        .{ .expected = error.InvalidInput, .epoch = 2, .first = 4, .last = 3 },
        .{ .expected = error.InvalidSequence, .epoch = 2, .first = 2, .last = 6 },
    };
    for (rejected) |input| {
        try std.testing.expectError(input.expected, ring.acknowledgeRange(2, input.epoch, input.first, input.last, 5));
        try std.testing.expectEqual(@as(usize, 5), ring.items.items.len);
        try std.testing.expectEqual(@as(u64, 0), ring.highest_acknowledged);
        try std.testing.expectEqual(@as(u64, 0), ring.reclaimed_through);
        for (ring.items.items, 1..) |entry, seq| {
            try std.testing.expectEqual(@as(u64, seq), entry.seq);
            try std.testing.expectEqualStrings("e", entry.json);
        }
    }
    try ring.acknowledgeRange(2, 2, 2, 3, 5);
    try std.testing.expectEqual(@as(u64, 3), ring.highest_acknowledged);
    // Position 1 is still unproven, so the exact-recovery cursor may not move.
    try std.testing.expectEqual(@as(u64, 0), ring.reclaimed_through);
    try std.testing.expectEqual(@as(usize, 3), ring.items.items.len);
    try std.testing.expectEqual(@as(u64, 1), ring.items.items[0].seq);
    // A retained hole does not consume the admission bound.
    try ring.push(6, try a.dupe(u8, "e"));
    try ring.acknowledgeRange(2, 2, 1, 1, 6);
    try std.testing.expectEqual(@as(u64, 3), ring.reclaimed_through);
    // A later proven range can never leap the hole.
    try ring.acknowledgeRange(2, 2, 6, 6, 6);
    try std.testing.expectEqual(@as(u64, 3), ring.reclaimed_through);
    try std.testing.expectEqual(@as(u64, 6), ring.highest_acknowledged);
    try std.testing.expectEqual(@as(usize, 2), ring.items.items.len);
    // Filling the hole advances the contiguous watermark; duplicates are
    // idempotent and never retire a missing position twice.
    try ring.acknowledgeRange(2, 2, 4, 5, 6);
    try std.testing.expectEqual(@as(u64, 6), ring.reclaimed_through);
    try std.testing.expectEqual(@as(usize, 0), ring.items.items.len);
    try ring.acknowledgeRange(2, 2, 2, 6, 6);
    try std.testing.expectEqual(@as(u64, 6), ring.reclaimed_through);
    try std.testing.expectEqual(@as(usize, 0), ring.items.items.len);
}
test "live ring retains caller ownership on allocation failure" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var ring = LiveRing{ .allocator = failing.allocator() };
    defer ring.deinit();
    // Allocate the fixture outside the fault allocator so its first call is
    // the ring's append; ownership remains with the caller on failure.
    const json = try std.testing.allocator.dupe(u8, "owned");
    defer std.testing.allocator.free(json);
    try std.testing.expectError(error.OutOfMemory, ring.push(1, json));
    try std.testing.expectEqualStrings("owned", json);
    try std.testing.expectEqual(@as(usize, 0), ring.items.items.len);
}
test "ring push retains caller ownership when allocation fails" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var ring = Ring{ .allocator = failing.allocator() };
    defer ring.deinit();
    const json = try std.testing.allocator.dupe(u8, "owned");
    defer std.testing.allocator.free(json);
    try std.testing.expectError(error.OutOfMemory, ring.push(1, json));
    try std.testing.expectEqualStrings("owned", json);
    try std.testing.expectEqual(@as(usize, 0), ring.items.items.len);
}
test "suggestion lifecycle late cancel RPC after a prompt preserves the ready proposal" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(io, &path)];
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    const host = try SessionHost.init(a, io, &env, .{ .project = home, .id = try ids.generate(io), .owner = .foreground });
    defer host.deinit();
    host.controller = .{ .epoch = 1, .connection = 7 };
    host.session.suggestion_view = .{ .generation = 3, .status = .ready, .text = .from("what next?") };
    const ready = host.session.suggestionView();
    const req = try std.fmt.allocPrint(a, "{{\"v\":{d},\"id\":1,\"op\":\"cancel\",\"epoch\":1}}", .{protocol.version});
    defer a.free(req);
    const frame = try dispatchJson(host, a, req, 7);
    defer a.free(frame);
    const doc = try std.json.parseFromSlice(std.json.Value, a, frame, .{});
    defer doc.deinit();
    try std.testing.expect(!doc.value.object.get("canceled").?.bool);
    try std.testing.expectEqualDeep(ready, host.session.suggestionView());
}

test "worker startup distinguishes malformed settings from a damaged checkpoint" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(io, &path)];
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    try std.testing.expectEqual(@as(c_int, 0), std.c.mkdirat(tmp.dir.handle, ".thin", 0o700));
    try tmp.dir.writeFile(io, .{ .sub_path = ".thin/config.json", .data = "{\"unknown\":true}" });
    const id = "abcdefabcdefabcdefabcdefabcdefab".*;
    const opts: Options = .{ .project = home, .id = id, .owner = .daemon, .auto_refresh_models = false };
    try std.testing.expectError(error.ConfigurationUnavailable, SessionHost.init(a, io, &env, opts));
    try tmp.dir.writeFile(io, .{ .sub_path = ".thin/sessions/" ++ id ++ ".session", .data = "not an archive even though it exceeds the frame header" });
    var resume_opts = opts;
    resume_opts.@"resume" = id;
    try std.testing.expectError(error.InvalidResumeMagic, SessionHost.init(a, io, &env, resume_opts));
    try std.testing.expectEqual(error.InvalidCheckpoint, SessionHost.classifyStartup(.checkpoint_format, error.UnknownField));
    try std.testing.expectEqual(error.ConfigurationUnavailable, SessionHost.classifyStartup(.settings, error.UnknownField));
    try std.testing.expectEqual(error.AuthStoreBusy, SessionHost.classifyStartup(.settings, error.AuthStoreBusy));
    try std.testing.expectEqual(error.OutOfMemory, SessionHost.classifyStartup(.settings, error.OutOfMemory));
}

test "managed sessions owner projection observes controller, status and title without pumping" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(io, &path)];
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    const id = try ids.generate(io);
    const host = try SessionHost.init(a, io, &env, .{ .project = home, .id = id, .owner = .daemon, .auto_refresh_models = false });
    defer host.deinit();
    const attach = std.fmt.comptimePrint("{{\"v\":{d},\"id\":2,\"op\":\"attach\"}}", .{protocol.version});
    const attached = try dispatchJson(host, a, attach, 7);
    defer a.free(attached);
    try std.testing.expect(host.controller.?.connection == 7);
    const producer = host.bridge.host();
    try producer.emit_fn(producer.context, .{ .text = "must not drain or expose" }, &host.cancel);
    const sequence = host.next_seq;
    const revision = host.view_revision;
    const wire = std.fmt.comptimePrint("{{\"v\":{d},\"id\":1,\"op\":\"snapshot\",\"managed_summary\":true}}", .{protocol.version});
    var request = try protocol.parseRequest(a, wire);
    defer request.deinit();
    const refused = try host.dispatch(a, &request, 42, false);
    defer a.free(refused);
    try std.testing.expect(std.mem.indexOf(u8, refused, "\"ok\":false") != null);
    const picker_wire = std.fmt.comptimePrint("{{\"v\":{d},\"id\":5,\"op\":\"snapshot\",\"managed_summary\":\"activity\"}}", .{protocol.version});
    var picker = try protocol.parseRequest(a, picker_wire);
    defer picker.deinit();
    const denied = try host.dispatch(a, &picker, 7, false); // Even the attached controller is not the parent.
    defer a.free(denied);
    const denial = try std.json.parseFromSlice(std.json.Value, a, denied, .{});
    defer denial.deinit();
    try std.testing.expect(!denial.value.object.get("ok").?.bool);
    try std.testing.expectEqualStrings("Unavailable", denial.value.object.get("name").?.string);
    try std.testing.expect(denial.value.object.get("state") == null);
    const ArchiveStats = struct {
        threadlocal var calls: usize = 0;
        fn stat(ctx: ?*anyopaque, file: std.Io.File) std.Io.File.StatError!std.Io.File.Stat {
            calls += 1;
            return std.testing.io.vtable.fileStat(ctx, file);
        }
    };
    var vtable = io.vtable.*;
    vtable.fileStat = ArchiveStats.stat;
    host.session.project_root.io.vtable = &vtable;
    defer host.session.project_root.io.vtable = io.vtable;
    for ([_]protocol.ManagedState{ .idle, .running, .waiting_approval, .unknown }, 0..) |expected, index| {
        if (index > 0) host.task = .{ .job = undefined, .future = undefined, .id = 1, .kind = .prompt, .prompt = undefined };
        defer host.task = null;
        if (index == 2) host.pending_permission = 17;
        defer host.pending_permission = null;
        if (index == 3) host.reset_failed = error.TestFailure;
        defer host.reset_failed = null;
        ArchiveStats.calls = 0;
        const reply = try host.dispatch(a, &request, 42, true);
        defer a.free(reply);
        const doc = try std.json.parseFromSlice(std.json.Value, a, reply, .{});
        defer doc.deinit();
        const obj = doc.value.object;
        try std.testing.expect(obj.get("ok").?.bool);
        try std.testing.expectEqual(@as(usize, 7), obj.count());
        try std.testing.expectEqual(index == 0, obj.get("attached").?.bool);
        try std.testing.expectEqualStrings(&id, obj.get("session").?.string);
        try std.testing.expectEqualStrings(@tagName(expected), obj.get("state").?.string);
        try std.testing.expectEqualStrings(if (index == 0) "" else "本会话标题", obj.get("title").?.string);
        if (index > 0) try std.testing.expect(ArchiveStats.calls > 0); // Summary read the real saved title.
        ArchiveStats.calls = 0;
        const status = try host.dispatch(a, &picker, 42, true);
        defer a.free(status);
        try std.testing.expectEqual(@as(usize, 0), ArchiveStats.calls);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, status, .{});
        defer parsed.deinit();
        const fields = parsed.value.object;
        try std.testing.expectEqual(@as(usize, 7), fields.count());
        try std.testing.expectEqual(@as(i64, protocol.version), fields.get("v").?.integer);
        try std.testing.expectEqual(@as(i64, 5), fields.get("id").?.integer);
        try std.testing.expect(fields.get("ok").?.bool and fields.get("title") == null);
        try std.testing.expectEqualStrings(&id, fields.get("session").?.string);
        try std.testing.expectEqualStrings(home, fields.get("project").?.string);
        try std.testing.expectEqualStrings(@tagName(expected), fields.get("state").?.string);
        try std.testing.expectEqual(index == 0, fields.get("attached").?.bool);
        if (index == 0) {
            host.disconnected(7);
            const dir = try @import("log_store.zig").openCheckpointDirectory(&host.session.project_root);
            defer fs.closeFd(dir);
            const owned: std.Io.Dir = .{ .handle = dir };
            var name: [64]u8 = undefined;
            try owned.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&name, "{s}.session", .{id}), .data = "not a decodable checkpoint" });
            try owned.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&name, "{s}.title", .{id}), .data = "本会话标题" });
        }
    }
    // Even with a published title, a rejected archive must reveal only live state.
    {
        try tmp.dir.writeFile(io, .{ .sub_path = ".thin/sessions/.gitignore", .data = "invalid" });
        try std.testing.expectError(error.UnsafeLogIgnore, resume_store.summary(&host.session.project_root, id));
        host.pending_permission = 17;
        defer host.pending_permission = null;
        const frame = try host.dispatch(a, &request, 42, true);
        defer a.free(frame);
        const result = try std.json.parseFromSlice(std.json.Value, a, frame, .{});
        defer result.deinit();
        const obj = result.value.object;
        try std.testing.expect(obj.get("ok").?.bool);
        try std.testing.expectEqualStrings("waiting_approval", obj.get("state").?.string);
        try std.testing.expectEqualStrings("", obj.get("title").?.string);
    }
    const wrong_target = std.fmt.comptimePrint("{{\"v\":{d},\"id\":2,\"op\":\"managed_sessions\",\"page\":0}}", .{protocol.version});
    const reply = try dispatchJson(host, a, wrong_target, 42);
    defer a.free(reply);
    try std.testing.expect(std.mem.indexOf(u8, reply, "unsupported") != null);
    try std.testing.expectEqual(sequence, host.next_seq);
    try std.testing.expectEqual(revision, host.view_revision);
    try std.testing.expect(host.controller == null and host.session.app == null);
    // The same-account foreground projection is not a way to query a daemon
    // worker behind the supervisor. Neither branch pumps or takes a controller.
    const activity_frame = std.fmt.comptimePrint("{{\"v\":{d},\"id\":3,\"op\":\"foreground_activity\"}}", .{protocol.version});
    var query = try protocol.parseRequest(a, activity_frame);
    defer query.deinit();
    const unavailable = try host.dispatch(a, &query, 42, false);
    defer a.free(unavailable);
    try std.testing.expect(std.mem.indexOf(u8, unavailable, "unsupported") != null);
    host.owner = .foreground;
    defer host.owner = .daemon;
    const wrong_owner = try host.dispatch(a, &picker, 42, true);
    defer a.free(wrong_owner);
    const rejection = try std.json.parseFromSlice(std.json.Value, a, wrong_owner, .{});
    defer rejection.deinit();
    try std.testing.expect(!rejection.value.object.get("ok").?.bool);
    try std.testing.expectEqualStrings("Unavailable", rejection.value.object.get("name").?.string);
    try std.testing.expect(rejection.value.object.get("state") == null);
    const observed = try host.dispatch(a, &query, 42, false);
    defer a.free(observed);
    const report = try std.json.parseFromSlice(std.json.Value, a, observed, .{});
    defer report.deinit();
    const fields = report.value.object;
    try std.testing.expect(fields.get("ok").?.bool and !fields.get("attached").?.bool);
    try std.testing.expectEqualStrings(home, fields.get("project").?.string);
    try std.testing.expectEqualStrings("idle", fields.get("state").?.string);
    try std.testing.expectEqual(@as(usize, 7), fields.count());
    try std.testing.expectEqual(sequence, host.next_seq);
    try std.testing.expectEqual(revision, host.view_revision);
    try std.testing.expect(host.controller == null);
}

test "jobs read model host returns running captions without pumping, claiming or writing revision" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(io, &path)];
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("PATH", "/usr/bin:/bin");
    const host = try SessionHost.init(a, io, &env, .{ .project = home, .id = try ids.generate(io), .owner = .foreground });
    defer host.deinit();
    try host.connection.configureProvider(.deepseek, "fixture-key");
    const app = host.session.app.?;
    const receipt = try app.background.start(a, .{ .command = "cd .; exec sleep 30", .startup_timeout_ms = 2000, .term_grace_ms = 100, .cleanup_timeout_ms = 2000 }, &host.cancel);
    defer a.free(receipt.text);
    const producer = host.bridge.host();
    try producer.emit_fn(producer.context, .{ .text = "not pumped by /jobs" }, &host.cancel);
    const revision = host.view_revision;
    const sequence = host.next_seq;
    const req = try std.fmt.allocPrint(a, "{{\"v\":{d},\"id\":1,\"op\":\"background_jobs\"}}", .{protocol.version});
    defer a.free(req);
    const frame = try dispatchJson(host, a, req, 42);
    defer a.free(frame);
    const doc = try std.json.parseFromSlice(std.json.Value, a, frame, .{});
    defer doc.deinit();
    const rows = doc.value.object.get("jobs").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    const job = try protocol.decodeJob(rows[0]);
    try std.testing.expectEqualStrings("cd .; exec sleep 30", job.command.slice());
    const direct = try host.connection.background_jobs_fn.?(host.connection.context, a);
    defer a.free(direct);
    try std.testing.expectEqual(@as(usize, 1), direct.len);
    try std.testing.expectEqualDeep(direct[0], job);
    try std.testing.expectEqual(@as(i64, 0), doc.value.object.get("next").?.integer);
    try std.testing.expectEqual(sequence, host.next_seq);
    try std.testing.expectEqual(revision, host.view_revision);
    try std.testing.expect(host.controller == null and host.task == null);
}

test "retired tasks request is rejected without pumping or claiming" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [4096]u8 = undefined;
    const home = buf[0..try tmp.dir.realPath(io, &buf)];
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    const host = try SessionHost.init(a, io, &env, .{ .project = home, .id = try ids.generate(io), .owner = .foreground });
    defer host.deinit();
    const producer = host.bridge.host();
    try producer.emit_fn(producer.context, .{ .text = "held until next pump" }, &host.cancel);
    const stamp = host.watchStamp();
    try std.testing.expectError(error.BadRequest, protocol.parseRequest(a, "{\"v\":20,\"id\":1,\"op\":\"tasks\"}"));
    try std.testing.expect(host.task == null and host.controller == null and host.session.app == null);
    try std.testing.expectEqual(stamp.sequence, host.watchStamp().sequence);
    try std.testing.expect(stamp.eql(host.watchStamp()));
}

test "host live thinking crosses two real task requests and merges only after join" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "thinking-fixture.txt", .data = "owned fixture" });
    var path: [4096]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(io, &path)];
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    var fake: ThinkingTaskFixture = .{ .io = io };
    const host = try SessionHost.init(a, io, &env, .{ .project = home, .id = try ids.generate(io), .owner = .foreground });
    defer host.deinit();
    defer fake.release.store(true, .release);
    try host.connection.configureProvider(.deepseek, "fake-thinking-key");
    const app = host.session.app.?;
    app.config.value.model.reasoning = .{ .map = .{ .low = "low", .high = "high" } };
    app.config.value.model.reasoning_effort = "low";
    app.runtime.model = .{ .context = &fake, .call_fn = ThinkingTaskFixture.call };
    host.refreshConnection();
    const attached = try dispatchJson(host, a, "{\"v\":20,\"id\":1,\"op\":\"attach\",\"write\":true}", 7);
    a.free(attached);
    _ = try host.startTask(.prompt, "read the fixture");
    try std.testing.expect(host.session.owner_task_active);
    try waitThinkingFlag(host, &fake.entered, true);
    const stale = try dispatchJson(host, a, "{\"v\":20,\"id\":2,\"op\":\"effort\",\"epoch\":2,\"value\":\"high\"}", 7);
    defer a.free(stale);
    try std.testing.expect(std.mem.indexOf(u8, stale, "stale_control") != null);
    const foreign = try dispatchJson(host, a, "{\"v\":20,\"id\":3,\"op\":\"cycle_effort\",\"epoch\":1}", 8);
    defer a.free(foreign);
    try std.testing.expect(std.mem.indexOf(u8, foreign, "stale_control") != null);
    try std.testing.expect(app.thinking_control.get() == null);
    const changed = try dispatchJson(host, a, "{\"v\":20,\"id\":4,\"op\":\"effort\",\"epoch\":1,\"value\":\"high\"}", 7);
    defer a.free(changed);
    try std.testing.expect(std.mem.indexOf(u8, changed, "\"ok\":true") != null);
    try std.testing.expectEqualStrings("high", app.thinking_control.get().?.reasoning_effort.?);
    try std.testing.expectEqualStrings("low", app.config.value.model.reasoning_effort.?);
    fake.release.store(true, .release);
    // Do not pump here: retain the genuine completed but unjoined task.
    try waitThinkingFlag(host, &host.task.?.job.done, false);
    try std.testing.expect(!app.runtime.busy.load(.acquire));
    try std.testing.expect(host.session.owner_task_active);
    try std.testing.expect(fake.old_after_release.load(.acquire));
    try std.testing.expect(fake.second_new.load(.acquire));
    try std.testing.expect(fake.read_ok.load(.acquire));
    try std.testing.expectEqual(@as(u32, 2), fake.calls.load(.acquire));
    // Hold publication after the real join, not via an artificial ring quota.
    host.task.?.future.await(io);
    host.task.?.joined = true;
    try std.testing.expect(host.task != null and host.task.?.joined);
    // dispatch pumps first and would finish this task. Exercise the effort
    // handler directly at the joined-but-not-finalized owner boundary instead.
    var late_request = try protocol.parseRequest(a, "{\"v\":20,\"id\":5,\"op\":\"effort\",\"epoch\":1,\"value\":\"high\"}");
    defer late_request.deinit();
    const late = try host.handleEffort(a, &late_request, 7);
    defer a.free(late);
    try std.testing.expect(host.session.owner_task_active);
    try std.testing.expect(host.task != null and host.task.?.joined);
    try std.testing.expect(std.mem.indexOf(u8, late, "\"ok\":true") != null);
    try std.testing.expectEqualStrings("low", app.config.value.model.reasoning_effort.?);
    try std.testing.expectEqualStrings("high", app.thinking_control.get().?.reasoning_effort.?);
    // Hold automatic dispatch without the removed queue pause state.
    host.dispatch_retry_at_ms = std.math.maxInt(u64);
    _ = try host.inbox.enqueue(a, .follow_up, "follow up");
    host.pump(0);
    try std.testing.expect(host.task == null and !host.session.owner_task_active);
    try std.testing.expect(app.thinking_control.get() == null);
    try std.testing.expectEqualStrings("high", app.config.value.model.reasoning_effort.?);
    try std.testing.expectEqual(@as(usize, 1), host.inbox.snapshot().follow_up);
    try host.ensureIdle();
    const bytes = try host.session.resume_lease.?.load(&host.session.project_root);
    defer a.free(bytes);
    const envelope = try @import("resume_codec.zig").inspect(a, bytes, host.session.session_id);
    try std.testing.expectEqual(@as(?@import("../presentation.zig").ReasoningEffort, .high), envelope.selection.effort);
}
test "host cancellation joins actual future and releases thinking owner" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(io, &path)];
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    var fake: ThinkingTaskFixture = .{ .io = io };
    const host = try SessionHost.init(a, io, &env, .{ .project = home, .id = try ids.generate(io), .owner = .foreground });
    defer host.deinit();
    defer fake.release.store(true, .release);
    try host.connection.configureProvider(.deepseek, "fake-cancel-key");
    const app = host.session.app.?;
    app.config.value.model.reasoning = .{ .map = .{ .low = "low", .high = "high" } };
    app.config.value.model.reasoning_effort = "low";
    app.runtime.model = .{ .context = &fake, .call_fn = ThinkingTaskFixture.call };
    _ = try host.startTask(.prompt, "cancel this request");
    try waitThinkingFlag(host, &fake.entered, true);
    try host.session.connection().setEffort(.high);
    host.cancel.cancel();
    try waitThinkingFlag(host, &host.task.?.job.done, false);
    host.pump(0);
    try std.testing.expect(host.task == null);
    try std.testing.expect(!host.session.owner_task_active);
    try std.testing.expect(app.thinking_control.get() == null);
    try std.testing.expectEqualStrings("high", app.config.value.model.reasoning_effort.?);
    try std.testing.expectEqual(@as(u32, 1), fake.calls.load(.acquire));
}
test "background completion reaches watch while foreground request remains gated" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(io, &path)];
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("PATH", "/usr/bin:/bin");
    var fake: ThinkingTaskFixture = .{ .io = io };
    const host = try SessionHost.init(a, io, &env, .{ .project = home, .id = try ids.generate(io), .owner = .daemon });
    defer host.deinit();
    defer host.cancel.cancel();
    try host.connection.configureProvider(.deepseek, "fixture-bg-key");
    const app = host.session.app.?;
    app.config.value.model.reasoning = .{ .map = .{ .low = "low" } };
    app.config.value.model.reasoning_effort = "low";
    app.runtime.model = .{ .context = &fake, .call_fn = ThinkingTaskFixture.call };
    host.controller = .{ .epoch = 1, .connection = 7 };
    const receipt = try app.background.start(a, .{ .command = "exec sleep 60 # fixture-bg-key", .startup_timeout_ms = 2000, .term_grace_ms = 100, .cleanup_timeout_ms = 2000 }, &host.cancel);
    defer a.free(receipt.text);
    const request = try host.startTask(.prompt, "wait here");
    try waitThinkingFlag(host, &fake.entered, true);
    host.pump(0); // Drain all pre-request events. The model emits nothing more until cancellation.
    const active = host.watchStamp();
    try std.testing.expectEqual(request, active.task);
    const jobs = host.session.backgroundView();
    try std.testing.expectEqual(@as(usize, 1), jobs.active_count);
    const job = jobs.latest.?;
    try std.testing.expectEqualStrings("[command hidden]", job.command.slice());
    // Leave one delta unread after the first full page. No ACK or later
    // snapshot is needed to observe the independent change in activity.
    for (0..protocol.max_events + 1) |_| host.observe(.{ .text = "before" }, false, true);
    const first = (try host.watchEvents(a, 1, 1, active.sequence)).?;
    defer a.free(first.frame);
    try std.testing.expectEqual(active.sequence + protocol.max_events, first.through);
    try std.testing.expectEqualDeep(active.background, first.background);
    const first_doc = try parseJson(a, first.frame);
    defer first_doc.deinit();
    const rows = first_doc.value.object.get("background").?.object.get("rows").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqualDeep(job, try protocol.decodeJob(rows[0]));
    try host.watchOffered(1, first.through);
    const stopped = try app.background.control(a, .{ .action = .stop, .id = job.id.slice() }, &host.cancel);
    defer a.free(stopped.text);
    try std.testing.expect(!stopped.is_error and !stopped.cleanup_failed);

    // The count drops without any owner pump, admission, or display ACK.
    var done = host.watchStamp();
    try std.testing.expectEqual(first.through + 1, done.sequence);
    try std.testing.expectEqual(active.revision, done.revision);
    try std.testing.expect(!active.eql(done));
    try std.testing.expect(done.background.latest_id == null);
    try std.testing.expectEqualDeep(job.id, active.background.latest_id.?); // Old token never borrowed rows.
    const snapshot_frame = try host.watchSnapshot(a, 1, 1, &done);
    defer a.free(snapshot_frame);
    const snapshot_doc = try parseJson(a, snapshot_frame);
    defer snapshot_doc.deinit();
    const snapshot = snapshot_doc.value.object.get("snapshot").?.object;
    try std.testing.expect(snapshot.get("busy").?.bool);
    try std.testing.expectEqual(@as(i64, 0), snapshot.get("background").?.object.get("active_count").?.integer);

    host.pump(0);
    for (0..protocol.max_events * 2) |_| host.observe(.{ .text = "after" }, false, true);
    const page = (try host.watchEventsSince(a, 1, 1, first.through, first.background)) orelse return error.ExpectedBusyCompletion;
    defer a.free(page.frame);
    try std.testing.expectEqual(first.through + protocol.max_events, page.through);
    try std.testing.expect(page.through < host.next_seq - 1);
    const doc = try parseJson(a, page.frame);
    defer doc.deinit();
    const events = doc.value.object.get("events").?.array.items;
    try std.testing.expectEqual(@as(usize, protocol.max_events), events.len);
    try std.testing.expectEqual(@as(i64, 0), doc.value.object.get("background").?.object.get("active_count").?.integer);
    try std.testing.expect(doc.value.object.get("snapshot") == null);
    const unchanged = (try host.watchEventsSince(a, 1, 1, page.through, page.background)).?;
    defer a.free(unchanged.frame);
    const same_doc = try parseJson(a, unchanged.frame);
    defer same_doc.deinit();
    try std.testing.expect(same_doc.value.object.get("background").? == .null);
    for (events, first.through + 1..) |event, position| try std.testing.expectEqual(@as(i64, @intCast(position)), event.object.get("seq").?.integer);
    var decoded = try protocol.decodeEventValue(a, events[1]);
    defer decoded.deinit();
    try std.testing.expect(decoded.event == .background_completed);
    const terminal = decoded.event.background_completed;
    try std.testing.expectEqualDeep(job.id, terminal.id);
    try std.testing.expectEqualStrings("[command hidden]", terminal.command.slice());
    try std.testing.expectEqual(.canceled, terminal.result);
    try std.testing.expect(app.peekBackgroundCompletion() == null);
    try std.testing.expect(host.task.?.id == request and !host.task.?.job.done.load(.acquire));
    try host.watchOffered(1, page.through);
    try std.testing.expectEqual(@as(u64, 0), host.events.reclaimed_through);
    _ = try host.watchAcknowledge(1, page.through);
    host.pump(0);
    const tail = (try host.watchEvents(a, 1, 1, page.through)).?;
    defer a.free(tail.frame);
    try std.testing.expectEqual(page.through + protocol.max_events, tail.through);
    try std.testing.expect(std.mem.indexOf(u8, tail.frame, "background_completed") == null);
    const last = (try host.watchEvents(a, 1, 1, tail.through)).?;
    defer a.free(last.frame);
    try std.testing.expectEqual(tail.through + 2, last.through);
    try std.testing.expect(std.mem.indexOf(u8, last.frame, "background_completed") == null);
    try std.testing.expect((try host.watchEvents(a, 1, 1, last.through)) == null);
}

test "background completion retains exact id across backpressure and acknowledgement" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buffer);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", path_buffer[0..n]);
    const host = try SessionHost.init(a, io, &env, .{ .project = path_buffer[0..n], .id = try ids.generate(io), .owner = .foreground });
    defer host.deinit();
    host.controller = .{ .epoch = 1, .connection = 7 };
    var source: BackgroundFixture = .{
        .first = .{ .id = background_status.Id.from("first"), .command = background_status.Command.from("one"), .result = .failed, .duration_ms = 42, .failure = .exit, .exit_code = 2 },
        .second = .{ .id = background_status.Id.from("second"), .command = background_status.Command.from("two"), .result = .success, .duration_ms = 1 },
    };
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    host.allocator = failing.allocator();
    const allocation = host.admitBackgroundCompletion(&source);
    host.allocator = a;
    try std.testing.expectEqual(SessionHost.Admission.unavailable, allocation);
    try std.testing.expect(source.taken == null and source.first_pending and source.second_pending);
    try std.testing.expectEqual(@as(u64, 1), host.next_seq);
    var ring_failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    host.events.allocator = ring_failing.allocator();
    const ring_allocation = host.admitBackgroundCompletion(&source);
    host.events.allocator = a;
    try std.testing.expectEqual(SessionHost.Admission.unavailable, ring_allocation);
    try std.testing.expect(source.taken == null and source.first_pending and source.second_pending);
    try std.testing.expectEqual(@as(u64, 1), host.next_seq);
    source.switch_on_peek = true;
    try std.testing.expectEqual(SessionHost.Admission.admitted, host.admitBackgroundCompletion(&source));
    const taken = source.taken.?;
    try std.testing.expectEqualStrings("first", taken.slice());
    try std.testing.expect(source.head_at_take_was_second);
    try std.testing.expect(!source.first_pending and source.second_pending);
    try std.testing.expectEqualStrings("second", source.peekBackgroundCompletion().?.id.slice());
    try std.testing.expect(!SessionHost.canonicalForHistory(.{ .background_completed = source.first }));
    try std.testing.expectEqual(@as(usize, 0), host.history.items.items.len);
    const page = (try host.watchEvents(a, 1, 1, 0)).?;
    defer a.free(page.frame);
    try std.testing.expect(std.mem.indexOf(u8, page.frame, "\"background_completed\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, page.frame, "\"command\":\"one\"") != null);
    try host.watchOffered(1, page.through);
    try std.testing.expectError(error.StaleControl, host.watchAcknowledge(2, page.through));
    _ = try host.watchAcknowledge(1, page.through);
    try std.testing.expectEqual(@as(usize, 0), host.events.items.items.len);
    try std.testing.expectEqual(SessionHost.Admission.admitted, host.admitBackgroundCompletion(&source));
    try std.testing.expectEqualStrings("second", source.taken.?.slice());
    try std.testing.expect(!source.second_pending);
    const second_page = (try host.watchEvents(a, 1, 1, page.through)).?;
    defer a.free(second_page.frame);
    try std.testing.expect(std.mem.indexOf(u8, second_page.frame, "\"command\":\"two\"") != null);
}
test "idle refresh publishes restored context after login without requests" {
    const Spy = struct {
        calls: usize = 0,
        fn call(raw: *anyopaque, _: std.mem.Allocator, _: p.Request, _: p.ModelSink) !p.Outcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            return error.UnexpectedModelCall;
        }
        fn expectSnapshot(host: *SessionHost, expected: r.ContextSnapshot) !void {
            const a = std.testing.allocator;
            const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":9,\"op\":\"snapshot\"}", 7);
            defer a.free(frame);
            var doc = try parseJson(a, frame);
            defer doc.deinit();
            try std.testing.expect(doc.value.object.get("ok").?.bool);
            const snapshot = doc.value.object.get("snapshot").?.object;
            try std.testing.expect(!snapshot.get("busy").?.bool);
            const context = snapshot.get("ctx").?.object;
            try std.testing.expectEqual(@as(i64, @intCast(expected.tokens)), context.get("tokens").?.integer);
            try std.testing.expectEqual(@as(i64, @intCast(expected.limit)), context.get("limit").?.integer);
            try std.testing.expectEqual(expected.known, context.get("known").?.bool);
        }
    };
    const a = std.testing.allocator;
    const io = std.testing.io;
    for ([_]?u64{ 77, 0, null }) |reported| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path: [4096]u8 = undefined;
        const home = path[0..try tmp.dir.realPath(io, &path)];
        var env = std.process.Environ.Map.init(a);
        defer env.deinit();
        try env.put("HOME", home);
        try env.put("CONTEXT_FIXTURE_KEY", "fake-source-key");
        try tmp.dir.createDir(io, ".thin", .default_dir);
        try tmp.dir.writeFile(io, .{ .sub_path = ".thin/config.json", .data =
            \\{"llm":{"default":"archive/saved","providers":{"archive":{"base_url":"https://archive.invalid/v1","api_key_env":"CONTEXT_FIXTURE_KEY","models":{"saved":{"protocol":"chat","context_tokens":131072}}}}}}
        });
        const id = try ids.generate(io);
        {
            var source = try Session.initWithOptions(a, io, &env, home, .{}, .{ .session_id = id });
            defer source.deinit();
            const app = source.app.?;
            try app.runtime.restoreCheckpoint(.{
                .system = "archived system",
                .selector = app.runtime.selector,
                .estimator = .{},
                .last_context_tokens = reported,
                .permission_id = 19,
                .messages = &.{
                    .{ .role = .user, .blocks = &.{.{ .text = "saved question" }} },
                    .{ .role = .assistant, .blocks = &.{.{ .tool_call = .{ .id = "old-tool", .name = "write_file", .arguments = "{\"path\":\"must-not-run.txt\",\"content\":\"no\"}" } }} },
                    .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "old-tool", .text = "old result" } }} },
                    .{ .role = .assistant, .blocks = &.{.{ .text = "saved answer" }} },
                },
            });
            try std.testing.expect(try source.saveOnExit());
        }
        try env.put("CONTEXT_FIXTURE_KEY", "");
        const host = try SessionHost.init(a, io, &env, .{ .project = home, .id = id, .@"resume" = id, .owner = .foreground });
        defer host.deinit();
        try std.testing.expect(host.session.app == null and host.session.loaded_checkpoint != null);
        try std.testing.expectError(error.Unavailable, host.startTask(.prompt, "not sent"));
        const attached = try dispatchJson(host, a, "{\"v\":20,\"id\":1,\"op\":\"attach\",\"write\":true}", 7);
        defer a.free(attached);
        try std.testing.expect(std.mem.indexOf(u8, attached, "\"epoch\":1") != null);
        const recalled_frame = try dispatchJson(host, a, "{\"v\":20,\"id\":3,\"op\":\"snapshot\"}", 7);
        defer a.free(recalled_frame);
        var recalled_doc = try parseJson(a, recalled_frame);
        defer recalled_doc.deinit();
        const recalled = recalled_doc.value.object.get("snapshot").?.object.get("input_history").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), recalled.len);
        try std.testing.expectEqualStrings("saved question", recalled[0].string);
        const expected = r.ContextSnapshot{ .tokens = reported orelse 0, .limit = 131072, .known = reported != null };
        try Spy.expectSnapshot(host, expected);
        const history_count = host.history.items.items.len;
        try std.testing.expect(history_count != 0);
        // Refresh without an App must republish the pending display projection.
        host.context = null;
        host.refreshConnection();
        try Spy.expectSnapshot(host, expected);
        // Simulate an older cached host value to prove login really refreshes it.
        host.context = .{ .tokens = 999, .limit = 1 };
        const login = try dispatchJson(host, a, "{\"v\":20,\"id\":2,\"op\":\"login\",\"epoch\":1,\"key\":\"fake-login-key\"}", 7);
        defer a.free(login);
        try std.testing.expect(std.mem.indexOf(u8, login, "\"ok\":true") != null);
        const app = host.session.app.?;
        try std.testing.expect(host.session.loaded_checkpoint == null);
        try Spy.expectSnapshot(host, expected);
        try std.testing.expectEqual(history_count, host.history.items.items.len);
        try std.testing.expectEqual(@as(usize, 4), app.runtime.messages().len);
        try std.testing.expectEqualStrings("saved answer", app.runtime.messages()[3].blocks[0].text);
        try std.testing.expectEqual(@as(u64, 0), app.runtime.permission_id);
        try std.testing.expect(!app.journal.started and app.client.last_request_finish == null and app.client.transport.pool == null);
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "must-not-run.txt", .{}));
        try std.testing.expectEqual(@as(u64, 0), host.task_seq);
        try std.testing.expect(host.task == null and host.session.metadata_job == null);

        var spy: Spy = .{};
        const original_model = app.runtime.model;
        defer app.runtime.model = original_model;
        app.runtime.model = .{ .context = &spy, .call_fn = Spy.call };
        // Model usage and the corresponding bridge event advance independently
        // of Session.initial_context, which remains the login-time value.
        app.runtime.last_context_tokens = 246;
        host.observe(.{ .context_snapshot = app.runtime.contextSnapshot() }, false, true);
        // The restored history also yields a next-request estimate.
        const live = host.session.initial_context.?;
        try std.testing.expectEqual(expected.tokens, live.tokens);
        try std.testing.expectEqual(expected.limit, live.limit);
        try std.testing.expectEqual(expected.known, live.known);
        try std.testing.expect(live.estimated > 0);
        const latest = r.ContextSnapshot{ .tokens = 246, .limit = 131072 };
        try Spy.expectSnapshot(host, latest);
        // Disabling an already-disabled image model is an unrelated settings
        // no-op: it does not update Session.initial_context itself.
        const setting = try dispatchJson(host, a, "{\"v\":20,\"id\":3,\"op\":\"image_model\",\"epoch\":1,\"off\":true}", 7);
        defer a.free(setting);
        try std.testing.expect(std.mem.indexOf(u8, setting, "\"ok\":true") != null);
        // The restored history also yields a next-request estimate.
        const refreshed = host.session.initial_context.?;
        try std.testing.expectEqual(expected.tokens, refreshed.tokens);
        try std.testing.expectEqual(expected.limit, refreshed.limit);
        try std.testing.expectEqual(expected.known, refreshed.known);
        try std.testing.expect(refreshed.estimated > 0);
        try Spy.expectSnapshot(host, latest);
        try std.testing.expectEqual(@as(usize, 0), spy.calls);
        try std.testing.expectEqual(@as(u64, 0), host.task_seq);
        try std.testing.expect(!app.journal.started and app.client.last_request_finish == null and app.client.transport.pool == null);
    }
}
test "connection refresh refuses an unjoined or busy runtime" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(io, &path)];
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    const host = try SessionHost.init(a, io, &env, .{ .project = home, .id = try ids.generate(io), .owner = .foreground });
    defer host.deinit();
    try host.connection.configureProvider(.deepseek, "fake-idle-guard-key");
    const app = host.session.app.?;
    app.runtime.last_context_tokens = 246;
    const sentinel = r.ContextSnapshot{ .tokens = 7, .limit = 1 };
    host.context = sentinel;
    {
        // No worker is launched: this only represents the unjoined interval,
        // including the period before Runtime.busy is set.
        host.task = .{ .job = undefined, .future = undefined, .id = 1, .kind = .prompt, .prompt = undefined };
        defer host.task = null;
        try std.testing.expectError(error.Busy, host.ensureIdle());
        host.refreshConnection();
        try std.testing.expectEqualDeep(sentinel, host.context.?);
    }
    {
        app.runtime.busy.store(true, .release);
        defer app.runtime.busy.store(false, .release);
        try std.testing.expectError(error.Busy, host.ensureIdle());
        host.refreshConnection();
        try std.testing.expectEqualDeep(sentinel, host.context.?);
    }
    host.refreshConnection();
    try std.testing.expectEqualDeep(app.runtime.contextSnapshot(), host.context.?);
}
test "metadata owner idle is independent of client wait field" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(io, &path)];
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    const host = try SessionHost.init(a, io, &env, .{ .project = home, .id = try ids.generate(io), .owner = .foreground });
    defer host.deinit();
    const attached = try dispatchJson(host, a, "{\"v\":20,\"id\":1,\"op\":\"attach\",\"write\":true}", 7);
    defer a.free(attached);
    try std.testing.expect(std.mem.indexOf(u8, attached, "\"epoch\":1") != null);

    var spy = MetadataOwnerIdleSpy{};
    const old_context = host.connection.context;
    const old_poll = host.connection.poll_models_fn;
    defer {
        host.connection.context = old_context;
        host.connection.poll_models_fn = old_poll;
    }
    host.connection.context = &spy;
    host.connection.poll_models_fn = MetadataOwnerIdleSpy.poll;
    for ([_][]const u8{
        "{\"v\":20,\"id\":2,\"op\":\"poll_metadata\",\"wait\":false}",
        "{\"v\":20,\"id\":3,\"op\":\"poll_metadata\"}",
        "{\"v\":20,\"id\":4,\"op\":\"poll_metadata\",\"wait\":true}",
    }) |json| {
        const frame = try dispatchJson(host, a, json, 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"ok\":true") != null);
    }
    try std.testing.expectEqual(@as(usize, 3), spy.count);
    try std.testing.expectEqual([3]bool{ true, true, true }, spy.values);
}
test "metadata owner idle rejects malformed wait and pending terminal" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(io, &path)];
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    const host = try SessionHost.init(a, io, &env, .{ .project = home, .id = try ids.generate(io), .owner = .foreground });
    defer host.deinit();
    const attached = try dispatchJson(host, a, "{\"v\":20,\"id\":1,\"op\":\"attach\",\"write\":true}", 7);
    defer a.free(attached);
    try std.testing.expect(std.mem.indexOf(u8, attached, "\"epoch\":1") != null);

    var spy = MetadataOwnerIdleSpy{};
    const old_context = host.connection.context;
    const old_poll = host.connection.poll_models_fn;
    defer {
        host.connection.context = old_context;
        host.connection.poll_models_fn = old_poll;
    }
    host.connection.context = &spy;
    host.connection.poll_models_fn = MetadataOwnerIdleSpy.poll;
    const before = host.watchStamp();
    const malformed = try dispatchJson(host, a, "{\"v\":20,\"id\":2,\"op\":\"poll_metadata\",\"wait\":\"true\"}", 7);
    defer a.free(malformed);
    try std.testing.expect(std.mem.indexOf(u8, malformed, "\"ok\":false") != null);
    const stale = try dispatchJson(host, a, "{\"v\":20,\"id\":3,\"op\":\"poll_metadata\",\"wait\":true}", 8);
    defer a.free(stale);
    try std.testing.expect(std.mem.indexOf(u8, stale, "\"ok\":false") != null);
    host.pending_terminal = .{ .status = .success };
    defer host.pending_terminal = null;
    const busy = try dispatchJson(host, a, "{\"v\":20,\"id\":4,\"op\":\"poll_metadata\",\"wait\":true}", 7);
    defer a.free(busy);
    try std.testing.expect(std.mem.indexOf(u8, busy, "\"ok\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, busy, "busy") != null);
    try std.testing.expectEqual(@as(usize, 0), spy.count);
    try std.testing.expect(before.eql(host.watchStamp()));
    // Host damage still invalidates the wire projection without relying on a
    // rejected metadata poll as a heartbeat.
    host.reset_failed = error.Busy;
    try std.testing.expect(!before.eql(host.watchStamp()));
    host.reset_failed = null;
}
test "metadata owner idle publishes real session capabilities on nonblocking polls" {
    const Fixture = struct {
        var official_calls: std.atomic.Value(usize) = .init(0);
        var dev_calls: std.atomic.Value(usize) = .init(0);
        const metadata = @import("model_metadata.zig");
        fn official(a: std.mem.Allocator, _: metadata.Request, id: providers.Id, key: ?[]const u8) !metadata.Listing {
            _ = official_calls.fetchAdd(1, .monotonic);
            if (id != .deepseek or key == null or !std.mem.eql(u8, key.?, "fake-metadata-key")) return error.InvalidFixture;
            return metadata.parseListing(a, "{\"data\":[{\"id\":\"deepseek-flash\",\"effort\":{\"supported_levels\":[\"low\",\"high\",\"max\"]}}]}", id);
        }
        fn dev(_: std.mem.Allocator, _: metadata.Request) !metadata.Listing {
            _ = dev_calls.fetchAdd(1, .monotonic);
            return .{ .dev_done = true };
        }
    };
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(io, &path)];
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    {
        var store = try @import("auth_store.zig").Store.open(a, io, home);
        defer store.deinit();
        var initial = try store.loadOrInitialize();
        defer cfg.release(&initial);
        var config = try cfg.parse(a, "{\"llm\":{\"default\":\"deepseek/deepseek-flash\",\"reasoning_effort\":\"medium\",\"providers\":{\"deepseek\":{\"base_url\":\"https://api.deepseek.com\",\"kind\":\"deepseek\",\"chat_max_tokens\":true}}}}");
        defer cfg.release(&config);
        try store.save(config.value);
    }
    Fixture.official_calls.store(0, .monotonic);
    Fixture.dev_calls.store(0, .monotonic);
    const host = try SessionHost.init(a, io, &env, .{ .project = home, .id = try ids.generate(io), .owner = .foreground, .auto_refresh_models = true });
    defer host.deinit();
    host.session.metadata_fetch = Fixture.official;
    host.session.metadata_dev_fetch = Fixture.dev;
    const attached = try dispatchJson(host, a, "{\"v\":20,\"id\":1,\"op\":\"attach\",\"write\":true}", 7);
    defer a.free(attached);
    try std.testing.expect(std.mem.indexOf(u8, attached, "\"epoch\":1") != null);
    try host.connection.configureProvider(.deepseek, "fake-metadata-key");
    host.refreshConnection();
    try std.testing.expect(host.session.initial_default_pending);
    const poll = "{\"v\":20,\"id\":2,\"op\":\"poll_metadata\",\"wait\":false}";
    const before_login = host.watchStamp();
    const first = try dispatchJson(host, a, poll, 7);
    defer a.free(first);
    try std.testing.expect(std.mem.indexOf(u8, first, "\"ok\":true") != null);
    try std.testing.expect(host.session.metadata_job != null);
    try std.testing.expect(host.watchStamp().revision != before_login.revision);
    const started = host.watchStamp().metadata_refresh;
    try std.testing.expect(started.valid() and started.origin == .login and started.phase == .started);
    const deadline = Io.Clock.awake.now(io).toMilliseconds() + 5000;
    while (host.session.metadata_job != null or host.session.initial_default_pending) {
        if (Io.Clock.awake.now(io).toMilliseconds() >= deadline) return error.FixtureCompletionTimeout;
        try Io.sleep(io, .fromMilliseconds(1), .awake);
        const before = host.watchStamp();
        const frame = try dispatchJson(host, a, poll, 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"ok\":true") != null);
        const changed = std.mem.indexOf(u8, frame, "\"changed\":true") != null;
        try std.testing.expectEqual(changed, host.watchStamp().revision != before.revision);
    }
    const state = host.connection.current();
    try std.testing.expect(state.metadata_refresh.phase == .finished and state.metadata_refresh.newer(started));
    try std.testing.expectEqual(started.generation, state.metadata_refresh.generation);
    try std.testing.expectEqualDeep(state.metadata_refresh, host.watchStamp().metadata_refresh);
    try std.testing.expectEqual(@as(usize, 1), Fixture.official_calls.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 1), Fixture.dev_calls.load(.monotonic));
    try std.testing.expectEqual(@as(u8, 0x55), state.effort_levels.mask);
    try std.testing.expectEqual(activity.ReasoningEffort.high, state.reasoning_effort);
    try std.testing.expectEqualStrings("high", host.session.app.?.config.value.model.reasoning_effort.?);
    try std.testing.expect(host.session.app.?.config.value.model.reasoning != null);
    try std.testing.expect(host.task == null);
    try std.testing.expectEqual(@as(usize, 0), host.history.items.items.len);
    try std.testing.expect(!host.session.app.?.journal.started);
    const cycle = try dispatchJson(host, a, "{\"v\":20,\"id\":3,\"op\":\"cycle_effort\",\"epoch\":1}", 7);
    defer a.free(cycle);
    try std.testing.expect(std.mem.indexOf(u8, cycle, "\"ok\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, cycle, "\"value\":\"max\"") != null);
    try std.testing.expectEqual(activity.ReasoningEffort.max, host.connection.current().reasoning_effort);
    try std.testing.expect(host.task == null);
    try std.testing.expect(!host.session.app.?.journal.started);
}
test "setup quota reads a cold shared account once and publishes only changes without metadata" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const Fake = struct {
        var calls: std.atomic.Value(usize) = .init(0);
        var release: std.atomic.Value(bool) = .init(false);
        fn fetch(job: *@import("quota_refresh.zig").Job, credential: @import("provider_quota.zig").Credential) !@import("../core/quota.zig").View {
            _ = calls.fetchAdd(1, .monotonic);
            if (!std.mem.eql(u8, credential.api_key, "fixture-setup-quota")) return error.WrongKey;
            while (!release.load(.acquire)) {
                if (job.cancel.isRequested()) return error.Canceled;
                try std.Io.sleep(job.root.io, .fromMilliseconds(1), .awake);
            }
            return .{ .provider = .deepseek, .status = .ready, .usd = try @import("../core/quota.zig").Amount.parse("0.00") };
        }
        fn request(host: *SessionHost, op: []const u8) !std.json.Parsed(std.json.Value) {
            var buf: [128]u8 = undefined;
            const frame = try dispatchJson(host, std.testing.allocator, try std.fmt.bufPrint(&buf, "{{\"v\":20,\"id\":1,\"op\":\"{s}\"}}", .{op}), 7);
            defer std.testing.allocator.free(frame);
            try std.testing.expect(std.mem.find(u8, frame, "fixture-setup-quota") == null);
            const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, frame, .{});
            errdefer parsed.deinit();
            try std.testing.expect(parsed.value.object.get("ok").?.bool);
            return parsed;
        }
    };
    Fake.calls.store(0, .monotonic);
    Fake.release.store(false, .release);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [4096]u8 = undefined;
    const home = buf[0..try tmp.dir.realPath(io, &buf)];
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    try tmp.dir.createDir(io, ".thin", .fromMode(0o700));
    try tmp.dir.writeFile(io, .{ .sub_path = ".thin/config.json", .data =
        \\{"llm":{"default":"one/m","providers":{"one":{"base_url":"https://api.deepseek.com","api_key":"fixture-setup-quota","models":{"m":{"protocol":"chat","context_tokens":8192}}}}}}
    });
    var hosts: [2]*SessionHost = undefined;
    var n: usize = 0;
    defer for (hosts[0..n]) |host| host.deinit();
    for (&hosts) |*entry| {
        const host = try SessionHost.init(a, io, &env, .{ .project = home, .id = try ids.generate(io), .setup_only = true, .auto_refresh_models = true, .quota_fetch = Fake.fetch });
        entry.* = host;
        n += 1;
        (try Fake.request(host, "attach")).deinit();
        const loading = try Fake.request(host, "settings");
        defer loading.deinit();
        try std.testing.expectEqualStrings("loading", loading.value.object.get("quota").?.object.get("status").?.string);
        try std.testing.expect(!host.session.metadata_auto and host.session.metadata_login_mask == @import("model_metadata.zig").bit(.openrouter));
    }
    Fake.release.store(true, .release);
    for (hosts) |host| {
        const start = Io.Clock.awake.now(io);
        while (!host.session.quota_job.?.done.load(.acquire)) {
            if (start.untilNow(io, .awake).toMilliseconds() > 3000) return error.QuotaTestTimeout;
            try Io.sleep(io, .fromMilliseconds(1), .awake);
        }
        const poll = try Fake.request(host, "poll_metadata");
        defer poll.deinit();
        try std.testing.expect(poll.value.object.get("changed").?.bool);
        const ready = try Fake.request(host, "settings");
        defer ready.deinit();
        try std.testing.expectEqualStrings("0.00", ready.value.object.get("quota").?.object.get("usd").?.string);
        try std.testing.expectEqual(@as(i64, @intCast(host.session.quota_binding)), ready.value.object.get("quota_binding").?.integer);
        const quiet = try Fake.request(host, "poll_metadata");
        defer quiet.deinit();
        try std.testing.expect(!quiet.value.object.get("changed").?.bool and quiet.value.object.get("quota") == null);
        try std.testing.expect(host.session.metadata_job == null and host.task == null);
    }
    try std.testing.expectEqual(@as(usize, 1), Fake.calls.load(.monotonic));
}

test "settings and watch publish the same worker-local quota binding without an event" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [4096]u8 = undefined;
    const home = buf[0..try tmp.dir.realPath(io, &buf)];
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    const host = try SessionHost.init(a, io, &env, .{ .project = home, .id = try ids.generate(io), .owner = .foreground });
    defer host.deinit();
    const attach = try dispatchJson(host, a, "{\"v\":20,\"id\":1,\"op\":\"attach\"}", 7);
    defer a.free(attach);
    const before = host.watchStamp();
    host.session.quota_binding = 123;
    var after = host.watchStamp();
    try std.testing.expect(!before.eql(after));
    try std.testing.expectEqual(before.sequence, after.sequence);
    const settings = try dispatchJson(host, a, "{\"v\":20,\"id\":2,\"op\":\"settings\",\"epoch\":1}", 7);
    defer a.free(settings);
    const snapshot = try host.watchSnapshot(a, 3, 1, &after);
    defer a.free(snapshot);
    const cfg_doc = try std.json.parseFromSlice(std.json.Value, a, settings, .{});
    defer cfg_doc.deinit();
    const snap_doc = try std.json.parseFromSlice(std.json.Value, a, snapshot, .{});
    defer snap_doc.deinit();
    try std.testing.expect(cfg_doc.value.object.get("quota") == null); // Worker quota remains watch-owned.
    try std.testing.expectEqual(@as(i64, 123), cfg_doc.value.object.get("quota_binding").?.integer);
    try std.testing.expectEqual(@as(i64, 123), snap_doc.value.object.get("snapshot").?.object.get("quota_binding").?.integer);
}

test "suggestion model save reaches only its owner callback at the current epoch" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(io, &path)];
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    const host = try SessionHost.init(a, io, &env, .{ .project = home, .id = try ids.generate(io), .owner = .foreground });
    defer host.deinit();
    const attached = try dispatchJson(host, a, "{\"v\":20,\"id\":1,\"op\":\"attach\"}", 7);
    defer a.free(attached);
    const Spy = struct {
        const helper = @as([64]u8, @splat('p')) ++ "/" ++ @as([1024]u8, @splat('m'));
        calls: usize = 0,
        fn save(raw: *anyopaque, choice: tui.Connection.ModelChoice) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            if (choice == .model and !std.mem.eql(u8, choice.model, helper)) return error.UnknownSuggestionModel;
        }
    };
    var spy: Spy = .{};
    const original = host.connection;
    defer host.connection = original;
    for ([_]struct { epoch: u8 = 1, fields: []const u8, err: ?[]const u8 = null, calls: usize }{
        .{ .epoch = 2, .fields = "\"off\":true", .err = "StaleControl", .calls = 0 },
        .{ .fields = "\"off\":false", .err = "BadRequest", .calls = 0 },
        .{ .fields = "\"name\":\"missing\"", .err = "UnknownSuggestionModel", .calls = 1 },
        .{ .fields = "\"name\":\"" ++ Spy.helper ++ "\"", .calls = 2 },
        .{ .fields = "\"off\":true", .calls = 3 },
    }) |case| {
        host.connection.context = &spy;
        host.connection.suggestion_model_fn = Spy.save;
        host.connection.image_fn = null;
        const json = try std.fmt.allocPrint(a, "{{\"v\":{d},\"id\":2,\"op\":\"suggestion_model\",\"epoch\":{d},{s}}}", .{ protocol.version, case.epoch, case.fields });
        defer a.free(json);
        const frame = try dispatchJson(host, a, json, 7);
        defer a.free(frame);
        const doc = try parseWholeReply(a, frame);
        defer doc.deinit();
        try std.testing.expectEqual(case.err == null, doc.value.object.get("ok").?.bool);
        if (case.err) |name| try std.testing.expectEqualStrings(name, doc.value.object.get("name").?.string);
        try std.testing.expectEqual(case.calls, spy.calls);
    }
}

test "idle suggestion watch changes without a task or event and encodes the sampled stamp" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(io, &path)];
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    const host = try SessionHost.init(a, io, &env, .{ .project = home, .id = try ids.generate(io), .owner = .foreground });
    defer host.deinit();
    const attach = try dispatchJson(host, a, "{\"v\":20,\"id\":1,\"op\":\"attach\"}", 7);
    defer a.free(attach);
    var probe = WatchStateProbe{ .connection = host.connection };
    host.connection.context = &probe;
    host.connection.current_fn = WatchStateProbe.current;
    defer host.connection = probe.connection;
    const idle = host.watchStamp();
    host.session.suggestion_view = .{ .generation = 1, .status = .generating };
    const pending = host.watchStamp();
    host.session.suggestion_view = .{ .generation = 1, .status = .ready, .text = .from("下一步呢？") };
    const ready = host.watchStamp();
    try std.testing.expect(!idle.eql(pending) and !pending.eql(ready));
    try std.testing.expectEqual(idle.sequence, ready.sequence);
    try std.testing.expectEqual(idle.revision, ready.revision);
    try std.testing.expectEqual(@as(u64, 0), ready.task);
    try std.testing.expect((try host.watchEvents(a, 1, 1, idle.sequence)) == null);
    host.session.suggestion_view = .{ .generation = 2, .status = .channel_unavailable };
    const channel = host.watchStamp();
    host.session.suggestion_view = .{ .generation = 3, .status = .model_unavailable };
    const model = host.watchStamp();
    try std.testing.expect(!ready.eql(channel) and !channel.eql(model) and model.eql(host.watchStamp()));
    // A queue-only change invalidates the stamp too, without publishing an event
    // or constructing a full connection state. Snapshots still project previews.
    _ = try host.inbox.enqueue(a, .follow_up, "queued");
    const queued = host.watchStamp();
    try std.testing.expect(!model.eql(queued));
    try std.testing.expectEqual(ready.queue_revision + 1, queued.queue_revision);
    try std.testing.expectEqual(ready.sequence, queued.sequence);
    try std.testing.expectEqual(ready.revision, queued.revision);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    for ([_]SessionHost.WatchStamp{ pending, ready, channel, model }) |stamp| {
        var offered = stamp;
        const wire = try host.watchSnapshot(a, 1, 1, &offered);
        defer a.free(wire);
        var doc = try std.json.parseFromSlice(std.json.Value, a, wire, .{});
        defer doc.deinit();
        const snapshot = doc.value.object.get("snapshot").?.object;
        try std.testing.expect(!snapshot.get("busy").?.bool);
        try std.testing.expectEqual(@as(i64, @intCast(queued.queue_revision)), snapshot.get("queue_revision").?.integer);
        try std.testing.expectEqualStrings("queued", snapshot.get("previews").?.array.items[0].object.get("text").?.string);
        const hint = snapshot.get("suggestion").?.object;
        try std.testing.expectEqual(@as(i64, @intCast(stamp.suggestion.generation)), hint.get("generation").?.integer);
        try std.testing.expectEqualStrings(@tagName(stamp.suggestion.status), hint.get("status").?.string);
        try std.testing.expectEqualStrings(stamp.suggestion.text.slice(), hint.get("text").?.string);
    }
    try std.testing.expectEqual(@as(usize, 4), probe.calls);
}
test "codex control rejects invalid and stale actions without starting login" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", path[0..n]);
    const host = try SessionHost.init(a, io, &env, .{ .project = path[0..n], .id = try ids.generate(io), .owner = .foreground });
    defer host.deinit();
    const attach = try dispatchJson(host, a, "{\"v\":20,\"id\":1,\"op\":\"attach\"}", 7);
    defer a.free(attach);
    const before = host.watchStamp();
    const invalid = try dispatchJson(host, a, "{\"v\":20,\"id\":2,\"op\":\"codex_login\",\"epoch\":1,\"action\":\"bogus\",\"generation\":0}", 7);
    defer a.free(invalid);
    try std.testing.expect(std.mem.indexOf(u8, invalid, "\"ok\":false") != null);
    const stale = try dispatchJson(host, a, "{\"v\":20,\"id\":3,\"op\":\"codex_login\",\"epoch\":1,\"action\":\"cancel\",\"generation\":99}", 7);
    defer a.free(stale);
    try std.testing.expect(std.mem.indexOf(u8, stale, "\"ok\":false") != null);
    const after = host.watchStamp();
    // The generic view revision advances even for rejected mutations, not just login changes.
    try std.testing.expectEqual(before.revision + 2, after.revision);
    try std.testing.expect(std.meta.eql(before.codex, after.codex));
    try std.testing.expectEqual(before.queue_revision, after.queue_revision);
    try std.testing.expectEqual(before.task, after.task);
    try std.testing.expectEqual(@as(u64, 0), after.codex.generation);
    try std.testing.expectEqual(@as(u64, 0), after.task);
    var offered = host.watchStamp();
    const frame = try host.watchSnapshot(a, 4, 1, &offered);
    defer a.free(frame);
    try std.testing.expect(std.mem.indexOf(u8, frame, "\"codex_login\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "access_token") == null);
}
test "codex browser IPC isolates callbacks across control epochs and login generations" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(io, &path)];
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    try tmp.dir.createDir(io, ".thin", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = ".thin/config.json", .data =
        \\{"llm":{"default":"fixture/local","providers":{"fixture":{"base_url":"https://fixture.invalid/v1","api_key_env":"FAKE_KEY","models":{"local":{"protocol":"chat","context_tokens":131072}}}}}}
    });
    const host = try SessionHost.init(a, io, &env, .{ .project = home, .id = try ids.generate(io), .owner = .foreground });
    defer host.deinit();
    try expectBrowserReply(host, 7, "{\"v\":20,\"id\":1,\"op\":\"attach\"}", true);
    try expectBrowserReply(host, 7, "{\"v\":20,\"id\":2,\"op\":\"codex_login\",\"epoch\":1,\"action\":\"start\",\"generation\":0}", true);
    const first = try waitBrowserView(host, .pending);
    try std.testing.expectEqual(@as(u64, 1), first.generation);
    try std.testing.expect(codex_login.validAuthorizationUrl(first.authorizationUrl()));
    var pending_stamp = host.watchStamp();
    const pending = try host.watchSnapshot(a, 3, 1, &pending_stamp);
    defer a.free(pending);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, pending, .{});
    defer parsed.deinit();
    const login = parsed.value.object.get("snapshot").?.object.get("codex_login").?.object;
    try std.testing.expectEqualStrings(first.authorizationUrl(), login.get("url").?.string);
    try std.testing.expectEqual(@as(usize, 4), login.count()); // generation, status, url, failure

    const old_submit = "{\"v\":20,\"id\":4,\"op\":\"codex_login\",\"epoch\":1,\"action\":\"submit\",\"generation\":1,\"callback\":\"PRIVATE-CALLBACK\"}";
    try expectBrowserReply(host, 8, old_submit, false);
    try expectBrowserReply(host, 8, "{\"v\":20,\"id\":5,\"op\":\"attach\",\"takeover\":true}", true);
    _ = try waitBrowserView(host, .canceled);
    try expectBrowserReply(host, 7, old_submit, false);
    try expectBrowserReply(host, 8, "{\"v\":20,\"id\":6,\"op\":\"codex_login\",\"epoch\":2,\"action\":\"start\",\"generation\":0}", true);
    const second = try waitBrowserView(host, .pending);
    try std.testing.expectEqual(@as(u64, 2), second.generation);
    try std.testing.expect(!std.mem.eql(u8, first.authorizationUrl(), second.authorizationUrl()));
    try expectBrowserReply(host, 8, "{\"v\":20,\"id\":7,\"op\":\"codex_login\",\"epoch\":2,\"action\":\"submit\",\"generation\":1,\"callback\":\"PRIVATE-CALLBACK\"}", false);
    // Malformed callback: real worker consumes it once, but cannot reach exchange.
    const submit = "{\"v\":20,\"id\":8,\"op\":\"codex_login\",\"epoch\":2,\"action\":\"submit\",\"generation\":2,\"callback\":\"PRIVATE-CALLBACK\"}";
    try expectBrowserReply(host, 8, submit, true);
    try expectBrowserReply(host, 8, submit, false);
    const failed = try waitBrowserView(host, .failed);
    try std.testing.expectEqual(codex_login.Failure.invalid_response, failed.failure.?);
    var terminal_stamp = host.watchStamp();
    const terminal = try host.watchSnapshot(a, 9, 2, &terminal_stamp);
    defer a.free(terminal);
    try std.testing.expect(std.mem.indexOf(u8, terminal, "PRIVATE-CALLBACK") == null);
    try std.testing.expectEqualStrings("", failed.authorizationUrl());

    try expectBrowserReply(host, 8, "{\"v\":20,\"id\":10,\"op\":\"codex_login\",\"epoch\":2,\"action\":\"start\",\"generation\":0}", true);
    _ = try waitBrowserView(host, .pending);
    try expectBrowserReply(host, 8, "{\"v\":20,\"id\":11,\"op\":\"close\",\"epoch\":2}", true);
    try std.testing.expect(host.session.codex_job == null);
    try std.testing.expectEqual(codex_login.Status.canceled, host.session.codexLoginView().status);
}

test "watch coverage, bounded admission and epoch bound acknowledgements" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buffer);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", path_buffer[0..n]);
    const host = try SessionHost.init(a, io, &env, .{ .project = path_buffer[0..n], .id = try ids.generate(io), .owner = .foreground });
    defer host.deinit();
    try std.testing.expectError(error.StaleControl, host.watchOwner(1));
    const attached = try dispatchJson(host, a, "{\"v\":20,\"id\":1,\"op\":\"attach\"}", 7);
    defer a.free(attached);
    try std.testing.expectEqual(@as(u64, 7), try host.watchOwner(1));
    _ = host.noteSubmittedUser("first canonical input");
    const high = host.watchStamp().sequence;
    var offered = host.watchStamp();
    const snapshot = try host.watchSnapshot(a, 9, 1, &offered);
    defer a.free(snapshot);
    const baseline = try host.watchBaseline(a, 9, 1);
    defer a.free(baseline);
    var snap_doc = try std.json.parseFromSlice(std.json.Value, a, snapshot, .{});
    defer snap_doc.deinit();
    var base_doc = try std.json.parseFromSlice(std.json.Value, a, baseline, .{});
    defer base_doc.deinit();
    try std.testing.expectEqual(@as(i64, @intCast(high)), snap_doc.value.object.get("through").?.integer);
    try std.testing.expectEqual(@as(i64, 0), base_doc.value.object.get("through").?.integer);
    try std.testing.expectEqualStrings("baseline", base_doc.value.object.get("stream").?.string);
    const before_text = host.watchStamp();
    host.observe(.{ .text = "after baseline" }, false, true);
    try std.testing.expect(before_text.eql(host.watchStamp()));
    const page = (try host.watchEvents(a, 9, 1, high)).?;
    defer a.free(page.frame);
    try std.testing.expectEqual(high + 1, page.through);
    try std.testing.expect(std.mem.indexOf(u8, baseline, "after baseline") == null);
    try std.testing.expect(std.mem.indexOf(u8, page.frame, "after baseline") != null);
    // History-only positions are covered, not diagnosed as missing events.
    _ = host.noteSubmittedUser("second canonical input");
    host.observe(.{ .text = "second live delta" }, false, true);
    const next = (try host.watchEvents(a, 9, 1, page.through)).?;
    defer a.free(next.frame);
    var next_doc = try std.json.parseFromSlice(std.json.Value, a, next.frame, .{});
    defer next_doc.deinit();
    // The ordered union puts the history-only direct submit at position 3
    // before the live delta at position 4 instead of appending it later.
    const next_events = next_doc.value.object.get("events").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), next_events.len);
    try std.testing.expectEqual(@as(i64, 3), next_events[0].object.get("seq").?.integer);
    try std.testing.expect(std.mem.indexOf(u8, next_events[0].object.get("v").?.string, "second canonical input") != null);
    try std.testing.expectEqual(@as(i64, 4), next_events[1].object.get("seq").?.integer);
    try std.testing.expectEqual(false, next_doc.value.object.get("incomplete").?.bool);
    try std.testing.expectEqual(high + 3, next.through);
    try std.testing.expect((try host.watchEvents(a, 9, 1, next.through)) == null);
    const producer = host.bridge.host();
    try producer.emit_fn(producer.context, .{ .text = "held中" }, &host.cancel);
    host.pump(0);
    try std.testing.expect(host.pending_event == null);
    try std.testing.expectEqual(@as(usize, 3), host.events.items.items.len);
    try std.testing.expectEqual(high + 4, host.watchStamp().sequence);
    try host.watchOffered(1, next.through);
    const future = try dispatchJson(host, a, "{\"v\":20,\"id\":4,\"op\":\"ack\",\"epoch\":1,\"sequence\":999}", 7);
    defer a.free(future);
    try std.testing.expect(std.mem.indexOf(u8, future, "invalid_input") != null);
    const stale = try dispatchJson(host, a, "{\"v\":20,\"id\":5,\"op\":\"ack\",\"epoch\":2,\"sequence\":1}", 7);
    defer a.free(stale);
    try std.testing.expect(std.mem.indexOf(u8, stale, "stale_control") != null);
    const ack = try dispatchJson(host, a, "{\"v\":20,\"id\":6,\"op\":\"ack\",\"epoch\":1,\"sequence\":2}", 7);
    defer a.free(ack);
    try std.testing.expect(std.mem.indexOf(u8, ack, "\"ok\":true") != null);
    host.pump(0);
    try std.testing.expect(host.pending_event == null);
    try std.testing.expectEqual(high + 4, host.watchStamp().sequence);
    try std.testing.expectEqualStrings("held中", host.partial_text.buf.items["after baselinesecond live delta".len..]);
    try std.testing.expectEqual(@as(u64, 2), try host.watchResume(1, 2));
    try std.testing.expectError(error.InvalidSequence, host.watchResume(1, 999));
    const resumed_page = (try host.watchEvents(a, 9, 1, 2)).?;
    defer a.free(resumed_page.frame);
    try std.testing.expect(std.mem.indexOf(u8, resumed_page.frame, "held中") != null);
    try host.watchOffered(1, resumed_page.through);
    const ack_all = try std.fmt.allocPrint(a, "{{\"v\":20,\"id\":7,\"op\":\"ack\",\"epoch\":1,\"sequence\":{d}}}", .{resumed_page.through});
    defer a.free(ack_all);
    const ack_result = try dispatchJson(host, a, ack_all, 7);
    defer a.free(ack_result);
    try std.testing.expect(std.mem.indexOf(u8, ack_result, "\"ok\":true") != null);
    const before_state = host.watchStamp();
    host.observe(.{ .state = .calling_model }, false, true);
    try std.testing.expect(!before_state.eql(host.watchStamp()));
    const takeover = try dispatchJson(host, a, "{\"v\":20,\"id\":2,\"op\":\"attach\",\"takeover\":true}", 8);
    defer a.free(takeover);
    try std.testing.expectError(error.StaleControl, host.watchEvents(a, 9, 1, next.through));
    try std.testing.expectEqual(@as(u64, 8), try host.watchOwner(2));
}
test "current batch reconnect restores acknowledged rows through cutoff and deletes them at task end" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", path[0..n]);
    const host = try SessionHost.init(a, io, &env, .{ .project = path[0..n], .id = try ids.generate(io), .owner = .foreground });
    defer host.deinit();
    a.free(try dispatchJson(host, a, "{\"v\":20,\"id\":1,\"op\":\"attach\"}", 7));
    host.observe(.{ .tool_started = .{ .id = 11, .name = "bash" } }, false, true);
    var row: p.BatchProgress = .{ .id = 11, .index = 0, .total = 2, .phase = .queued, .command = "A" };
    host.observe(.{ .batch_progress = row }, false, true);
    row.index = 1;
    row.command = "B";
    host.observe(.{ .batch_progress = row }, false, true);
    row.phase = .running;
    host.observe(.{ .batch_progress = row }, false, true);
    try host.watchOffered(1, 4);
    _ = try host.watchAcknowledge(1, 2);
    _ = try host.watchAcknowledgeRange(1, 4, 4); // leave position 3 live
    a.free(try dispatchJson(host, a, "{\"v\":20,\"id\":2,\"op\":\"attach\",\"takeover\":true}", 8));
    try std.testing.expectError(error.StaleControl, host.watchBaseline(a, 3, 1));
    const old = try dispatchJson(host, a, "{\"v\":20,\"id\":4,\"op\":\"history\"}", 7);
    defer a.free(old);
    try std.testing.expect(std.mem.indexOf(u8, old, "batch_progress") == null);
    const baseline = try host.watchBaseline(a, 5, 2);
    defer a.free(baseline);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, baseline, "batch_progress"));
    try std.testing.expect(std.mem.indexOf(u8, baseline, "\"command\":\"A\"") != null);
    const page = (try host.watchEvents(a, 6, 2, 2)).?;
    defer a.free(page.frame);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, page.frame, "\"command\":\"B\""));
    try std.testing.expect(std.mem.indexOf(u8, page.frame, "\"incomplete\":false") != null);
    host.observe(.{ .finished = .{ .status = .canceled } }, false, true);
    const after = try dispatchJson(host, a, "{\"v\":20,\"id\":7,\"op\":\"history\"}", 8);
    defer a.free(after);
    try std.testing.expect(std.mem.indexOf(u8, after, "batch_progress") == null);

    // A saved parent still has the real canonical result for model replay;
    // its worker display projection restores row outcomes, not output.
    const messages = [_]p.Message{
        .{ .role = .assistant, .blocks = &.{.{ .tool_call = .{ .id = "batch", .name = "bash", .arguments = "{\"commands\":[{\"command\":\"job\"}]}" } }} },
        .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "batch", .text = "{\"commands\":[{\"index\":1,\"command\":\"job\",\"exit_code\":3,\"failed\":true,\"stdout\":\"PRIVATE-OUT\",\"stderr\":\"PRIVATE-ERR\"}]}" } }} },
    };
    host.seedHistory(&messages, &.{}, &.{});
    const safe = host.history.items.items[host.history.items.items.len - 1].json;
    try std.testing.expect(std.mem.indexOf(u8, safe, "PRIVATE-") == null);
    var decoded = try protocol.decodeEvent(a, safe);
    defer decoded.deinit();
    try std.testing.expect(std.mem.indexOf(u8, decoded.event.tool_result.result.text, "\"exit_code\":3") != null);
    try std.testing.expect(std.mem.indexOf(u8, messages[1].blocks[0].tool_result.text, "PRIVATE-OUT") != null);
}

test "owner tool ordinals bound displaced identities and allocate overflow only at execution" {
    var numbers: @import("display_ordinals.zig").Ordinals = .{};
    _ = numbers.observe(.{ .tool_views = .{ .generation = 7, .phase = .begin } });
    const capacity = numbers.entries.len;
    for (0..capacity) |i| {
        const value = numbers.observe(.{ .tool_view = .{ .key = .{ .generation = 7, .index = i }, .name = "bash", .ready = i >= capacity / 2 } });
        try std.testing.expectEqual(@as(u64, i + 1), value.?);
    }
    const overflow: p.ToolDisplayKey = .{ .generation = 7, .index = capacity };
    for (0..3) |_| try std.testing.expectEqual(@as(?u64, 0), numbers.observe(.{ .tool_view = .{ .key = overflow, .name = "bash", .ready = true } }));
    try std.testing.expectEqual(@as(u64, capacity), numbers.last);
    try std.testing.expectEqual(@as(u64, capacity + 1), numbers.observe(.{ .tool_started = .{ .id = 12, .name = "bash", .display_key = overflow } }).?);
    try std.testing.expectEqual(@as(u64, capacity + 1), numbers.observe(.{ .tool_result = .{ .id = 12, .name = "bash", .display_key = overflow, .result = .{ .text = "ok" } } }).?);
}

test "owner tool ordinals survive an acknowledged baseline, discarded previews and steering" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buffer);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", path_buffer[0..n]);
    const host = try SessionHost.init(a, io, &env, .{ .project = path_buffer[0..n], .id = try ids.generate(io), .owner = .foreground });
    defer host.deinit();
    const attached = try dispatchJson(host, a, "{\"v\":20,\"id\":1,\"op\":\"attach\"}", 7);
    defer a.free(attached);
    _ = host.noteSubmittedUser("turn");
    host.observe(.{ .tool_views = .{ .generation = 1, .phase = .begin } }, false, true);
    host.observe(.{ .tool_view = .{ .key = .{ .generation = 1, .index = 0 }, .name = "bash", .fields = .{ .command = .{ .text = "not-in-history" } } } }, false, true);
    host.observe(.{ .tool_views = .{ .generation = 1, .phase = .discard } }, false, true);
    host.observe(.{ .tool_views = .{ .generation = 2, .phase = .begin } }, false, true);
    const first: p.ToolDisplayKey = .{ .generation = 2, .index = 9 };
    const other: p.ToolDisplayKey = .{ .generation = 2, .index = 1 };
    for ([_]p.ToolDisplayKey{ first, other, other }) |key| host.observe(.{ .tool_view = .{ .key = key, .name = "bash" } }, false, true);
    for ([_]p.ToolDisplayKey{ other, first }) |key| host.observe(.{ .tool_view = .{ .key = key, .name = "bash", .ready = true } }, false, true);
    host.observe(.{ .tool_views = .{ .generation = 2, .phase = .commit } }, false, true);
    host.observe(.{ .tool_started = .{ .id = 60, .name = "bash", .display_key = other } }, false, true);
    host.observe(.{ .tool_result = .{ .id = 60, .name = "bash", .display_key = other, .result = .{ .text = "ok" } } }, false, true);
    host.observe(.{ .tool_result = .{ .id = 61, .name = "bash", .display_key = first, .result = .{ .text = "denied", .denied = true } } }, false, true);
    host.noteQueuedUser(7, "steer");
    host.observe(.{ .tool_started = .{ .id = 62, .name = "bash" } }, false, true);
    const page = (try host.watchEvents(a, 5, 1, 0)).?;
    defer a.free(page.frame);
    var live = try std.json.parseFromSlice(std.json.Value, a, page.frame, .{});
    defer live.deinit();
    const events = live.value.object.get("events").?.array.items;
    try std.testing.expectEqual(@as(i64, 2), events[5].object.get("tool_ordinal").?.integer);
    try std.testing.expectEqual(@as(i64, 3), events[6].object.get("tool_ordinal").?.integer);
    try host.watchOffered(1, page.through);
    _ = try host.watchAcknowledgeRange(1, 0, page.through);
    const baseline = try host.watchBaseline(a, 6, 1);
    defer a.free(baseline);
    try std.testing.expect(std.mem.indexOf(u8, baseline, "not-in-history") == null);
    try std.testing.expect(std.mem.indexOf(u8, baseline, "tool_view") == null);
    var doc = try std.json.parseFromSlice(std.json.Value, a, baseline, .{});
    defer doc.deinit();
    const rows = doc.value.object.get("entries").?.array.items;
    for (rows, [_]i64{ 0, 3, 3, 2, 3, 4 }) |row, expected| {
        var decoded = try protocol.decodeEventValue(a, row);
        defer decoded.deinit();
        try std.testing.expectEqual(@as(u64, @intCast(expected)), decoded.tool_ordinal.?);
    }
}

test "fresh baseline and live pages form one ordered union without duplicate draft bytes" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const n = try tmp.dir.realPath(io, &path_buffer);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", path_buffer[0..n]);
    const host = try SessionHost.init(a, io, &env, .{ .project = path_buffer[0..n], .id = try ids.generate(io), .owner = .foreground });
    defer host.deinit();
    const attached = try dispatchJson(host, a, "{\"v\":20,\"id\":1,\"op\":\"attach\"}", 7);
    defer a.free(attached);

    _ = host.noteSubmittedUser("hello");
    host.observe(.{ .text = "中" }, false, true);
    host.observe(.{ .text = "🙂" }, false, true);
    try std.testing.expectEqual(@as(u64, 3), host.watchStamp().sequence);

    // Nothing is acknowledged: the cutoff is 0, so no history row and no draft
    // byte belongs to the baseline; every position follows in order.
    {
        const frame = try host.watchBaseline(a, 5, 1);
        defer a.free(frame);
        var doc = try std.json.parseFromSlice(std.json.Value, a, frame, .{});
        defer doc.deinit();
        try std.testing.expectEqual(@as(usize, 0), doc.value.object.get("entries").?.array.items.len);
        try std.testing.expectEqual(false, doc.value.object.get("truncated").?.bool);
        try std.testing.expectEqual(@as(i64, 0), doc.value.object.get("through").?.integer);
    }
    {
        const page = (try host.watchEvents(a, 5, 1, 0)).?;
        defer a.free(page.frame);
        var doc = try std.json.parseFromSlice(std.json.Value, a, page.frame, .{});
        defer doc.deinit();
        const events = doc.value.object.get("events").?.array.items;
        try std.testing.expectEqual(@as(usize, 3), events.len);
        try std.testing.expectEqual(@as(i64, 1), events[0].object.get("seq").?.integer);
        try std.testing.expectEqualStrings("hello", events[0].object.get("v").?.string);
        try std.testing.expectEqual(@as(i64, 2), events[1].object.get("seq").?.integer);
        try std.testing.expectEqualStrings("中", events[1].object.get("v").?.string);
        try std.testing.expectEqual(@as(i64, 3), events[2].object.get("seq").?.integer);
        try std.testing.expectEqualStrings("🙂", events[2].object.get("v").?.string);
        try std.testing.expectEqual(false, doc.value.object.get("incomplete").?.bool);
    }
    try host.watchOffered(1, 3);
    // Retire only the history-only direct submit: the ordered cutoff is 1 even
    // though the live text is still retained.
    _ = try host.watchAcknowledgeRange(1, 1, 1);
    try std.testing.expectEqual(@as(u64, 1), host.events.reclaimed_through);
    {
        const frame = try host.watchBaseline(a, 6, 1);
        defer a.free(frame);
        var doc = try std.json.parseFromSlice(std.json.Value, a, frame, .{});
        defer doc.deinit();
        const entries = doc.value.object.get("entries").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), entries.len);
        try std.testing.expectEqualStrings("hello", entries[0].object.get("v").?.string);
        try std.testing.expectEqual(false, doc.value.object.get("truncated").?.bool);
        try std.testing.expectEqual(@as(i64, 1), doc.value.object.get("through").?.integer);
    }
    {
        const page = (try host.watchEvents(a, 6, 1, 1)).?;
        defer a.free(page.frame);
        var doc = try std.json.parseFromSlice(std.json.Value, a, page.frame, .{});
        defer doc.deinit();
        const events = doc.value.object.get("events").?.array.items;
        try std.testing.expectEqual(@as(usize, 2), events.len);
        try std.testing.expectEqual(@as(i64, 2), events[0].object.get("seq").?.integer);
        try std.testing.expectEqual(@as(i64, 3), events[1].object.get("seq").?.integer);
        try std.testing.expectEqual(false, doc.value.object.get("incomplete").?.bool);
    }
    // Retiring the first live text delta moves the cutoff to 2; the baseline
    // then carries exactly the retired draft prefix "中" (UTF-8 safe) and the
    // retained "🙂" follows as an ordered page.
    _ = try host.watchAcknowledgeRange(1, 2, 2);
    try std.testing.expectEqual(@as(u64, 2), host.events.reclaimed_through);
    {
        const frame = try host.watchBaseline(a, 7, 1);
        defer a.free(frame);
        var doc = try std.json.parseFromSlice(std.json.Value, a, frame, .{});
        defer doc.deinit();
        const entries = doc.value.object.get("entries").?.array.items;
        try std.testing.expectEqual(@as(usize, 2), entries.len);
        try std.testing.expectEqualStrings("hello", entries[0].object.get("v").?.string);
        try std.testing.expectEqualStrings("中", entries[1].object.get("v").?.string);
        try std.testing.expectEqual(false, doc.value.object.get("truncated").?.bool);
    }
    {
        const page = (try host.watchEvents(a, 7, 1, 2)).?;
        defer a.free(page.frame);
        var doc = try std.json.parseFromSlice(std.json.Value, a, page.frame, .{});
        defer doc.deinit();
        const events = doc.value.object.get("events").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), events.len);
        try std.testing.expectEqual(@as(i64, 3), events[0].object.get("seq").?.integer);
        try std.testing.expectEqualStrings("🙂", events[0].object.get("v").?.string);
        try std.testing.expectEqual(false, doc.value.object.get("incomplete").?.bool);
    }
    // The SAME viewer resumes from its own admitted cursor, not the server's
    // contiguous reclaimed watermark.
    try std.testing.expectEqual(@as(u64, 3), try host.watchResume(1, 3));
    try std.testing.expect((try host.watchEvents(a, 7, 1, 3)) == null);

    // This controller rendered its own direct submit locally; the ordered pages
    // consume its position without echoing the row back.
    _ = host.noteSubmittedUser("again");
    try std.testing.expectEqual(@as(u64, 4), host.watchStamp().sequence);
    host.controller.?.suppressed_history_through = 4;
    {
        const page = (try host.watchEvents(a, 8, 1, 2)).?;
        defer a.free(page.frame);
        var doc = try std.json.parseFromSlice(std.json.Value, a, page.frame, .{});
        defer doc.deinit();
        const events = doc.value.object.get("events").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), events.len);
        try std.testing.expectEqual(@as(i64, 3), events[0].object.get("seq").?.integer);
        try std.testing.expect(std.mem.indexOf(u8, page.frame, "again") == null);
        try std.testing.expectEqual(false, doc.value.object.get("incomplete").?.bool);
    }
    // A replacement controller has no local echo to suppress: its baseline and
    // pages carry the canonical row in sequence order.
    const takeover = try dispatchJson(host, a, "{\"v\":20,\"id\":2,\"op\":\"attach\",\"takeover\":true}", 8);
    defer a.free(takeover);
    try std.testing.expectEqual(@as(u64, 0), host.controller.?.suppressed_history_through);
    {
        const page = (try host.watchEvents(a, 9, 2, 2)).?;
        defer a.free(page.frame);
        var doc = try std.json.parseFromSlice(std.json.Value, a, page.frame, .{});
        defer doc.deinit();
        const events = doc.value.object.get("events").?.array.items;
        try std.testing.expectEqual(@as(usize, 2), events.len);
        try std.testing.expectEqual(@as(i64, 3), events[0].object.get("seq").?.integer);
        try std.testing.expectEqual(@as(i64, 4), events[1].object.get("seq").?.integer);
        try std.testing.expectEqualStrings("again", events[1].object.get("v").?.string);
        try std.testing.expectEqual(false, doc.value.object.get("incomplete").?.bool);
    }
    // A position that exists nowhere any more is surfaced, never claimed exact.
    host.observe(.{ .state = .calling_model }, false, true);
    try std.testing.expectEqual(@as(u64, 5), host.watchStamp().sequence);
    try host.watchOffered(2, 5);
    _ = try host.watchAcknowledgeRange(2, 5, 5);
    try std.testing.expectEqual(@as(u64, 2), host.events.reclaimed_through);
    {
        const page = (try host.watchEvents(a, 10, 2, 2)).?;
        defer a.free(page.frame);
        var doc = try std.json.parseFromSlice(std.json.Value, a, page.frame, .{});
        defer doc.deinit();
        // seq3 is retained, seq5 was selectively retired and has no history row,
        // so the page covers 3..5 but cannot claim the missing 5.
        try std.testing.expectEqual(true, doc.value.object.get("incomplete").?.bool);
        try std.testing.expectEqual(@as(i64, 3), doc.value.object.get("events").?.array.items[0].object.get("seq").?.integer);
    }
}
test "host lifecycle: attach snapshot settings queue and rejection paths" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const project_len = try tmp.dir.realPath(io, &path_buffer);
    const project = path_buffer[0..project_len];
    const home = project;

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);

    const id = try ids.generate(io);
    const host = try SessionHost.init(a, io, &env, .{ .project = project, .id = id, .owner = .foreground });
    defer host.deinit();

    {
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":1,\"op\":\"hello\"}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"ok\":true") != null);
        var hello = try std.json.parseFromSlice(std.json.Value, a, frame, .{});
        defer hello.deinit();
        try std.testing.expectEqual(@as(i64, protocol.version), hello.value.object.get("protocol").?.integer);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"owner\":\"foreground\"") != null);
    }
    {
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":2,\"op\":\"snapshot\"}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"busy\":false") != null);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"read_only\":false") != null);
    }
    {
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":3,\"op\":\"settings\"}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"ok\":true") != null);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"effort\":null") != null);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"available\":false") != null);
        try std.testing.expect(std.mem.indexOf(u8, frame, "api_key") == null);
    }
    // Attach assigns an epoch bound to this connection.
    {
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":4,\"op\":\"attach\",\"write\":true}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"epoch\":1") != null);
    }
    // A second controller is refused without takeover.
    {
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":5,\"op\":\"attach\",\"write\":true}", 8);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"ok\":false") != null);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"err\":\"busy\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"name\":\"ControllerAttached\"") != null);
    }
    // Another connection cannot act with the first connection's epoch.
    {
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":6,\"op\":\"submit\",\"epoch\":1,\"req\":10,\"kind\":\"prompt\",\"text\":\"hi\"}", 8);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "stale_control") != null);
    }
    // Queue enqueue/withdraw uses its own field name and is connection bound.
    var queued_id: u64 = 0;
    {
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":7,\"op\":\"enqueue\",\"epoch\":1,\"kind\":\"steering\",\"text\":\"more\"}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"ok\":true") != null);
        const at = std.mem.indexOf(u8, frame, "\"queue\":").?;
        queued_id = try std.fmt.parseInt(u64, frame[at + 8 .. std.mem.indexOfScalarPos(u8, frame, at, '}').?], 10);
    }
    {
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":8,\"op\":\"withdraw\",\"epoch\":1,\"queue_id\":9,\"text\":\"x\"}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"ok\":false") != null);
    }
    {
        const buf = try std.fmt.allocPrint(a, "{{\"v\":20,\"id\":9,\"op\":\"withdraw\",\"epoch\":1,\"queue_id\":{d}}}", .{queued_id});
        defer a.free(buf);
        const frame = try dispatchJson(host, a, buf, 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"text\":\"more\"") != null);
    }
    // Approvals for an id that is not pending are rejected by the Bridge.
    {
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":10,\"op\":\"approve\",\"epoch\":1,\"permission_id\":3,\"allow\":true}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "permission_expired") != null);
    }
    // History base is the last represented sequence and includes current state.
    {
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":11,\"op\":\"history\"}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"entries\":[") != null);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"base\":") != null);
    }
    // Disconnect revokes the controller but keeps the host usable.
    host.disconnected(7);
    {
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":12,\"op\":\"attach\",\"write\":true}", 8);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"epoch\":2") != null);
    }
    try host.shutdown();
    try std.testing.expect(host.isClosing());
}
test "confirming barrier is controller-bound and released with its view" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const project_len = try tmp.dir.realPath(io, &path_buffer);
    const project = path_buffer[0..project_len];

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", project);

    const id = try ids.generate(io);
    const host = try SessionHost.init(a, io, &env, .{ .project = project, .id = id, .owner = .foreground });
    defer host.deinit();

    const first = try dispatchJson(host, a, "{\"v\":20,\"id\":1,\"op\":\"attach\",\"write\":true}", 7);
    defer a.free(first);
    try std.testing.expect(std.mem.indexOf(u8, first, "\"epoch\":1") != null);
    const base_rev = host.inbox.snapshot().revision;

    // Pausing claims moves the real revision and the reply already carries it.
    const paused = try dispatchJson(host, a, "{\"v\":20,\"id\":2,\"op\":\"confirming\",\"epoch\":1,\"active\":true}", 7);
    defer a.free(paused);
    try std.testing.expect(std.mem.indexOf(u8, paused, "\"ok\":true") != null);
    try std.testing.expect(host.inbox.snapshot().confirming);
    const paused_rev = try snapshotRevision(a, paused);
    try std.testing.expect(paused_rev != base_rev);
    try std.testing.expectEqual(paused_rev, host.inbox.snapshot().revision);

    // A foreign socket and a stale epoch can neither read nor release it.
    const foreign = try dispatchJson(host, a, "{\"v\":20,\"id\":3,\"op\":\"confirming\",\"epoch\":1,\"active\":false}", 8);
    defer a.free(foreign);
    try std.testing.expect(std.mem.indexOf(u8, foreign, "stale_control") != null);
    const stale = try dispatchJson(host, a, "{\"v\":20,\"id\":4,\"op\":\"confirming\",\"epoch\":9,\"active\":false}", 7);
    defer a.free(stale);
    try std.testing.expect(std.mem.indexOf(u8, stale, "stale_control") != null);
    try std.testing.expect(host.inbox.snapshot().confirming);
    try std.testing.expectEqual(paused_rev, host.inbox.snapshot().revision);

    // A refused takeover leaves the owner's barrier alone.
    const refused = try dispatchJson(host, a, "{\"v\":20,\"id\":5,\"op\":\"attach\",\"write\":true}", 8);
    defer a.free(refused);
    try std.testing.expect(std.mem.indexOf(u8, refused, "busy") != null);
    try std.testing.expect(host.inbox.snapshot().confirming);

    // An explicit resume is real: the flag drops and the revision moves again.
    const resumed = try dispatchJson(host, a, "{\"v\":20,\"id\":6,\"op\":\"confirming\",\"epoch\":1,\"active\":false}", 7);
    defer a.free(resumed);
    try std.testing.expect(!host.inbox.snapshot().confirming);
    try std.testing.expect((try snapshotRevision(a, resumed)) != paused_rev);

    // A granted takeover retires the previous owner's barrier.
    const again = try dispatchJson(host, a, "{\"v\":20,\"id\":7,\"op\":\"confirming\",\"epoch\":1,\"active\":true}", 7);
    defer a.free(again);
    try std.testing.expect(host.inbox.snapshot().confirming);
    const takeover = try dispatchJson(host, a, "{\"v\":20,\"id\":8,\"op\":\"attach\",\"write\":true,\"takeover\":true}", 8);
    defer a.free(takeover);
    try std.testing.expect(std.mem.indexOf(u8, takeover, "\"epoch\":2") != null);
    try std.testing.expect(!host.inbox.snapshot().confirming);
    // The old socket's epoch is dead, so it cannot re-open the barrier.
    const old = try dispatchJson(host, a, "{\"v\":20,\"id\":9,\"op\":\"confirming\",\"epoch\":1,\"active\":true}", 7);
    defer a.free(old);
    try std.testing.expect(std.mem.indexOf(u8, old, "stale_control") != null);
    try std.testing.expect(!host.inbox.snapshot().confirming);

    // EOF releases the controlling socket only; a non-owner EOF changes nothing.
    const paused_new = try dispatchJson(host, a, "{\"v\":20,\"id\":10,\"op\":\"confirming\",\"epoch\":2,\"active\":true}", 8);
    defer a.free(paused_new);
    try std.testing.expect(host.inbox.snapshot().confirming);
    host.disconnected(7);
    try std.testing.expect(host.inbox.snapshot().confirming);
    host.disconnected(8);
    try std.testing.expect(!host.inbox.snapshot().confirming);

    // A stale detach does not release; the live epoch does.
    const third = try dispatchJson(host, a, "{\"v\":20,\"id\":11,\"op\":\"attach\",\"write\":true}", 9);
    defer a.free(third);
    try std.testing.expect(std.mem.indexOf(u8, third, "\"epoch\":3") != null);
    const paused_third = try dispatchJson(host, a, "{\"v\":20,\"id\":12,\"op\":\"confirming\",\"epoch\":3,\"active\":true}", 9);
    defer a.free(paused_third);
    const stale_detach = try dispatchJson(host, a, "{\"v\":20,\"id\":13,\"op\":\"detach\",\"epoch\":3}", 7);
    defer a.free(stale_detach);
    try std.testing.expect(host.inbox.snapshot().confirming);
    const detach = try dispatchJson(host, a, "{\"v\":20,\"id\":14,\"op\":\"detach\",\"epoch\":3}", 9);
    defer a.free(detach);
    try std.testing.expect(!host.inbox.snapshot().confirming);

    try host.shutdown();
}
test "batch parent duration survives a saved session and cold history projection" {
    const Fixture = struct {
        const args = "{\"commands\":[{\"command\":\"printf first\"},{\"command\":\"printf second\"}]}";
        const block: p.Block = .{ .tool_call = .{ .id = "batch-id", .name = "bash", .arguments = args } };
        calls: usize = 0,
        measured: ?u64 = null,

        fn call(raw: *anyopaque, _: std.mem.Allocator, _: p.Request, _: p.ModelSink) !p.Outcome {
            const f: *@This() = @ptrCast(@alignCast(raw));
            f.calls += 1;
            return switch (f.calls) {
                1 => .{ .success = .{ .message = .{ .role = .assistant, .blocks = &.{block} }, .finish = .tool_calls } },
                2 => .{ .success = .{ .message = .{ .role = .assistant, .blocks = &.{.{ .text = "done" }} }, .finish = .stop } },
                else => error.UnexpectedRequest,
            };
        }
        fn emit(raw: ?*anyopaque, event: r.Event, _: *const p.Cancellation) !void {
            const f: *@This() = @ptrCast(@alignCast(raw.?));
            if (event == .tool_result) {
                try std.testing.expect(!event.tool_result.result.is_error and f.measured == null);
                f.measured = event.tool_result.result.duration_ms orelse return error.MissingLiveTime;
            }
        }
    };
    const a = std.testing.allocator;
    const io = std.testing.io;
    for ([_]bool{ false, true }) |old| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var path: [4096]u8 = undefined;
        const home = path[0..try tmp.dir.realPath(io, &path)];
        var env = std.process.Environ.Map.init(a);
        defer env.deinit();
        try env.put("HOME", home);
        try env.put("ARCHIVE_KEY", "offline-fixture");
        try tmp.dir.createDir(io, ".thin", .default_dir);
        try tmp.dir.writeFile(io, .{ .sub_path = ".thin/config.json", .data =
            \\{"llm":{"default":"archive/saved","providers":{"archive":{"base_url":"https://archive.invalid/v1","api_key_env":"ARCHIVE_KEY","models":{"saved":{"protocol":"chat","context_tokens":131072}}}}}}
        });
        const id = try ids.generate(io);
        var f: Fixture = .{};
        {
            var session = try Session.initWithOptions(a, io, &env, home, .{ .context = &f, .emit_fn = Fixture.emit }, .{ .session_id = id });
            defer session.deinit();
            const rt = &session.app.?.runtime;
            if (old) {
                // Old result has real child timings but no measured parent field.
                try rt.restoreCheckpoint(.{ .system = "saved", .selector = rt.selector, .estimator = .{}, .last_context_tokens = null, .permission_id = 1, .messages = &.{
                    .{ .role = .user, .blocks = &.{.{ .text = "old batch" }} },
                    .{ .role = .assistant, .blocks = &.{Fixture.block} },
                    .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "batch-id", .text = "{\"commands\":[{\"index\":1,\"command\":\"printf first\",\"duration_ms\":17},{\"index\":2,\"command\":\"printf second\",\"duration_ms\":23}]}" } }} },
                } });
            } else {
                rt.model = .{ .context = &f, .call_fn = Fixture.call };
                var cancel: p.Cancellation = .{};
                try std.testing.expectEqual(r.Status.success, (try rt.run("run the batch", &cancel)).status);
                try std.testing.expect(f.calls == 2 and f.measured != null);
            }
            try std.testing.expect(try session.saveOnExit());
        }
        // No runtime or executor on cold open; history is seeded from the lease.
        try env.put("ARCHIVE_KEY", "");
        const host = try SessionHost.init(a, io, &env, .{ .project = home, .id = id, .@"resume" = id, .owner = .foreground });
        defer host.deinit();
        try std.testing.expect(host.session.app == null);
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":1,\"op\":\"history\",\"limit\":8}", 1);
        defer a.free(frame);
        var doc = try parseJson(a, frame);
        defer doc.deinit();
        var rows: usize = 0;
        for (doc.value.object.get("entries").?.array.items) |entry| {
            if (!std.mem.eql(u8, entry.object.get("t").?.string, "tool_result")) continue;
            rows += 1;
            try std.testing.expect(std.mem.find(u8, entry.object.get("v").?.string, "duration_ms") != null);
            const ms = entry.object.get("ms").?;
            if (f.measured) |expected| try std.testing.expectEqual(@as(i64, @intCast(expected)), ms.integer) else try std.testing.expect(ms == .null);
        }
        try std.testing.expectEqual(@as(usize, 1), rows);
    }
}

test "seeded tool results replay as tool_result rows, not assistant text" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const project_len = try tmp.dir.realPath(io, &path_buffer);
    const project = path_buffer[0..project_len];
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", project);

    const id = try ids.generate(io);
    const host = try SessionHost.init(a, io, &env, .{ .project = project, .id = id, .owner = .daemon });
    defer host.deinit();

    const messages = [_]p.Message{
        .{ .role = .context, .blocks = &.{.{ .text = "prefix" }} },
        .{ .role = .user, .origin = .review_instruction, .blocks = &.{.{ .text = "question" }} },
        .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "orphan", .text = "private denial rationale", .denied = true, .is_error = true } }} },
        .{ .role = .assistant, .blocks = &.{ .{ .text = r.local_command_note }, .{ .tool_call = .{ .id = "local_command_8", .name = "read_file", .arguments = "{\"path\":\"src/main.zig\"}" } } } },
        .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "local_command_8", .text = "file body", .is_error = true } }} },
        .{ .role = .user, .blocks = &.{.{ .text = "question" }} }, // Same bytes submitted by the user remain visible.
        .{ .role = .user, .blocks = &.{.{ .text = "!printf hi" }} },
        .{ .role = .assistant, .origin = .local_command, .blocks = &.{
            .{ .text = "A different host explanation" },
            .{ .tool_call = .{ .id = "local_command_7", .name = "bash", .arguments = "{\"command\":\"printf hi\"}" } },
        } },
        .{ .role = .tool, .origin = .local_command, .blocks = &.{.{ .tool_result = .{ .call_id = "local_command_7", .text = "{\"stdout\":\"hi\"}" } }} },
    };
    const stats = [_]checkpoint.ToolStat{.{ .call_id = "local_command_8", .modified = 2, .added = 12, .removed = 3 }};
    host.seedHistory(&messages, &stats, &.{.{ .after_messages = 5, .status = .success, .files_edited = 0, .tool_calls = 1, .duration_ms = 321 }});

    const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":31,\"op\":\"history\",\"limit\":8}", 1);
    defer a.free(frame);
    var parsed = try parseJson(a, frame);
    defer parsed.deinit();
    const entries = parsed.value.object.get("entries").?.array.items;
    try std.testing.expectEqual(@as(usize, 8), entries.len);
    try std.testing.expectEqualStrings("finished", entries[3].object.get("t").?.string);
    try std.testing.expectEqual(@as(i64, 321), entries[3].object.get("duration_ms").?.integer);
    try std.testing.expectEqualStrings("user", entries[4].object.get("t").?.string);
    try std.testing.expectEqualStrings("question", entries[4].object.get("v").?.string);
    var user_rows: usize = 0;
    var assistant_rows: usize = 0;
    var tool_rows: usize = 0;
    var saw_paired = false;
    var saw_orphan = false;
    var saw_local = false;
    for (entries) |entry| {
        const kind = entry.object.get("t").?.string;
        if (std.mem.eql(u8, kind, "user")) user_rows += 1;
        if (std.mem.eql(u8, kind, "assistant")) assistant_rows += 1;
        if (!std.mem.eql(u8, kind, "tool_result")) continue;
        tool_rows += 1;
        // A saved tool message must never become assistant text again.
        try std.testing.expect(entry.object.get("blocks") == null);
        const name = entry.object.get("name").?.string;
        if (std.mem.eql(u8, entry.object.get("v").?.string, "file body")) {
            try std.testing.expectEqualStrings("read_file", name);
            try std.testing.expect(entry.object.get("is_error").?.bool);
            // Resumed rows keep their saved +A -D counters.
            const changes = entry.object.get("opts").?.object.get("changes").?.object;
            try std.testing.expectEqual(@as(i64, 12), changes.get("added").?.integer);
            try std.testing.expectEqual(@as(i64, 3), changes.get("removed").?.integer);
            try std.testing.expect(entry.object.get("local") == null);
            saw_paired = true;
        }
        if (std.mem.eql(u8, entry.object.get("v").?.string, "{\"stdout\":\"hi\"}")) {
            // A saved !command keeps its own row plus the local-output marker.
            try std.testing.expectEqualStrings("bash", name);
            try std.testing.expect(entry.object.get("local").?.bool);
            saw_local = true;
        }
        if (entry.object.get("denied")) |denied| {
            try std.testing.expect(denied.bool);
            try std.testing.expectEqualStrings("", entry.object.get("v").?.string);
            try std.testing.expect(std.mem.indexOf(u8, frame, "private denial rationale") == null);
            // A result without its call still replays; only the caption is lost.
            try std.testing.expectEqualStrings("", name);
            saw_orphan = true;
        }
    }
    // The !command wrapper is provenance, never a replayed assistant row.
    try std.testing.expect(std.mem.indexOf(u8, frame, "A different host explanation") == null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame, r.local_command_note));
    try std.testing.expectEqual(@as(usize, 2), user_rows);
    try std.testing.expectEqual(@as(usize, 2), assistant_rows);
    try std.testing.expectEqual(@as(usize, 3), tool_rows);
    try std.testing.expect(saw_paired and saw_orphan and saw_local);

    // Input recall is seeded from the same checkpoint rows even when display
    // history is later windowed or skipped.
    const snapshot_frame = try dispatchJson(host, a, "{\"v\":20,\"id\":32,\"op\":\"snapshot\"}", 1);
    defer a.free(snapshot_frame);
    var snapshot_doc = try parseJson(a, snapshot_frame);
    defer snapshot_doc.deinit();
    const recalled = snapshot_doc.value.object.get("snapshot").?.object.get("input_history").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), recalled.len);
    try std.testing.expectEqualStrings("question", recalled[0].string);
    try std.testing.expectEqualStrings("!printf hi", recalled[1].string);
}

test "cold tool ordinals honor end-only statistics and hidden review starts without claiming earlier users" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [4096]u8 = undefined;
    const project = buf[0..try tmp.dir.realPath(io, &buf)];
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", project);
    const user: p.Message = .{ .role = .user, .blocks = &.{.{ .text = "visible" }} };
    const review: p.Message = .{ .role = .user, .origin = .review_instruction, .blocks = &.{.{ .text = "hidden" }} };
    const Pair = struct {
        fn call(comptime id: []const u8) p.Message {
            return .{ .role = .assistant, .blocks = &.{.{ .tool_call = .{ .id = id, .name = "read_file", .arguments = "{}" } }} };
        }
        fn result(comptime id: []const u8) p.Message {
            return .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = id, .text = "ok" } }} };
        }
    };
    const messages = [_]p.Message{
        user,   Pair.call("a"), Pair.result("a"), user,           Pair.call("b"),   Pair.result("b"),
        review, Pair.call("c"), Pair.result("c"), Pair.call("d"), Pair.result("d"),
    };
    // Both an end-only v5 row and a measured review leave the older ordinary
    // prefix unattributed. The known end still separates a userless /retry.
    const end_only = [_]checkpoint.TurnStat{.{ .after_messages = 9, .status = .failed, .files_edited = null, .tool_calls = 1, .duration_ms = 27 }};
    var measured = end_only;
    measured[0].before_messages = 6;
    var retry_only = end_only;
    retry_only[0].before_messages = 9; // No preceding statistic or new user, but an observed start.
    retry_only[0].after_messages = messages.len;
    for ([_][]const checkpoint.TurnStat{ &measured, &end_only, &retry_only, &.{} }, [_][4]u64{ .{ 1, 1, 1, 1 }, .{ 1, 1, 1, 1 }, .{ 1, 1, 1, 1 }, .{ 1, 1, 1, 2 } }) |turns, expected| {
        const host = try SessionHost.init(a, io, &env, .{ .project = project, .id = try ids.generate(io), .owner = .daemon });
        defer host.deinit();
        host.seedHistory(&messages, &.{}, turns);
        var tools: usize = 0;
        var users: usize = 0;
        var terminals: usize = 0;
        for (host.history.items.items) |entry| {
            var decoded = try protocol.decodeEvent(a, entry.json);
            defer decoded.deinit();
            switch (decoded.event) {
                .tool_result => {
                    try std.testing.expect(tools < expected.len);
                    try std.testing.expectEqual(expected[tools], decoded.tool_ordinal.?);
                    tools += 1;
                },
                .user_committed => |u| {
                    try std.testing.expectEqualStrings("visible", u.text);
                    try std.testing.expectEqual(@as(u64, 0), decoded.tool_ordinal.?);
                    users += 1;
                },
                .finished => |t| {
                    try std.testing.expect(t.archived_summary and t.status == .failed and t.files_edited == null);
                    try std.testing.expectEqual(@as(u32, 1), t.tool_calls);
                    try std.testing.expectEqual(@as(u64, 27), t.duration_ms.?);
                    terminals += 1;
                },
                .assistant_committed => {},
                else => return error.UnexpectedEvent,
            }
        }
        try std.testing.expectEqual(expected.len, tools);
        try std.testing.expectEqual(@as(usize, 2), users);
        try std.testing.expectEqual(turns.len, terminals);
    }
}

test "v4 prefix keeps per-user ordinals after continuing with a measured steering turn and reopening v5" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    // Actual v4 payload: two complete ordinary turns, one measured bash batch.
    const user: p.Message = .{ .role = .user, .blocks = &.{.{ .text = "same words" }} };
    const reply: p.Message = .{ .role = .assistant, .blocks = &.{.{ .text = "done" }} };
    const prefix = [_]p.Message{
        user,
        .{ .role = .assistant, .blocks = &.{.{ .tool_call = .{ .id = "a", .name = "read_file", .arguments = "{}" } }} },
        .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "a", .text = "ok" } }} },
        reply,
        user,
        .{ .role = .assistant, .blocks = &.{.{ .tool_call = .{ .id = "b", .name = "bash", .arguments = "{\"commands\":[{\"command\":\"job\"}]}" } }} },
        .{ .role = .tool, .blocks = &.{.{ .tool_result = .{ .call_id = "b", .batch_duration_ms = 7, .text = "{\"commands\":[{\"index\":1,\"command\":\"job\",\"exit_code\":0}]}" } }} },
        reply,
    };
    const v4 = try checkpoint.encode(a, .{ .messages = &prefix, .system = "system", .selector = .init(.chat), .estimator = .{}, .last_context_tokens = null, .permission_id = 0 });
    defer a.free(v4);
    try std.testing.expect(std.mem.find(u8, v4, "\"version\":4,") != null);
    const old = try checkpoint.decode(a, v4);
    defer old.deinit();
    var box: inbox_mod.Inbox = .{};
    defer box.deinit();
    const Fake = struct {
        box: *inbox_mod.Inbox,
        calls: usize = 0,

        fn call(raw: *anyopaque, _: std.mem.Allocator, _: p.Request, _: p.ModelSink) !p.Outcome {
            const f: *@This() = @ptrCast(@alignCast(raw));
            f.calls += 1;
            const blocks: []const p.Block = switch (f.calls) {
                1 => &.{.{ .tool_call = .{ .id = "c", .name = "read_file", .arguments = "{}" } }},
                2 => &.{.{ .tool_call = .{ .id = "d", .name = "read_file", .arguments = "{}" } }},
                3 => &.{.{ .text = "done" }},
                else => return error.UnexpectedRequest,
            };
            return .{ .success = .{ .finish = if (f.calls == 3) .stop else .tool_calls, .message = .{ .role = .assistant, .blocks = blocks } } };
        }
        fn prepare(raw: *anyopaque, _: std.mem.Allocator, tool: p.ToolCall) !r.Prepared {
            return .{ .payload = raw, .description = tool.id };
        }
        fn execute(raw: *anyopaque, _: std.mem.Allocator, prepared: r.Prepared, _: *const p.Cancellation) !r.Execution {
            const f: *@This() = @ptrCast(@alignCast(raw));
            if (std.mem.eql(u8, prepared.description, "c")) _ = try f.box.enqueueForRun(std.testing.allocator, .steering, "same words");
            return .{ .text = "ok" };
        }
    };
    var fake: Fake = .{ .box = &box };
    const config: cfg.Config = .{ .provider = .{ .base_url = "https://fixture.invalid/v1" }, .model = .{ .name = "fixture", .protocol = .chat, .context_tokens = 65536 } };
    var rt = try r.Runtime.init(a, io, &config, .{ .context = &fake, .call_fn = Fake.call }, .{ .context = &fake, .schemas = &.{}, .prepare_fn = Fake.prepare, .execute_fn = Fake.execute }, .{}, "");
    defer rt.deinit();
    try rt.restoreCheckpoint(old.value);
    rt.inbox = &box;
    var cancel: p.Cancellation = .{};
    try std.testing.expectEqual(r.Status.success, (try rt.run("same words", &cancel)).status);
    const v5 = try checkpoint.encode(a, try rt.checkpoint());
    defer a.free(v5);
    try std.testing.expect(std.mem.find(u8, v5, "\"version\":5,") != null);
    const saved = try checkpoint.decode(a, v5);
    defer saved.deinit();
    try std.testing.expectEqual(@as(usize, 1), saved.value.turn_stats.len);
    try std.testing.expectEqual(@as(?usize, prefix.len), saved.value.turn_stats[0].before_messages);
    try std.testing.expectEqual(saved.value.messages.len, saved.value.turn_stats[0].after_messages);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const project = path[0..try tmp.dir.realPath(io, &path)];
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", project);
    for ([_]checkpoint.State{ old.value, saved.value }, [_][]const u64{ &.{ 1, 1 }, &.{ 1, 1, 1, 2 } }) |state, expected| {
        const host = try SessionHost.init(a, io, &env, .{ .project = project, .id = try ids.generate(io), .owner = .daemon });
        defer host.deinit();
        host.seedHistory(state.messages, &.{}, state.turn_stats);
        var tools: usize = 0;
        var users: usize = 0;
        var completions: usize = 0;
        for (host.history.items.items) |entry| {
            var decoded = try protocol.decodeEvent(a, entry.json);
            defer decoded.deinit();
            switch (decoded.event) {
                .tool_result => {
                    try std.testing.expect(tools < expected.len);
                    try std.testing.expectEqual(expected[tools], decoded.tool_ordinal.?);
                    tools += 1;
                },
                .user_committed => {
                    // All four inputs have identical text. Only the last is steering.
                    try std.testing.expectEqual(@as(u64, @intFromBool(users == 3)), decoded.tool_ordinal.?);
                    users += 1;
                },
                .finished => |t| {
                    try std.testing.expect(t.archived_summary and t.status == .success and t.tool_calls == 2);
                    completions += 1;
                },
                else => {},
            }
        }
        try std.testing.expectEqual(expected.len, tools);
        try std.testing.expectEqual(expected.len, users);
        try std.testing.expectEqual(state.turn_stats.len, completions); // No fabricated v4 statistics.
    }
}

test "history reply is valid JSON with truncated outside the entries array" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const project_len = try tmp.dir.realPath(io, &path_buffer);
    const project = path_buffer[0..project_len];
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", project);

    const id = try ids.generate(io);
    const host = try SessionHost.init(a, io, &env, .{ .project = project, .id = id, .owner = .daemon });
    defer host.deinit();

    // Startup canonical rows, exactly as a restored checkpoint publishes them.
    const messages = [_]p.Message{
        .{ .role = .context, .blocks = &.{.{ .text = "machine prefix must not be displayed" }} },
        .{ .role = .user, .blocks = &.{.{ .text = "first question" }} },
        .{ .role = .assistant, .blocks = &.{.{ .text = "first answer" }} },
    };
    host.seedHistory(&messages, &.{}, &.{});
    try std.testing.expect(host.history.items.items.len == 2);

    const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":21,\"op\":\"history\",\"limit\":4}", 1);
    defer a.free(frame);
    var parsed = try parseJson(a, frame);
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expect(object.get("ok").?.bool);
    try std.testing.expect(object.get("truncated") != null);
    try std.testing.expectEqual(std.json.Value{ .bool = false }, object.get("truncated").?);
    const entries = object.get("entries").?.array.items;
    var saw_user = false;
    var saw_assistant = false;
    var saw_prefix = false;
    for (entries) |entry| {
        const kind = entry.object.get("t").?.string;
        if (std.mem.eql(u8, kind, "user")) {
            const value = entry.object.get("v").?;
            if (std.mem.eql(u8, value.string, "first question")) saw_user = true;
        }
        if (std.mem.eql(u8, kind, "assistant")) {
            const blocks = entry.object.get("blocks").?.array.items;
            for (blocks) |block| {
                const text = block.object.get("v") orelse continue;
                if (std.mem.eql(u8, text.string, "first answer")) saw_assistant = true;
                if (std.mem.indexOf(u8, text.string, "machine prefix") != null) saw_prefix = true;
            }
        }
    }
    try std.testing.expect(saw_user and saw_assistant and !saw_prefix);
    try std.testing.expect(object.get("base").?.integer > 0);

    // Each draft independently reports actual lost bytes in both projections,
    // without relying on a fatal error or a clipped history frame.
    for ([_]*Draft{ &host.partial_text, &host.partial_reasoning }) |draft| {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
        draft.allocator = failing.allocator();
        defer draft.allocator = a;
        try std.testing.expectError(error.OutOfMemory, draft.append("lost"));
        const history_frame = try dispatchJson(host, a, "{\"v\":20,\"id\":22,\"op\":\"history\"}", 1);
        defer a.free(history_frame);
        const history_doc = try parseJson(a, history_frame);
        defer history_doc.deinit();
        try std.testing.expect(history_doc.value.object.get("truncated").?.bool);
        const snapshot_frame = try dispatchJson(host, a, "{\"v\":20,\"id\":23,\"op\":\"snapshot\"}", 1);
        defer a.free(snapshot_frame);
        const snapshot_doc = try parseJson(a, snapshot_frame);
        defer snapshot_doc.deinit();
        try std.testing.expect(snapshot_doc.value.object.get("snapshot").?.object.get("truncated").?.bool);
        draft.reset();
    }
}
test "bridge display metadata is stored and the approval detail survives reconnect" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const project_len = try tmp.dir.realPath(io, &path_buffer);
    const project = path_buffer[0..project_len];
    var environ = std.process.Environ.Map.init(a);
    defer environ.deinit();
    try environ.put("HOME", project);

    const id = try ids.generate(io);
    const host = try SessionHost.init(a, io, &environ, .{ .project = project, .id = id, .owner = .daemon });
    defer host.deinit();

    // A truncated canonical array must keep both flags in the stored ring.
    const blocks = try a.alloc(p.Block, 257);
    defer a.free(blocks);
    for (blocks) |*block| block.* = .{ .text = "x" };
    host.observe(.{ .assistant_committed = blocks }, true, false);
    const stored = host.history.items.items[host.history.items.items.len - 1].json;
    try std.testing.expect(std.mem.indexOf(u8, stored, "\"disp_trunc\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, stored, "\"canon_complete\":false") != null);
    // Stored events are epoch-free: old history replays after takeover.
    try std.testing.expect(std.mem.indexOf(u8, stored, "\"epoch\":0") != null);

    // These live notices seal the rolling tool stage; replay needs the same boundaries.
    host.observe(.{ .fallback = .chat }, false, true);
    host.observe(.{ .compaction_skipped = .{ .reason = .recent } }, false, true);
    host.setPending(9, "bash", "rm -rf /var/tmp/x");
    const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":22,\"op\":\"history\"}", 1);
    defer a.free(frame);
    var parsed = try parseJson(a, frame);
    defer parsed.deinit();
    var saw_permission = false;
    var boundaries: usize = 0;
    for (parsed.value.object.get("entries").?.array.items) |entry| {
        const tag = entry.object.get("t").?.string;
        if (std.mem.eql(u8, tag, "fallback")) {
            try std.testing.expectEqual(@as(usize, 0), boundaries);
            boundaries += 1;
        }
        if (std.mem.eql(u8, tag, "compaction_skipped")) {
            try std.testing.expectEqual(@as(usize, 1), boundaries);
            boundaries += 1;
        }
        if (!std.mem.eql(u8, tag, "permission")) continue;
        try std.testing.expectEqual(@as(i64, 9), entry.object.get("id").?.integer);
        try std.testing.expectEqualStrings("bash", entry.object.get("name").?.string);
        try std.testing.expectEqualStrings("rm -rf /var/tmp/x", entry.object.get("desc").?.string);
        saw_permission = true;
    }
    try std.testing.expect(saw_permission);
    try std.testing.expectEqual(@as(usize, 2), boundaries);
    host.clearPending();
}
test "long approval detail survives reconnect whole and stays approvable" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const project_len = try tmp.dir.realPath(io, &path_buffer);
    const project = path_buffer[0..project_len];
    var environ = std.process.Environ.Map.init(a);
    defer environ.deinit();
    try environ.put("HOME", project);

    const id = try ids.generate(io);
    const host = try SessionHost.init(a, io, &environ, .{ .project = project, .id = id, .owner = .daemon });
    defer host.deinit();

    // 12 KiB of a real destructive command: far past the old 4096 display
    // bound but inside the Bridge's 64 KiB per-event budget.
    const command = try a.alloc(u8, 1024 * 1024 + 123);
    defer a.free(command);
    @memset(command, 'x');
    @memcpy(command[0.."rm -rf /".len], "rm -rf /");
    @memcpy(command[command.len - 3 ..], "-rf");

    const runtime_host = host.bridge.host();
    try runtime_host.emit_fn(runtime_host.context, .{ .permission = .{ .id = 1, .tool_name = "bash", .description = command } }, &host.cancel);
    host.pump(0);
    try std.testing.expectEqual(@as(?u64, 1), host.pending_permission);
    try std.testing.expectEqual(command.len, host.pending_desc.?.len);

    // A reconnected viewer sees the whole command and no clipping marker.
    const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":80,\"op\":\"history\"}", 1);
    defer a.free(frame);
    var parsed = try parseJson(a, frame);
    defer parsed.deinit();
    var seen = false;
    for (parsed.value.object.get("entries").?.array.items) |entry| {
        if (!std.mem.eql(u8, entry.object.get("t").?.string, "permission")) continue;
        const desc = entry.object.get("desc").?.string;
        try std.testing.expect(command.len > 4096);
        try std.testing.expectEqualStrings(command, desc);
        try std.testing.expect(entry.object.get("disp_trunc") == null);
        seen = true;
    }
    try std.testing.expect(seen);

    // Offline approval of an untruncated dangerous request still works.
    const attach = try dispatchJson(host, a, "{\"v\":20,\"id\":81,\"op\":\"attach\",\"write\":true}", 1);
    defer a.free(attach);
    const granted = try dispatchJson(host, a, "{\"v\":20,\"id\":82,\"op\":\"approve\",\"epoch\":1,\"permission_id\":1,\"allow\":true}", 1);
    defer a.free(granted);
    try std.testing.expect(std.mem.indexOf(u8, granted, "\"ok\":true") != null);
}
test "live review submit runs as review without publishing its internal user row" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const project = path[0..try tmp.dir.realPath(io, &path)];
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", project);
    const host = try SessionHost.init(a, io, &env, .{ .project = project, .id = try ids.generate(io), .owner = .foreground });
    defer host.deinit();
    try host.connection.configureProvider(.deepseek, "fake-review-key");
    const Model = struct {
        fn call(_: *anyopaque, _: std.mem.Allocator, _: p.Request, _: p.ModelSink) !p.Outcome {
            return .{ .success = .{ .message = .{ .role = .assistant, .blocks = &.{.{ .text = "findings" }} }, .finish = .stop } };
        }
    };
    host.session.app.?.runtime.model = .{ .context = host, .call_fn = Model.call };
    a.free(try dispatchJson(host, a, "{\"v\":20,\"id\":1,\"op\":\"attach\",\"write\":true}", 7));
    const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":2,\"op\":\"submit\",\"epoch\":1,\"req\":32,\"kind\":\"review\",\"text\":\"internal template\"}", 7);
    defer a.free(frame);
    var reply = try parseJson(a, frame);
    defer reply.deinit();
    try std.testing.expect(reply.value.object.get("accepted").?.bool);
    try std.testing.expect(host.task.?.job.kind == .review);
    try std.testing.expectEqual(@as(usize, 0), host.input_history.items.len);
    try std.testing.expectEqual(@as(usize, 0), host.history.items.items.len);
}

test "manual retry submit consumes only the failed step and a lost receipt cannot replay it" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const Fixture = struct {
        calls: usize = 0,
        fn call(raw: *anyopaque, _: std.mem.Allocator, req: p.Request, _: p.ModelSink) !p.Outcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            if (self.calls == 1) return .{ .failure = .{ .kind = .timeout, .exhausted_pre_send = .pre_timeout, .message = "fixture" } };
            try std.testing.expectEqual(@as(usize, 2), self.calls);
            var count: usize = 0;
            for (req.messages) |message| if (message.role == .user) {
                count += 1;
                try std.testing.expectEqualStrings("original", message.blocks[0].text);
            };
            try std.testing.expectEqual(@as(usize, 1), count);
            return .{ .success = .{ .message = .{ .role = .assistant, .blocks = &.{.{ .text = "done" }} }, .finish = .stop } };
        }
        fn expectCompletions(a_: std.mem.Allocator, frame: []u8, key: []const u8, expected: []const r.Status) !void {
            defer a_.free(frame);
            var doc = try parseJson(a_, frame);
            defer doc.deinit();
            var count: usize = 0;
            for (doc.value.object.get(key).?.array.items) |row| {
                if (!std.mem.eql(u8, row.object.get("t").?.string, "finished")) continue;
                try std.testing.expect(count < expected.len);
                try std.testing.expectEqualStrings(@tagName(expected[count]), row.object.get("status").?.string);
                try std.testing.expect(row.object.get("duration_ms").? == .integer);
                try std.testing.expectEqual(expected[count] == .failed, if (row.object.get("retry_available")) |v| v.bool else false);
                count += 1;
            }
            try std.testing.expectEqual(expected.len, count);
        }
        fn join(host: *SessionHost) !void {
            const start = Io.Clock.awake.now(host.io);
            while (host.task != null) {
                if (start.untilNow(host.io, .awake).toMilliseconds() > 5000) return error.TestTimeout;
                host.pump(0);
                try Io.sleep(host.io, .fromMilliseconds(1), .awake);
            }
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const home = path[0..try tmp.dir.realPath(io, &path)];
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    var fixture: Fixture = .{};
    const host = try SessionHost.init(a, io, &env, .{ .project = home, .id = try ids.generate(io), .owner = .foreground });
    defer host.deinit();
    try host.connection.configureProvider(.deepseek, "fake-manual-key");
    host.session.app.?.runtime.model = .{ .context = &fixture, .call_fn = Fixture.call };
    a.free(try dispatchJson(host, a, "{\"v\":20,\"id\":1,\"op\":\"attach\",\"write\":true}", 7));
    try std.testing.expectError(error.NoRetryAvailable, host.startTask(.retry, ""));
    a.free(try dispatchJson(host, a, "{\"v\":20,\"id\":2,\"op\":\"submit\",\"epoch\":1,\"req\":41,\"kind\":\"prompt\",\"text\":\"original\"}", 7));
    try std.testing.expectError(error.Busy, host.startTask(.retry, ""));
    try Fixture.join(host);
    // An unacknowledged completion belongs only to the ordered page, never
    // prematurely to the restored baseline (where it would draw a second summary).
    try Fixture.expectCompletions(a, try host.watchBaseline(a, 10, 1), "entries", &.{});
    const page = (try host.watchEvents(a, 11, 1, 0)).?;
    try Fixture.expectCompletions(a, page.frame, "events", &.{.failed});
    try host.watchOffered(1, page.through);
    _ = try host.watchAcknowledgeRange(1, 0, page.through);
    try Fixture.expectCompletions(a, try host.watchBaseline(a, 12, 1), "entries", &.{.failed});
    try std.testing.expectError(error.InvalidInput, host.startTask(.retry, "not a prompt"));
    const retry_request = "{\"v\":20,\"id\":3,\"op\":\"submit\",\"epoch\":1,\"req\":42,\"kind\":\"retry\",\"text\":\"\"}";
    a.free(try dispatchJson(host, a, retry_request, 7));
    try Fixture.join(host);
    try Fixture.expectCompletions(a, try host.watchBaseline(a, 13, 1), "entries", &.{.failed});
    const after_retry = (try host.watchEvents(a, 14, 1, page.through)).?;
    try Fixture.expectCompletions(a, after_retry.frame, "events", &.{.success});
    try host.watchOffered(1, after_retry.through);
    _ = try host.watchAcknowledgeRange(1, 0, after_retry.through);
    try Fixture.expectCompletions(a, try host.watchBaseline(a, 15, 1), "entries", &.{ .failed, .success });
    try Fixture.expectCompletions(a, try host.historyFrame(a, 16, null, true), "entries", &.{ .failed, .success });
    const replay = try dispatchJson(host, a, retry_request, 7);
    defer a.free(replay);
    var parsed = try parseJson(a, replay);
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("duplicate").?.bool and parsed.value.object.get("accepted").?.bool);
    try std.testing.expect(host.task == null and fixture.calls == 2);
    try std.testing.expectEqual(@as(usize, 1), host.input_history.items.len);
    try std.testing.expectEqualStrings("original", host.input_history.items[0]);
    try std.testing.expectError(error.NoRetryAvailable, host.startTask(.retry, ""));
}

test "host reconciles late stop before live and history retry guidance but not after release" {
    const Fixture = struct {
        fn fail(_: *anyopaque, _: std.mem.Allocator, _: p.Request, _: p.ModelSink) !p.Outcome {
            return .{ .failure = .{ .kind = .transport, .exhausted_pre_send = .pre_connect, .message = "fixture" } };
        }
    };
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [4096]u8 = undefined;
    const project = path[0..try tmp.dir.realPath(io, &path)];
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", project);
    const host = try SessionHost.init(a, io, &env, .{ .project = project, .id = try ids.generate(io), .owner = .foreground });
    defer host.deinit();
    try host.connection.configureProvider(.deepseek, "fixture-key");
    const rt = &host.session.app.?.runtime;
    rt.model = .{ .context = host, .call_fn = Fixture.fail };
    a.free(try dispatchJson(host, a, "{\"v\":20,\"id\":1,\"op\":\"attach\",\"write\":true}", 7));
    var stop = try protocol.parseRequest(a, "{\"v\":20,\"id\":2,\"op\":\"cancel\",\"epoch\":1}");
    defer stop.deinit();
    for ([_]bool{ true, false }) |late_stop| {
        _ = try host.startTask(.prompt, "original");
        const owned = &host.task.?;
        owned.future.await(io);
        owned.joined = true;
        try std.testing.expect((try owned.job.result()).retry_available and rt.canRetry());
        // Place the control action after worker completion and before owner reap.
        if (late_stop) a.free(try host.handleCancel(a, &stop, 7));
        host.pump(0);
        try std.testing.expect(host.task == null);
        if (!late_stop) a.free(try host.handleCancel(a, &stop, 7));
        try std.testing.expectEqual(!late_stop, rt.canRetry());
        for ([_][]const u8{ host.events.items.items[host.events.items.items.len - 1].json, host.history.items.items[host.history.items.items.len - 1].json }) |bytes| {
            var event = try protocol.decodeEvent(a, bytes);
            defer event.deinit();
            try std.testing.expect(event.event == .finished and event.event.finished.status == .failed);
            try std.testing.expectEqual(!late_stop, event.event.finished.retry_available);
        }
    }
}

test "submit receipt nonce is bound to kind and exact content" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const project_len = try tmp.dir.realPath(io, &path_buffer);
    const project = path_buffer[0..project_len];
    var environ = std.process.Environ.Map.init(a);
    defer environ.deinit();
    try environ.put("HOME", project);

    const id = try ids.generate(io);
    const host = try SessionHost.init(a, io, &environ, .{ .project = project, .id = id, .owner = .daemon });
    defer host.deinit();

    // Attach a controller epoch on connection 1.
    {
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":30,\"op\":\"attach\",\"write\":true}", 1);
        defer a.free(frame);
    }
    const zero = try dispatchJson(host, a, "{\"v\":20,\"id\":35,\"op\":\"submit\",\"epoch\":1,\"req\":0,\"kind\":\"prompt\",\"text\":\"alpha\"}", 1);
    defer a.free(zero);
    var parsed_zero = try parseJson(a, zero);
    defer parsed_zero.deinit();
    try std.testing.expect(!parsed_zero.value.object.get("ok").?.bool);
    try std.testing.expectEqualStrings("protocol", parsed_zero.value.object.get("err").?.string);
    try std.testing.expectEqual(@as(usize, 0), host.submissions.receipt_next);
    try std.testing.expect(host.task == null);

    const first = try dispatchJson(host, a, "{\"v\":20,\"id\":31,\"op\":\"submit\",\"epoch\":1,\"req\":77,\"kind\":\"prompt\",\"text\":\"alpha\"}", 1);
    defer a.free(first);
    // No credentials: the task is rejected but the rejection is recorded.
    try std.testing.expect(std.mem.indexOf(u8, first, "\"ok\":false") != null);

    const replay = try dispatchJson(host, a, "{\"v\":20,\"id\":32,\"op\":\"submit\",\"epoch\":1,\"req\":77,\"kind\":\"prompt\",\"text\":\"alpha\"}", 1);
    defer a.free(replay);
    var parsed_replay = try parseJson(a, replay);
    defer parsed_replay.deinit();
    try std.testing.expect(parsed_replay.value.object.get("ok").?.bool);
    try std.testing.expect(!parsed_replay.value.object.get("accepted").?.bool);
    try std.testing.expect(parsed_replay.value.object.get("duplicate").?.bool);

    // Same nonce, different content/kind: rejected instead of "already accepted".
    const other_text = try dispatchJson(host, a, "{\"v\":20,\"id\":33,\"op\":\"submit\",\"epoch\":1,\"req\":77,\"kind\":\"prompt\",\"text\":\"beta\"}", 1);
    defer a.free(other_text);
    try std.testing.expect(std.mem.indexOf(u8, other_text, "invalid_input") != null);
    const other_kind = try dispatchJson(host, a, "{\"v\":20,\"id\":34,\"op\":\"submit\",\"epoch\":1,\"req\":77,\"kind\":\"compact\",\"text\":\"alpha\"}", 1);
    defer a.free(other_kind);
    try std.testing.expect(std.mem.indexOf(u8, other_kind, "invalid_input") != null);
}
test "history retains full multi MiB content and live pages preserve exact continuation" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const project_len = try tmp.dir.realPath(io, &path_buffer);
    const project = path_buffer[0..project_len];
    var environ = std.process.Environ.Map.init(a);
    defer environ.deinit();
    try environ.put("HOME", project);

    const id = try ids.generate(io);
    const host = try SessionHost.init(a, io, &environ, .{ .project = project, .id = id, .owner = .daemon });
    defer host.deinit();

    const chunk = try a.alloc(u8, 60 * 1024);
    defer a.free(chunk);
    @memset(chunk, 'a');
    for (0..40) |_| {
        const json = try protocol.encodeEventMeta(a, .{ .user_committed = .{ .id = 1, .text = chunk } }, .{ .epoch = 0, .truncated = false, .canonical_complete = true });
        try host.history.push(host.takeSeq(), json);
        const text_json = try protocol.encodeEventMeta(a, .{ .text = chunk }, .{ .epoch = 0, .truncated = false, .canonical_complete = true });
        try host.events.push(host.takeSeq(), text_json);
    }

    const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":40,\"op\":\"history\",\"limit\":32}", 1);
    defer a.free(frame);
    try std.testing.expect(frame.len <= protocol.max_response);
    var parsed = try parseJson(a, frame);
    defer parsed.deinit();
    try std.testing.expect(!parsed.value.object.get("truncated").?.bool);
    try std.testing.expect(frame.len > 1024 * 1024);
    const history_entries = parsed.value.object.get("entries").?.array.items;
    try std.testing.expectEqual(@as(usize, 40), history_entries.len);
    for (history_entries) |entry| try std.testing.expectEqualStrings(chunk, entry.object.get("v").?.string);

    const events = try dispatchJson(host, a, "{\"v\":20,\"id\":41,\"op\":\"events\",\"since\":0,\"max\":32}", 1);
    defer a.free(events);
    try std.testing.expect(events.len <= protocol.max_response);
    var events_parsed = try parseJson(a, events);
    defer events_parsed.deinit();
    try std.testing.expect(events_parsed.value.object.get("truncated").?.bool);
    const page_entries = events_parsed.value.object.get("events").?.array.items;
    try std.testing.expectEqual(@as(usize, 32), page_entries.len);
    for (page_entries) |entry| try std.testing.expectEqualStrings(chunk, entry.object.get("v").?.string);
    const next = events_parsed.value.object.get("next").?.integer;
    try std.testing.expect(next > 0);
    const followup_request = try std.fmt.allocPrint(a, "{{\"v\":20,\"id\":42,\"op\":\"events\",\"since\":{d},\"max\":32}}", .{next});
    defer a.free(followup_request);
    const followup = try dispatchJson(host, a, followup_request, 1);
    defer a.free(followup);
    var tail = try parseJson(a, followup);
    defer tail.deinit();
    try std.testing.expect(!tail.value.object.get("truncated").?.bool);
    try std.testing.expectEqual(@as(usize, 8), tail.value.object.get("events").?.array.items.len);
    for (tail.value.object.get("events").?.array.items) |entry| try std.testing.expectEqualStrings(chunk, entry.object.get("v").?.string);
}
test "direct input is history-only while queued input is rendered exactly once" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const project_len = try tmp.dir.realPath(io, &path_buffer);
    const project = path_buffer[0..project_len];
    var environ = std.process.Environ.Map.init(a);
    defer environ.deinit();
    try environ.put("HOME", project);

    const id = try ids.generate(io);
    const host = try SessionHost.init(a, io, &environ, .{ .project = project, .id = id, .owner = .daemon });
    defer host.deinit();

    _ = host.noteSubmittedUser("direct prompt");
    host.noteQueuedUser(11, "queued follow-up");

    // The direct prompt is canonical history but was never echoed as an event.
    var direct_in_events = false;
    for (host.events.items.items) |entry| {
        if (std.mem.indexOf(u8, entry.json, "direct prompt") != null) direct_in_events = true;
    }
    try std.testing.expect(!direct_in_events);

    const queued_events = blk: {
        var count: usize = 0;
        for (host.events.items.items) |entry| {
            if (std.mem.indexOf(u8, entry.json, "queued follow-up") != null) count += 1;
        }
        break :blk count;
    };
    try std.testing.expectEqual(@as(usize, 1), queued_events);

    const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":50,\"op\":\"history\",\"limit\":8}", 1);
    defer a.free(frame);
    var parsed = try parseJson(a, frame);
    defer parsed.deinit();
    var direct_rows: usize = 0;
    var queued_rows: usize = 0;
    for (parsed.value.object.get("entries").?.array.items) |entry| {
        const value = entry.object.get("v") orelse continue;
        const text = switch (value) {
            .string => |bytes| bytes,
            else => continue,
        };
        if (std.mem.eql(u8, text, "direct prompt")) direct_rows += 1;
        if (std.mem.eql(u8, text, "queued follow-up")) queued_rows += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), direct_rows);
    try std.testing.expectEqual(@as(usize, 1), queued_rows);
}
test "history baseline keeps newest rows within a byte budget" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const project_len = try tmp.dir.realPath(io, &path_buffer);
    const project = path_buffer[0..project_len];
    var environ = std.process.Environ.Map.init(a);
    defer environ.deinit();
    try environ.put("HOME", project);

    const id = try ids.generate(io);
    const host = try SessionHost.init(a, io, &environ, .{ .project = project, .id = id, .owner = .daemon });
    defer host.deinit();

    for (0..10) |i| {
        var text_buf: [16]u8 = undefined;
        const text = try std.fmt.bufPrint(&text_buf, "item-{d}", .{i});
        const json = try protocol.encodeEventMeta(a, .{ .user_committed = .{ .id = @intCast(i + 1), .text = text } }, .{ .epoch = 0, .truncated = false, .canonical_complete = true });
        try host.history.push(host.takeSeq(), json);
    }

    host.test_history_budget = 300;
    const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":70,\"op\":\"history\"}", 1);
    defer a.free(frame);
    var parsed = try parseJson(a, frame);
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("truncated").?.bool);
    const entries = parsed.value.object.get("entries").?.array.items;
    try std.testing.expect(entries.len > 0 and entries.len < 10);
    try std.testing.expectEqualStrings("item-9", entries[entries.len - 1].object.get("v").?.string);
}
test "accepted queue entries are kept when no runtime can start them" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const project_len = try tmp.dir.realPath(io, &path_buffer);
    const project = path_buffer[0..project_len];
    var environ = std.process.Environ.Map.init(a);
    defer environ.deinit();
    try environ.put("HOME", project);

    const id = try ids.generate(io);
    const host = try SessionHost.init(a, io, &environ, .{ .project = project, .id = id, .owner = .daemon });
    defer host.deinit();

    const attach = try dispatchJson(host, a, "{\"v\":20,\"id\":60,\"op\":\"attach\",\"write\":true}", 1);
    defer a.free(attach);
    const queued = try dispatchJson(host, a, "{\"v\":20,\"id\":61,\"op\":\"enqueue\",\"epoch\":1,\"kind\":\"follow_up\",\"text\":\"next step\"}", 1);
    defer a.free(queued);
    try std.testing.expect(std.mem.indexOf(u8, queued, "\"ok\":true") != null);
    try std.testing.expectEqual(@as(usize, 1), host.inbox.snapshot().follow_up);

    // No configured Runtime: the pump must not drop or duplicate the message.
    host.pump(0);
    try std.testing.expectEqual(@as(usize, 1), host.inbox.snapshot().follow_up);
    try std.testing.expect(host.task == null);
}
test "snapshot reply encodes caller-owned queued previews consistently" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const project_len = try tmp.dir.realPath(io, &path_buffer);
    const project = path_buffer[0..project_len];
    var environ = std.process.Environ.Map.init(a);
    defer environ.deinit();
    try environ.put("HOME", project);

    const id = try ids.generate(io);
    const host = try SessionHost.init(a, io, &environ, .{ .project = project, .id = id, .owner = .daemon });
    defer host.deinit();

    const attach = try dispatchJson(host, a, "{\"v\":20,\"id\":80,\"op\":\"attach\",\"write\":true}", 1);
    defer a.free(attach);
    var attach_parsed = try parseJson(a, attach);
    defer attach_parsed.deinit();
    try std.testing.expectEqual(@as(i64, 1), attach_parsed.value.object.get("epoch").?.integer);

    const expected = [_][]const u8{ "第一条 \"引号\" 预览", "第二条 中文 \"quotes\" 预览" };
    const enqueued = [_][]const u8{
        "{\"v\":20,\"id\":81,\"op\":\"enqueue\",\"epoch\":1,\"kind\":\"steering\",\"text\":\"第一条 \\\"引号\\\" 预览\"}",
        "{\"v\":20,\"id\":82,\"op\":\"enqueue\",\"epoch\":1,\"kind\":\"follow_up\",\"text\":\"第二条 中文 \\\"quotes\\\" 预览\"}",
    };
    for (enqueued) |request| {
        const reply = try dispatchJson(host, a, request, 1);
        defer a.free(reply);
        var parsed = try parseJson(a, reply);
        defer parsed.deinit();
        try std.testing.expect(parsed.value.object.get("ok").?.bool);
    }

    var round: usize = 0;
    while (round < 3) : (round += 1) {
        // Stack churn between rounds: sibling replies reuse the frames that held
        // the previous projection. Only caller-owned storage survives this.
        const churn_requests = [_][]const u8{
            "{\"v\":20,\"id\":83,\"op\":\"history\",\"limit\":8}",
            "{\"v\":20,\"id\":84,\"op\":\"events\",\"since\":0,\"max\":8}",
        };
        for (churn_requests) |request| {
            const churn = try dispatchJson(host, a, request, 1);
            var churn_parsed = try parseJson(a, churn);
            churn_parsed.deinit();
            a.free(churn);
        }

        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":90,\"op\":\"snapshot\"}", 1);
        var parsed = try parseJson(a, frame);
        a.free(frame);
        defer parsed.deinit();
        // Missing or mistyped fields fail the test as errors instead of
        // panicking through `.?` on the optional.
        const Probe = struct {
            fn of(object: std.json.ObjectMap, name: []const u8) !std.json.Value {
                return object.get(name) orelse error.TestExpectedField;
            }
            fn integer(object: std.json.ObjectMap, name: []const u8) !i64 {
                return switch (try of(object, name)) {
                    .integer => |value| value,
                    else => error.TestUnexpectedFieldType,
                };
            }
            fn boolean(object: std.json.ObjectMap, name: []const u8) !bool {
                return switch (try of(object, name)) {
                    .bool => |value| value,
                    else => error.TestUnexpectedFieldType,
                };
            }
            fn string(object: std.json.ObjectMap, name: []const u8) ![]const u8 {
                return switch (try of(object, name)) {
                    .string => |value| value,
                    else => error.TestUnexpectedFieldType,
                };
            }
            fn objectOf(value: std.json.Value) !std.json.ObjectMap {
                return switch (value) {
                    .object => |value_object| value_object,
                    else => error.TestUnexpectedFieldType,
                };
            }
            fn arrayOf(value: std.json.Value) ![]std.json.Value {
                return switch (value) {
                    .array => |value_array| value_array.items,
                    else => error.TestUnexpectedFieldType,
                };
            }
        };

        const root = parsed.value.object;
        try std.testing.expectEqual(true, try Probe.boolean(root, "ok"));
        // protocol.encodeSnapshot publishes every probe field inside the
        // `snapshot` object; the reply root only carries `ok`.
        const object = try Probe.objectOf(try Probe.of(root, "snapshot"));
        try std.testing.expectEqual(@as(i64, 1), try Probe.integer(object, "steering"));
        try std.testing.expectEqual(@as(i64, 1), try Probe.integer(object, "follow_up"));
        try std.testing.expectEqual(@as(i64, 2), try Probe.integer(object, "queue_revision"));
        try std.testing.expectEqual(@as(i64, 2), try Probe.integer(object, "newest_id"));
        try std.testing.expectEqual(@as(i64, @intCast(expected[1].len)), try Probe.integer(object, "newest_bytes"));

        const previews = try Probe.arrayOf(try Probe.of(object, "previews"));
        try std.testing.expectEqual(expected.len, previews.len);
        const kinds = [_][]const u8{ "steering", "follow_up" };
        for (previews, 0..) |item, i| {
            const entry = try Probe.objectOf(item);
            try std.testing.expectEqual(@as(i64, @intCast(i + 1)), try Probe.integer(entry, "id"));
            try std.testing.expectEqualStrings(kinds[i], try Probe.string(entry, "kind"));
            try std.testing.expectEqualStrings(expected[i], try Probe.string(entry, "text"));
        }
    }
}
test "snapshot receipt query is read-only and reports known accepted rejected unknown" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const project_len = try tmp.dir.realPath(io, &path_buffer);
    const project = path_buffer[0..project_len];
    var environ = std.process.Environ.Map.init(a);
    defer environ.deinit();
    try environ.put("HOME", project);

    const id = try ids.generate(io);
    const host = try SessionHost.init(a, io, &environ, .{ .project = project, .id = id, .owner = .daemon });
    defer host.deinit();

    const digest = submitDigest(.prompt, "alpha");
    host.submissions.record(55, .prompt, digest, true, 42);
    host.submissions.record(66, .prompt, digest, false, 0);

    // Accepted, rejected and unknown receipts are answered without any task.
    const cases = [_]struct { id: u64, known: bool, accepted: bool, task: i64 }{
        .{ .id = 55, .known = true, .accepted = true, .task = 42 },
        .{ .id = 66, .known = true, .accepted = false, .task = 0 },
        .{ .id = 777, .known = false, .accepted = false, .task = 0 },
    };
    for (cases) |case| {
        const request = try std.fmt.allocPrint(a, "{{\"v\":20,\"id\":70,\"op\":\"snapshot\",\"receipt\":{d}}}", .{case.id});
        defer a.free(request);
        const frame = try dispatchJson(host, a, request, 1);
        defer a.free(frame);
        var parsed = try parseJson(a, frame);
        defer parsed.deinit();
        const object = parsed.value.object;
        try std.testing.expect(object.get("ok").?.bool);
        try std.testing.expectEqual(case.known, object.get("receipt_known").?.bool);
        try std.testing.expectEqual(case.accepted, object.get("receipt_accepted").?.bool);
        try std.testing.expectEqual(case.task, object.get("receipt_task").?.integer);
        try std.testing.expect(host.task == null);
        try std.testing.expectEqual(@as(usize, 0), host.events.items.items.len);
        try std.testing.expectEqual(@as(usize, 0), host.history.items.items.len);
    }

    // A malformed nonce is rejected; it never starts work either.
    const bad = try dispatchJson(host, a, "{\"v\":20,\"id\":71,\"op\":\"snapshot\",\"receipt\":\"abc\"}", 1);
    defer a.free(bad);
    try std.testing.expect(std.mem.indexOf(u8, bad, "\"ok\":false") != null);
    try std.testing.expect(host.task == null);
}
test "settings reply publishes only the five user limits and never internal cleanup policy" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const project_len = try tmp.dir.realPath(io, &path_buffer);
    const project = path_buffer[0..project_len];
    var environ = std.process.Environ.Map.init(a);
    defer environ.deinit();
    try environ.put("HOME", project);

    const id = try ids.generate(io);
    const host = try SessionHost.init(a, io, &environ, .{ .project = project, .id = id, .owner = .daemon });
    defer host.deinit();

    // Owner settings remain state-backed; static cleanup policy is not a DTO.
    {
        var fake = FakeLimitsView{
            .prev_fn = host.connection.current_fn,
            .prev_context = host.connection.context,
            .limits = .{ .command_timeout_ms = 4_000, .request_timeout_ms = 12_000, .compaction_enabled = false, .show_reported_usage = false },
        };
        defer {
            host.connection.current_fn = fake.prev_fn;
            host.connection.context = fake.prev_context;
        }
        host.connection.current_fn = FakeLimitsView.current;
        host.connection.context = &fake;
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":30,\"op\":\"settings\"}", 7);
        defer a.free(frame);
        try std.testing.expect(try settingsFieldIs(frame, "command_timeout_ms", 4_000));
        try std.testing.expect(try settingsFieldIs(frame, "request_timeout_ms", 12_000));
        var doc = try parseJson(a, frame);
        defer doc.deinit();
        const limits = doc.value.object.get("limits").?.object;
        try std.testing.expectEqual(@as(usize, 4), limits.count());
        try std.testing.expect(!limits.get("compaction_enabled").?.bool);
        try std.testing.expect(!limits.get("show_reported_usage").?.bool);
        try std.testing.expect(limits.get("cleanup_grace_ms") == null);
        try std.testing.expect(limits.get("cleanup_timeout_ms") == null);
    }

    // The restored real projection reports its own defaults, so both fields are
    // wired to owner state rather than written as literals in the encoder.
    {
        const defaults: cfg.Limits = .{};
        try std.testing.expectEqual(@as(u32, 300_000), defaults.command_timeout_ms);
        try std.testing.expectEqual(@as(u32, 300_000), defaults.request_timeout_ms);
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":31,\"op\":\"settings\"}", 7);
        defer a.free(frame);
        try std.testing.expect(try settingsFieldIs(frame, "command_timeout_ms", defaults.command_timeout_ms));
        try std.testing.expect(try settingsFieldIs(frame, "request_timeout_ms", defaults.request_timeout_ms));
        try std.testing.expect(!try settingsFieldIs(frame, "command_timeout_ms", 4_000));
        try std.testing.expect(!try settingsFieldIs(frame, "request_timeout_ms", 12_000));
    }
}
test "a re-attach on the same socket invalidates cached settings frames by epoch" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const project_len = try tmp.dir.realPath(io, &path_buffer);
    const project = path_buffer[0..project_len];
    var environ = std.process.Environ.Map.init(a);
    defer environ.deinit();
    try environ.put("HOME", project);

    const id = try ids.generate(io);
    const host = try SessionHost.init(a, io, &environ, .{ .project = project, .id = id, .owner = .daemon });
    defer host.deinit();

    {
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":40,\"op\":\"attach\",\"write\":true}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"epoch\":1") != null);
    }
    // The same owner and socket attach again: this is a real new epoch.
    {
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":41,\"op\":\"attach\",\"write\":true}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"epoch\":2") != null);
    }

    var sink = PreferenceSink{};
    // A cached frame from the replaced epoch is refused before any owner
    // callback runs: no mutation and no persistence.
    {
        host.connection.preference_fn = PreferenceSink.set;
        host.connection.context = &sink;
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":42,\"op\":\"preference\",\"epoch\":1,\"key\":\"command_timeout_ms\",\"value\":7500}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "stale_control") != null);
        try std.testing.expectEqual(@as(usize, 0), sink.calls);
    }
    // The current epoch on the same socket is allowed and reaches the owner.
    {
        host.connection.preference_fn = PreferenceSink.set;
        host.connection.context = &sink;
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":43,\"op\":\"preference\",\"epoch\":2,\"key\":\"command_timeout_ms\",\"value\":7500}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"ok\":false") == null);
        try std.testing.expectEqual(@as(usize, 1), sink.calls);
        try std.testing.expectEqual(settings_preferences.Key.command_timeout_ms, sink.last_key.?);
        try std.testing.expectEqual(@as(?u32, 7500), sink.last_value);
    }
    // A different socket still has no authority, even with the live epoch.
    {
        host.connection.preference_fn = PreferenceSink.set;
        host.connection.context = &sink;
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":44,\"op\":\"preference\",\"epoch\":2,\"key\":\"command_timeout_ms\",\"value\":4000}", 8);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "stale_control") != null);
        try std.testing.expectEqual(@as(usize, 1), sink.calls);
    }
    // A missing epoch never degrades to socket-only authority.
    {
        host.connection.preference_fn = PreferenceSink.set;
        host.connection.context = &sink;
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":45,\"op\":\"preference\",\"key\":\"command_timeout_ms\",\"value\":4000}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"ok\":false") != null);
        try std.testing.expectEqual(@as(usize, 1), sink.calls);
    }
}
test "proxy mutations require the live epoch and one exact model id" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const project_len = try tmp.dir.realPath(io, &path_buffer);
    const project = path_buffer[0..project_len];
    var environ = std.process.Environ.Map.init(a);
    defer environ.deinit();
    try environ.put("HOME", project);

    const id = try ids.generate(io);
    const host = try SessionHost.init(a, io, &environ, .{ .project = project, .id = id, .owner = .daemon });
    defer host.deinit();

    {
        const attached = try dispatchJson(host, a, "{\"v\":20,\"id\":1,\"op\":\"attach\",\"write\":true}", 7);
        defer a.free(attached);
        try std.testing.expect(std.mem.indexOf(u8, attached, "\"epoch\":1") != null);
    }

    var sink = ProxySink{};

    // The current epoch on the controller socket reaches the owner with the
    // complete provider/raw-model id and the explicit enable flag. A successful
    // mutation refreshes the connection, so the sink is reinstalled per call.
    {
        host.connection.proxy_fn = ProxySink.set;
        host.connection.context = &sink;
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":2,\"op\":\"proxy_model\",\"epoch\":1,\"name\":\"opencode-go/deepseek-v3\",\"enabled\":true}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"ok\":true") != null);
        try std.testing.expectEqual(@as(usize, 1), sink.calls);
        try std.testing.expectEqualStrings("opencode-go/deepseek-v3", sink.recorded());
        try std.testing.expect(sink.last_enabled);
    }
    // Disabling the same entry is a real mutation, not a no-op inference.
    {
        host.connection.proxy_fn = ProxySink.set;
        host.connection.context = &sink;
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":3,\"op\":\"proxy_model\",\"epoch\":1,\"name\":\"opencode-go/deepseek-v3\",\"enabled\":false}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"ok\":true") != null);
        try std.testing.expectEqual(@as(usize, 2), sink.calls);
        try std.testing.expect(!sink.last_enabled);
    }
    // Every later refusal keeps the owner callback untouched.
    host.connection.proxy_fn = ProxySink.set;
    host.connection.context = &sink;
    // A stale epoch and a foreign socket both fail with stale_control; a
    // missing epoch is a bad request. None of them reaches the callback.
    {
        const stale = try dispatchJson(host, a, "{\"v\":20,\"id\":4,\"op\":\"proxy_model\",\"epoch\":9,\"name\":\"p/m\",\"enabled\":true}", 7);
        defer a.free(stale);
        try std.testing.expect(std.mem.indexOf(u8, stale, "stale_control") != null);
    }
    {
        const foreign = try dispatchJson(host, a, "{\"v\":20,\"id\":5,\"op\":\"proxy_model\",\"epoch\":1,\"name\":\"p/m\",\"enabled\":true}", 8);
        defer a.free(foreign);
        try std.testing.expect(std.mem.indexOf(u8, foreign, "stale_control") != null);
    }
    {
        const bare = try dispatchJson(host, a, "{\"v\":20,\"id\":6,\"op\":\"proxy_model\",\"name\":\"p/m\",\"enabled\":true}", 7);
        defer a.free(bare);
        try std.testing.expect(std.mem.indexOf(u8, bare, "\"ok\":false") != null);
    }
    try std.testing.expectEqual(@as(usize, 2), sink.calls);
    // Loose parameter shapes are rejected instead of defaulted.
    for ([_][]const u8{
        "{\"v\":20,\"id\":7,\"op\":\"proxy_model\",\"epoch\":1,\"name\":\"p/m\"}",
        "{\"v\":20,\"id\":8,\"op\":\"proxy_model\",\"epoch\":1,\"name\":\"p/m\",\"enabled\":\"true\"}",
        "{\"v\":20,\"id\":9,\"op\":\"proxy_model\",\"epoch\":1,\"name\":\"\",\"enabled\":true}",
        "{\"v\":20,\"id\":10,\"op\":\"proxy_model\",\"epoch\":1,\"enabled\":true}",
    }) |json| {
        const frame = try dispatchJson(host, a, json, 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"ok\":false") != null);
        try std.testing.expectEqual(@as(usize, 2), sink.calls);
    }
    // A busy owner refuses before the callback runs.
    {
        host.reset_failed = error.ResetFailed;
        defer host.reset_failed = null;
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":11,\"op\":\"proxy_model\",\"epoch\":1,\"name\":\"p/m\",\"enabled\":true}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "busy") != null);
        try std.testing.expectEqual(@as(usize, 2), sink.calls);
    }
    // Without an owner callback the op is unsupported, never silently accepted.
    {
        host.connection.proxy_fn = null;
        defer host.connection.proxy_fn = ProxySink.set;
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":12,\"op\":\"proxy_model\",\"epoch\":1,\"name\":\"p/m\",\"enabled\":true}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "unsupported") != null);
        try std.testing.expectEqual(@as(usize, 2), sink.calls);
    }
}
test "proxy endpoint mutation is strict, epoch-bound and publishes only on success" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const project_len = try tmp.dir.realPath(io, &path_buffer);
    const project = path_buffer[0..project_len];
    var environ = std.process.Environ.Map.init(a);
    defer environ.deinit();
    try environ.put("HOME", project);

    const id = try ids.generate(io);
    const host = try SessionHost.init(a, io, &environ, .{ .project = project, .id = id, .owner = .daemon });
    defer host.deinit();
    {
        const attached = try dispatchJson(host, a, "{\"v\":20,\"id\":1,\"op\":\"attach\",\"write\":true}", 7);
        defer a.free(attached);
        try std.testing.expect(std.mem.indexOf(u8, attached, "\"epoch\":1") != null);
    }

    const session_ctx: *anyopaque = @ptrCast(&host.session);
    var sink = ProxyAddressSink{};

    // A full IPv6 endpoint reaches the owner verbatim; a successful save also
    // republishes the session connection, so the test fake must disappear.
    {
        // Capture the real session connection before the fake view is installed
        // so the fake falls back to the live projection, then hand the same
        // connection back once this scope leaves.
        host.refreshConnection();
        var proxy = ProxyViewSink{
            .view = .{
                .prev_fn = host.connection.current_fn,
                .prev_context = host.connection.context,
                .configured = true,
                .names = &.{},
                .address = "stale.invalid",
                .port = 9,
            },
            .sink = &sink,
        };
        host.connection.current_fn = ProxyViewSink.current;
        host.connection.context = &proxy;
        host.connection.proxy_address_fn = ProxyViewSink.set;
        defer host.refreshConnection();
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":2,\"op\":\"proxy_address\",\"epoch\":1,\"value\":\"[2001:db8::1]:8080\"}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"ok\":true") != null);
        try std.testing.expectEqual(@as(usize, 1), sink.calls);
        try std.testing.expectEqualStrings("[2001:db8::1]:8080", sink.recorded());
        try std.testing.expect(host.connection.context == session_ctx);
    }

    // An empty value is a real clear and still reaches the owner callback.
    {
        host.connection.proxy_address_fn = ProxyAddressSink.set;
        host.connection.context = &sink;
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":3,\"op\":\"proxy_address\",\"epoch\":1,\"value\":\"\"}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"ok\":true") != null);
        try std.testing.expectEqual(@as(usize, 2), sink.calls);
        try std.testing.expectEqualStrings("", sink.recorded());
    }

    // Every malformed or loose shape is rejected before the callback.
    host.connection.proxy_address_fn = ProxyAddressSink.set;
    host.connection.context = &sink;
    for ([_][]const u8{
        "{\"v\":20,\"id\":4,\"op\":\"proxy_address\",\"epoch\":1}",
        "{\"v\":20,\"id\":5,\"op\":\"proxy_address\",\"epoch\":1,\"value\":null}",
        "{\"v\":20,\"id\":6,\"op\":\"proxy_address\",\"epoch\":1,\"value\":8080}",
        "{\"v\":20,\"id\":7,\"op\":\"proxy_address\",\"epoch\":1,\"value\":\"2001:db8::1\"}",
        "{\"v\":20,\"id\":8,\"op\":\"proxy_address\",\"epoch\":1,\"value\":\"host:0\"}",
        "{\"v\":20,\"id\":9,\"op\":\"proxy_address\",\"epoch\":1,\"value\":\"host:70000\"}",
        "{\"v\":20,\"id\":10,\"op\":\"proxy_address\",\"epoch\":1,\"value\":\"user@host:8080\"}",
        "{\"v\":20,\"id\":11,\"op\":\"proxy_address\",\"epoch\":1,\"value\":\"http://host:8080\"}",
    }) |json| {
        const frame = try dispatchJson(host, a, json, 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"ok\":false") != null);
        try std.testing.expect(std.mem.indexOf(u8, frame, "unsupported") == null);
        try std.testing.expectEqual(@as(usize, 2), sink.calls);
    }
    {
        var long_value: [cfg.max_proxy_endpoint_bytes + 1]u8 = undefined;
        @memset(&long_value, 'a');
        const too_long = try std.fmt.allocPrint(a, "{{\"v\":20,\"id\":12,\"op\":\"proxy_address\",\"epoch\":1,\"value\":\"{s}\"}}", .{long_value[0..]});
        defer a.free(too_long);
        const frame = try dispatchJson(host, a, too_long, 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "input_too_large") != null);
        try std.testing.expectEqual(@as(usize, 2), sink.calls);
    }

    // Socket and epoch binding, then the idle guard: none reach the callback.
    {
        const stale = try dispatchJson(host, a, "{\"v\":20,\"id\":13,\"op\":\"proxy_address\",\"epoch\":9,\"value\":\"host:8080\"}", 7);
        defer a.free(stale);
        try std.testing.expect(std.mem.indexOf(u8, stale, "stale_control") != null);
    }
    {
        const foreign = try dispatchJson(host, a, "{\"v\":20,\"id\":14,\"op\":\"proxy_address\",\"epoch\":1,\"value\":\"host:8080\"}", 8);
        defer a.free(foreign);
        try std.testing.expect(std.mem.indexOf(u8, foreign, "stale_control") != null);
    }
    {
        host.reset_failed = error.ResetFailed;
        defer host.reset_failed = null;
        const busy = try dispatchJson(host, a, "{\"v\":20,\"id\":15,\"op\":\"proxy_address\",\"epoch\":1,\"value\":\"host:8080\"}", 7);
        defer a.free(busy);
        try std.testing.expect(std.mem.indexOf(u8, busy, "busy") != null);
    }
    try std.testing.expectEqual(@as(usize, 2), sink.calls);

    // A failed owner save returns an error and must NOT republish the settings
    // projection: the installed view survives exactly as it was.
    {
        host.refreshConnection();
        var proxy = ProxyViewSink{
            .view = .{
                .prev_fn = host.connection.current_fn,
                .prev_context = host.connection.context,
                .configured = true,
                .names = &.{},
                .address = "old.invalid",
                .port = 1,
            },
            .sink = &sink,
        };
        host.connection.current_fn = ProxyViewSink.current;
        host.connection.context = &proxy;
        host.connection.proxy_address_fn = ProxyViewSink.set;
        sink.fail = true;
        defer sink.fail = false;
        defer host.refreshConnection();
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":16,\"op\":\"proxy_address\",\"epoch\":1,\"value\":\"host:8080\"}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"ok\":false") != null);
        try std.testing.expectEqual(@as(usize, 3), sink.calls);
        try std.testing.expect(host.connection.context == @as(*anyopaque, @ptrCast(&proxy)));
    }

    // Without an owner callback the op is unsupported, never silently accepted.
    {
        host.connection.context = session_ctx;
        host.connection.proxy_address_fn = null;
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":17,\"op\":\"proxy_address\",\"epoch\":1,\"value\":\"host:8080\"}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "unsupported") != null);
        try std.testing.expectEqual(@as(usize, 3), sink.calls);
    }
}
test "settings reply publishes the proxy allowlist without addresses or secrets" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const project_len = try tmp.dir.realPath(io, &path_buffer);
    const project = path_buffer[0..project_len];
    var environ = std.process.Environ.Map.init(a);
    defer environ.deinit();
    try environ.put("HOME", project);

    const id = try ids.generate(io);
    const host = try SessionHost.init(a, io, &environ, .{ .project = project, .id = id, .owner = .daemon });
    defer host.deinit();

    const names = [_][]const u8{ "opencode-go/deepseek-v3", "deepseek/deepseek-chat" };
    var fake = FakeProxyView{
        .prev_fn = host.connection.current_fn,
        .prev_context = host.connection.context,
        .configured = true,
        .names = &names,
        .address = "2001:db8::1",
        .port = 8443,
    };
    {
        host.connection.current_fn = FakeProxyView.current;
        host.connection.context = &fake;
        defer {
            host.connection.current_fn = fake.prev_fn;
            host.connection.context = fake.prev_context;
        }
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":20,\"op\":\"settings\"}", 7);
        defer a.free(frame);
        var doc = try parseWholeReply(a, frame);
        defer doc.deinit();
        const root = doc.value.object;
        try std.testing.expectEqual(true, root.get("proxy_configured").?.bool);
        // Only the non-secret host/port pair is published: no scheme, path,
        // credentials or headers, and a full IPv6 address stays verbatim.
        try std.testing.expectEqualStrings("2001:db8::1", root.get("proxy_address").?.string);
        try std.testing.expectEqual(@as(i64, 8443), root.get("proxy_port").?.integer);
        const list = root.get("proxy_models").?.array;
        try std.testing.expectEqual(names.len, list.items.len);
        try std.testing.expectEqualStrings(names[0], list.items[0].string);
        try std.testing.expectEqualStrings(names[1], list.items[1].string);
        try std.testing.expectEqual(false, root.get("proxy_models_truncated").?.bool);
        // A model id is projected verbatim: no endpoint, host or credential.
        for (list.items) |entry| {
            try std.testing.expect(std.mem.indexOf(u8, entry.string, "://") == null);
            try std.testing.expect(std.mem.indexOf(u8, entry.string, "@") == null);
        }
        for ([_][]const u8{ "\"key\"", "api_key", "credential", "sk-" }) |needle| {
            try std.testing.expect(std.mem.indexOf(u8, frame, needle) == null);
        }
    }

    // The catalog bound is reported, not silently truncated.
    var many: [257][]const u8 = undefined;
    for (&many) |*entry| entry.* = "p/m";
    fake.names = &many;
    fake.configured = true;
    {
        host.connection.current_fn = FakeProxyView.current;
        host.connection.context = &fake;
        defer {
            host.connection.current_fn = fake.prev_fn;
            host.connection.context = fake.prev_context;
        }
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":21,\"op\":\"settings\"}", 7);
        defer a.free(frame);
        var doc = try parseWholeReply(a, frame);
        defer doc.deinit();
        const root = doc.value.object;
        try std.testing.expectEqual(many.len, root.get("proxy_models").?.array.items.len);
        for (root.get("proxy_models").?.array.items) |entry| try std.testing.expectEqualStrings("p/m", entry.string);
        try std.testing.expectEqual(false, root.get("proxy_models_truncated").?.bool);
    }

    // The real projection stays unconfigured with a real empty array.
    {
        const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":22,\"op\":\"settings\"}", 7);
        defer a.free(frame);
        var doc = try parseWholeReply(a, frame);
        defer doc.deinit();
        const root = doc.value.object;
        try std.testing.expectEqual(false, root.get("proxy_configured").?.bool);
        try std.testing.expect(root.get("proxy_address").? == .null);
        try std.testing.expectEqual(@as(i64, 0), root.get("proxy_port").?.integer);
        try std.testing.expectEqual(@as(usize, 0), root.get("proxy_models").?.array.items.len);
    }
}
test "settings reply is one parseable JSON object with complete array elements" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [4096]u8 = undefined;
    const project_len = try tmp.dir.realPath(io, &path_buffer);
    const project = path_buffer[0..project_len];
    var environ = std.process.Environ.Map.init(a);
    defer environ.deinit();
    try environ.put("HOME", project);

    const id = try ids.generate(io);
    const host = try SessionHost.init(a, io, &environ, .{ .project = project, .id = id, .owner = .daemon });
    defer host.deinit();

    const models = [_]cfg.Model{
        .{ .name = "fake-one", .context_tokens = 32_000, .output_tokens = 4_000 },
        .{ .name = "fake-two", .context_tokens = 64_000 },
    };
    const model_providers = [_]tui.ModelProvider{
        .{ .name = "fake-login" },
        .{ .name = "fake-proxy", .allow_custom = true },
    };
    // off | low | high: three levels, so the array needs two separators.
    const levels: activity.EffortSet = .{ .mask = 1 | 4 | 16 };

    var fake = FakeCatalogView{
        .prev_fn = host.connection.current_fn,
        .prev_context = host.connection.context,
        .models = &models,
        .providers = &model_providers,
        .levels = levels,
    };
    defer {
        host.connection.current_fn = fake.prev_fn;
        host.connection.context = fake.prev_context;
    }
    host.connection.current_fn = FakeCatalogView.current;
    host.connection.context = &fake;

    const frame = try dispatchJson(host, a, "{\"v\":20,\"id\":50,\"op\":\"settings\"}", 7);
    defer a.free(frame);

    var doc = try parseWholeReply(a, frame);
    defer doc.deinit();
    const root = doc.value.object;
    try std.testing.expectEqual(true, root.get("ok").?.bool);

    const allowed_json = root.get("allowed_providers").?.array;
    try std.testing.expectEqual(@as(usize, 5), allowed_json.items.len);
    try std.testing.expectEqualStrings("deepseek", allowed_json.items[0].string);
    try std.testing.expectEqualStrings("opencode-zen", allowed_json.items[1].string);
    try std.testing.expectEqualStrings("opencode-go", allowed_json.items[2].string);
    try std.testing.expectEqualStrings("openai", allowed_json.items[3].string);
    try std.testing.expectEqualStrings("openrouter", allowed_json.items[4].string);

    const levels_json = root.get("effort_levels").?.array;
    try std.testing.expectEqual(@as(usize, 3), levels_json.items.len);
    try std.testing.expectEqualStrings("off", levels_json.items[0].string);
    try std.testing.expectEqualStrings("high", levels_json.items[2].string);

    const providers_json = root.get("providers").?.array;
    try std.testing.expectEqual(model_providers.len, providers_json.items.len);
    try std.testing.expectEqualStrings("fake-login", providers_json.items[0].object.get("name").?.string);
    try std.testing.expectEqual(true, providers_json.items[1].object.get("allow_custom").?.bool);

    for ([_][]const u8{ "models", "image_models" }) |name| {
        const list = root.get(name).?.array;
        try std.testing.expectEqual(models.len, list.items.len);
        try std.testing.expectEqualStrings("fake-one", list.items[0].object.get("name").?.string);
        try std.testing.expectEqualStrings("fake-two", list.items[1].object.get("name").?.string);
    }

    // A catalog reply never carries credential bytes or credential-shaped keys.
    for ([_][]const u8{ "\"key\"", "api_key", "credential", "sk-" }) |needle| {
        try std.testing.expect(std.mem.indexOf(u8, frame, needle) == null);
    }
}
