test "completion is retained by exact id and duration is frozen" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cancel: p.Cancellation = .{};
    const first = try receiptId(a, try startJson(&f, a, "exit 0", 2000, &cancel));
    const second = try receiptId(a, try startJson(&f, a, "exit 7", 2000, &cancel));
    _ = try waitTerminal(&f, a, first, &cancel);
    _ = try waitTerminal(&f, a, second, &cancel);
    const one = f.service.peekCompletion().?;
    try std.testing.expectEqualStrings(first, one.id.slice());
    try std.testing.expectEqual(@import("../core/background_status.zig").Result.success, one.result);
    f.service.takeCompletion(@import("../core/background_status.zig").Id.from(second));
    try std.Io.sleep(f.io, .fromMilliseconds(20), .awake);
    const again = f.service.peekCompletion().?;
    try std.testing.expectEqualStrings(first, again.id.slice());
    try std.testing.expectEqual(one.duration_ms, again.duration_ms);
    f.service.takeCompletion(one.id);
    try std.testing.expect(f.service.peekCompletion() == null);
    try std.testing.expectEqual(@as(usize, 0), f.service.view().active_count);
}
test "background registry partial close retains exactly unconfirmed owners and exhausts old pages" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cancel: p.Cancellation = .{};
    const first_id = try receiptId(a, try startJson(&f, a, "exit 7", 2000, &cancel));
    const clean_id = try receiptId(a, try startJson(&f, a, "exec sleep 30", 2000, &cancel));
    const last_id = try receiptId(a, try startJson(&f, a, "exec sleep 31", 2000, &cancel));
    var page = f.service.running(null);
    try std.testing.expectEqualStrings(last_id, page.next().?.id.slice());
    const cursor = page.before;
    _ = try waitTerminal(&f, a, first_id, &cancel);
    _ = try controlJson(&f, a, .{ .action = .stop, .id = last_id }, &cancel);
    const first = f.service.entries.items[0];
    const last = f.service.entries.items[2];
    try std.testing.expect(first.future == null and last.future == null);
    f.service.takeCompletion(f.service.peekCompletion().?.id);
    // Fault only the retained status of joined/reaped fixture children. The
    // middle child is still real and running: close must cancel/join/free it.
    first.outcome.cleanup_failed = true;
    last.outcome.cleanup_failed = true;
    defer {
        first.outcome.cleanup_failed = false;
        last.outcome.cleanup_failed = false;
    }
    for (0..2) |_| {
        try std.testing.expectError(error.CleanupUnconfirmed, f.service.close());
        try std.testing.expectEqual(@as(usize, 2), f.service.entries.items.len);
        try std.testing.expect(f.service.entries.items[0] == first and f.service.entries.items[1] == last);
        try std.testing.expect(f.service.command(clean_id) == null);
        try std.testing.expectEqualStrings("exit 7", f.service.command(first_id).?.slice());
        try std.testing.expectError(error.BackgroundUnavailable, startText(&f, a, "exit 0", 2000, &cancel));
        var resumed = f.service.running(cursor);
        try std.testing.expect(resumed.next() == null and resumed.before == 0);
        try std.testing.expect(page.next() == null and page.before == 0);
        try std.testing.expectEqual(@as(usize, 0), f.service.view().active_count);
        const terminal = f.service.peekCompletion().?;
        try std.testing.expectEqualStrings(last_id, terminal.id.slice());
        try std.testing.expectEqual(.cleanup, terminal.failure.?);
    }
    f.service.takeCompletion(f.service.peekCompletion().?.id);
    try std.testing.expect(f.service.peekCompletion() == null);
    // Deferred fault removal allows Fixture.deinit to release only the two
    // retained jobs. The testing allocator checks ownership/leaks.
}

test "background registry completion crosses batches and preserves exact ids across racing takes" {
    const Id = @import("../core/background_status.zig").Id;
    const a = std.testing.allocator;
    var svc: manager.BackgroundService = .{};
    defer svc.entries.deinit(a);
    const Job = @TypeOf(svc.entries.items[0].*);
    const count = 131;
    var jobs: [count]Job = undefined;
    var names: [count][64]u8 = undefined;
    try svc.entries.ensureTotalCapacity(a, count);
    for (&jobs, &names, 0..) |*job, *buf, i| {
        // IDs cross decimal widths and contain sequence gaps (failed starts).
        job.id = try std.fmt.bufPrint(buf, "0123456789abcdef0123456789abcdef-{d}", .{i * 2});
        job.command = &.{};
        job.title = null;
        job.handed_off = i != 0;
        job.done = .init(i != 1);
        job.ui_notified = .init(false);
        job.outcome = .{ .term = .{ .exited = 0 } };
        job.duration_ms = 1;
        svc.entries.appendAssumeCapacity(job);
    }
    const Take = struct {
        fn range(service: *manager.BackgroundService, subset: []const Job) void {
            for (subset) |*job| service.takeCompletion(Id.from(job.id));
        }
    };
    // Neither a take of a live job nor overlapping exact-id ACKs may consume
    // a different job. All pointers stay valid until both threads are joined.
    const thread = try std.Thread.spawn(.{}, Take.range, .{ &svc, jobs[1..99] });
    Take.range(&svc, jobs[64 .. count - 2]);
    thread.join();
    const next = svc.peekCompletion().?;
    try std.testing.expectEqualStrings(jobs[count - 2].id, next.id.slice());
    svc.takeCompletion(Id.from("0123456789abcdef0123456789abcdef-0256"));
    svc.takeCompletion(Id.from(jobs[count - 1].id));
    try std.testing.expectEqualDeep(next, svc.peekCompletion().?);
    // The earlier, formerly live job takes priority once done. A delayed take
    // still retires the original item rather than the current peek result.
    jobs[1].done.store(true, .release);
    try std.testing.expectEqualStrings(jobs[1].id, svc.peekCompletion().?.id.slice());
    svc.takeCompletion(next.id);
    svc.takeCompletion(next.id);
    const early = svc.peekCompletion().?;
    try std.testing.expectEqualStrings(jobs[1].id, early.id.slice());
    svc.takeCompletion(early.id);
    try std.testing.expect(svc.peekCompletion() == null);
    try std.testing.expectEqual(@as(usize, count), svc.completion_floor);
}

test "background preview counts the full registry and retains oldest active launch positions" {
    const status = @import("../core/background_status.zig");
    const limit = status.max_preview_rows;
    const a = std.testing.allocator;
    try std.testing.expectEqual(@as(usize, 200), @as(usize, limit));
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // Real registry reader, synthetic stable jobs; no subprocess concurrency quota.
    var svc: manager.BackgroundService = .{ .deps = f.service.deps };
    defer svc.entries.deinit(a);
    const Probe = struct {
        checks: usize = 0,
        keys: std.atomic.Value(u64) = .init(0),
        fn contains(raw: *anyopaque, _: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.checks += 1;
            return self.keys.load(.acquire) != 0;
        }
    };
    var probe: Probe = .{};
    svc.deps.?.secret_guard = .{ .context = &probe, .contains_fn = Probe.contains, .revision = &probe.keys };
    svc.row_storage = try a.create([limit]status.Job);
    defer a.destroy(svc.row_storage.?);
    const Job = @TypeOf(svc.entries.items[0].*);
    const jobs = try a.alloc(Job, limit + 5);
    defer a.free(jobs);
    const names = try a.alloc([64]u8, jobs.len);
    defer a.free(names);
    var command = "cmd".*;
    for (jobs, names, 0..) |*job, *buf, i| {
        job.id = try std.fmt.bufPrint(buf, "id-{d}", .{i});
        job.command = &command;
        job.title = null;
        job.started = .{ .nanoseconds = 0 }; // Identical clocks do not define order.
        job.handed_off = i != 1;
        job.done = .init(i == 0);
        try svc.entries.append(a, job);
    }
    _ = svc.activity_revision.fetchAdd(1, .release);
    var latest_title = "Newest outside the resident page".*;
    jobs[jobs.len - 1].title = &latest_title;
    const first = svc.view();
    try std.testing.expectEqualStrings(&latest_title, first.latest.?.command.slice());
    const frozen = try first.clone(a);
    defer a.free(frozen.preview);
    try std.testing.expectEqual(jobs.len - 2, first.active_count);
    try std.testing.expectEqual(limit, first.rows().len);
    for (first.rows(), 2..) |row, i| try std.testing.expectEqualStrings(jobs[i].id, row.id.slice());
    try std.testing.expectEqualStrings(jobs[jobs.len - 1].id, first.latest.?.id.slice());
    const checks = probe.checks;
    for (0..8) |_| {
        const quiet = svc.view();
        try std.testing.expectEqual(first.rows().ptr, quiet.rows().ptr);
        try std.testing.expectEqualDeep(first.stamp(), quiet.stamp());
    }
    try std.testing.expectEqual(checks, probe.checks);
    jobs[2].done.store(true, .release);
    _ = svc.activity_revision.fetchAdd(1, .release);
    const next = svc.view();
    try std.testing.expectEqual(jobs.len - 3, next.active_count);
    for (next.rows(), 3..) |row, i| try std.testing.expectEqualStrings(jobs[i].id, row.id.slice());
    try std.testing.expectEqualStrings(jobs[2].id, frozen.rows()[0].id.slice());
    _ = probe.keys.fetchAdd(1, .release); // Same job ids/count, new redaction policy.
    const hidden = svc.view();
    try std.testing.expect(hidden.revision != next.revision);
    try std.testing.expectEqualStrings("[command hidden]", hidden.rows()[limit - 1].command.slice());
}

test "known key hides entire command even beyond clipped prefix" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var marker: u8 = 0;
    f.service.deps.?.secret_guard = .{ .context = &marker, .contains_fn = guardTestKey };
    const cancel: p.Cancellation = .{};
    const padding: [520]u8 = @splat('x');
    const command = try std.fmt.allocPrint(a, ": {s}test-secret", .{padding});
    const before = f.service.service().caption(command);
    try std.testing.expectEqualStrings("[command hidden]", before.slice());
    const id = try receiptId(a, try startJson(&f, a, command, 2000, &cancel));
    const lookup = f.service.service().command(id).?;
    try std.testing.expectEqualStrings("[command hidden]", lookup.slice());
    _ = try waitTerminal(&f, a, id, &cancel);
    const terminal = f.service.peekCompletion().?;
    try std.testing.expectEqualStrings("[command hidden]", terminal.command.slice());
}
test "jobs read model keeps newest running only, stable awake time and guarded captions" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var marker: u8 = 0;
    f.service.deps.?.secret_guard = .{ .context = &marker, .contains_fn = guardTestKey };
    const cancel: p.Cancellation = .{};
    const lower = std.Io.Clock.awake.now(f.io).toMilliseconds();
    const older = try receiptId(a, try startJson(&f, a, "cd .; exec sleep 30", 2000, &cancel));
    const padding: [512]u8 = @splat('x');
    const secret = try std.fmt.allocPrint(a, "exec sleep 30 # {s}test-secret", .{padding});
    const newer = try receiptId(a, try startJson(&f, a, secret, 2000, &cancel));
    const upper = std.Io.Clock.awake.now(f.io).toMilliseconds();
    const view = f.service.view();
    const rows = try f.service.jobs(a);
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqual(rows.len, view.active_count);
    try std.testing.expectEqualDeep(rows[1].id, view.rows()[0].id);
    try std.testing.expectEqualStrings("sleep …", view.rows()[0].command.slice());
    try std.testing.expectEqualDeep(rows[0], view.rows()[1]);
    try std.testing.expectEqualDeep(rows[0], view.latest.?);
    try std.testing.expectEqualStrings(newer, rows[0].id.slice());
    try std.testing.expectEqualStrings("[command hidden]", rows[0].command.slice());
    try std.testing.expectEqualStrings(older, rows[1].id.slice());
    try std.testing.expectEqualStrings("cd .; exec sleep 30", rows[1].command.slice());
    try std.testing.expect(lower <= rows[1].started_ms and rows[1].started_ms <= rows[0].started_ms and rows[0].started_ms <= upper);
    var page = f.service.running(null);
    _ = page.next().?;
    _ = try controlJson(&f, a, .{ .action = .stop, .id = newer }, &cancel);
    var continued = f.service.running(page.before);
    try std.testing.expectEqualDeep(rows[1], continued.next().?);
    try std.testing.expect(continued.next() == null);
    const fallback = f.service.view();
    try std.testing.expectEqual(@as(usize, 1), fallback.active_count);
    try std.testing.expectEqualStrings(older, fallback.latest.?.id.slice());
    try std.testing.expectEqualStrings("sleep …", fallback.latest.?.command.slice());
    try std.testing.expectEqualStrings("sleep …", fallback.rows()[0].command.slice());
    try std.testing.expectEqual(rows[1].started_ms, fallback.latest.?.started_ms);
    _ = try controlJson(&f, a, .{ .action = .stop, .id = older }, &cancel);
    try std.testing.expect(f.service.view().latest == null);
    try std.testing.expectEqual(@as(usize, 0), (try f.service.jobs(a)).len);
}

test "background titles are owned resident and completion captions and both full inputs obey changing key guards" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cancel: p.Cancellation = .{};
    const Keys = struct {
        fn contains(raw: *anyopaque, text: []const u8) bool {
            const revision: *std.atomic.Value(u64) = @ptrCast(@alignCast(raw));
            return revision.load(.acquire) != 0 and std.mem.indexOf(u8, text, "test-secret") != null;
        }
    };
    var revision: std.atomic.Value(u64) = .init(0);
    f.service.deps.?.secret_guard = .{ .context = &revision, .contains_fn = Keys.contains, .revision = &revision };
    const Start = struct {
        fn titled(fx: *Fixture, alloc: std.mem.Allocator, command: []const u8, title: []const u8, token: *const p.Cancellation) ![]const u8 {
            var args = startArgs(command, 2000);
            args.title = title;
            const result = try fx.service.service().start(alloc, args, token);
            if (result.is_error) return error.StartFailed;
            return receiptId(alloc, try std.json.parseFromSliceLeaky(std.json.Value, alloc, result.text, .{}));
        }
    };
    const command = "printf owned-ready; exec sleep 30";
    const original_title = "Preview process for a local build ending in test-secret";
    var title = original_title.*;
    const first = try Start.titled(&f, a, command, &title, &cancel);
    @memset(&title, 'x'); // The call arena/arguments need not outlive start().
    const single = f.service.view();
    try std.testing.expectEqualStrings(original_title, single.latest.?.command.slice());
    try std.testing.expectEqualStrings(original_title, single.rows()[0].command.slice());
    const padding: [520]u8 = @splat('x');
    const secret_command = try std.fmt.allocPrint(a, "exec sleep 30 # {s}test-secret", .{padding});
    const second = try Start.titled(&f, a, secret_command, "Looks harmless", &cancel);
    const both = f.service.view();
    try std.testing.expectEqualStrings(original_title, both.rows()[0].command.slice());
    try std.testing.expectEqualStrings("Looks harmless", both.rows()[1].command.slice());
    try std.testing.expectEqualStrings("Looks harmless", both.latest.?.command.slice());
    _ = revision.fetchAdd(1, .release);
    const hidden_view = f.service.view();
    try std.testing.expect(hidden_view.revision != both.revision);
    for (hidden_view.rows()) |row| try std.testing.expectEqualStrings("[command hidden]", row.command.slice());
    try std.testing.expectEqualStrings("[command hidden]", hidden_view.latest.?.command.slice());
    const rows = try f.service.jobs(a);
    try std.testing.expectEqualStrings(second, rows[0].id.slice());
    try std.testing.expectEqualStrings("[command hidden]", rows[0].command.slice());
    try std.testing.expectEqualStrings(first, rows[1].id.slice());
    try std.testing.expectEqualStrings(command, rows[1].command.slice());
    try std.testing.expectEqualStrings(command, f.service.service().command(first).?.slice());
    _ = try waitLogContains(&f, a, first, "owned-ready", &cancel);
    _ = try controlJson(&f, a, .{ .action = .stop, .id = first }, &cancel);
    const terminal = f.service.peekCompletion().?;
    try std.testing.expectEqualStrings(first, terminal.id.slice());
    try std.testing.expectEqualStrings("[command hidden]", terminal.command.slice());
}

test "twelve cumulative starts, six live services and exact pagination" {
    var fixture: Fixture = undefined;
    try Fixture.init(&fixture);
    defer fixture.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cancel: p.Cancellation = .{};

    var short_ids: [6][]const u8 = undefined;
    for (0..6) |i| {
        const command = try std.fmt.allocPrint(a, "printf SHORT_{d}", .{i});
        const receipt = try startJson(&fixture, a, command, 5000, &cancel);
        short_ids[i] = try receiptId(a, receipt);
        if (i > 0) try std.testing.expect(!std.mem.eql(u8, short_ids[i], short_ids[i - 1]));
    }

    var live_ids: [6][]const u8 = undefined;
    var live_pids: [6]u64 = undefined;
    for (0..6) |i| {
        const command = try std.fmt.allocPrint(a, "printf LIVE_{d}; exec sleep 30", .{i});
        const receipt = try startJson(&fixture, a, command, 5000, &cancel);
        live_ids[i] = try receiptId(a, receipt);
    }

    // A running status with an owned pid plus the real startup marker proves
    // the services are processes, not merely registered Futures.
    for (live_ids, 0..) |id, i| {
        const status = try controlJson(&fixture, a, .{ .action = .status, .id = id }, &cancel);
        const service = try statusService(a, status);
        try std.testing.expectEqualStrings("running", stateOf(service));
        live_pids[i] = pidOf(service);
        try std.testing.expect(live_pids[i] > 1);
        try std.testing.expectEqualStrings(id, service.object.get("id").?.string);
        const marker = try std.fmt.allocPrint(a, "LIVE_{d}", .{i});
        const stdout = try waitLogContains(&fixture, a, id, marker, &cancel);
        try std.testing.expect(std.mem.indexOf(u8, stdout.object.get("text").?.string, marker) != null);
    }

    // A full page at the maximum size must still be bounded by the real total.
    const max_page = try controlJson(&fixture, a, .{ .action = .list, .limit = 100 }, &cancel);
    try std.testing.expectEqual(@as(i64, 12), max_page.object.get("total").?.integer);
    try std.testing.expectEqual(@as(usize, 12), max_page.object.get("services").?.array.items.len);
    try std.testing.expect(!max_page.object.get("has_more").?.bool);

    // Pagination traverses every retained job; limit 2 is a page size, not a
    // service limit, and no id may be skipped or duplicated.
    var seen = std.StringHashMap(void).init(a);
    var after: ?u64 = null;
    var pages: usize = 0;
    while (pages < 20) : (pages += 1) {
        const query: bg.Query = .{ .action = .list, .after = after, .limit = 2 };
        const response = try controlJson(&fixture, a, query, &cancel);
        const services = response.object.get("services").?;
        if (services != .array) return error.InvalidList;
        for (services.array.items) |service| {
            const id = service.object.get("id").?.string;
            if (seen.contains(id)) return error.DuplicateListId;
            try seen.put(try a.dupe(u8, id), {});
        }
        const has_more = response.object.get("has_more").?.bool;
        if (!has_more) break;
        after = @as(u64, @intCast(response.object.get("next").?.integer));
    }
    try std.testing.expectEqual(@as(usize, 12), seen.count());
    for (short_ids) |id| try std.testing.expect(seen.contains(id));
    for (live_ids) |id| try std.testing.expect(seen.contains(id));

    // Stop every owned live service so the deferred deinit has nothing to kill
    // except already-reaped records.
    for (live_ids) |id| {
        const response = try controlJson(&fixture, a, .{ .action = .stop, .id = id }, &cancel);
        const service = try statusService(a, response);
        try std.testing.expect(!std.mem.eql(u8, stateOf(service), "running"));
    }
    try fixture.closeService();
    for (live_pids) |pid| try expectProcessGone(pid);
}
test "handoff survives caller cancellation, one stop leaves siblings running" {
    var fixture: Fixture = undefined;
    try Fixture.init(&fixture);
    defer fixture.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cancel: p.Cancellation = .{};

    var ids: [6][]const u8 = undefined;
    var pids: [6]u64 = undefined;
    for (0..6) |i| {
        const command = try std.fmt.allocPrint(a, "printf SIB_{d}; exec sleep 30", .{i});
        const receipt = try startJson(&fixture, a, command, 5000, &cancel);
        ids[i] = try receiptId(a, receipt);
        const status = try controlJson(&fixture, a, .{ .action = .status, .id = ids[i] }, &cancel);
        pids[i] = pidOf(try statusService(a, status));
    }

    // The accepted-task/tool token may be canceled after handoff; it is not a
    // service owner.
    cancel.cancel();
    for (ids) |id| {
        const status = try controlJson(&fixture, a, .{ .action = .status, .id = id }, &cancel);
        try std.testing.expectEqualStrings("running", stateOf(try statusService(a, status)));
    }
    cancel = .{};

    const stopped = try controlJson(&fixture, a, .{ .action = .stop, .id = ids[2] }, &cancel);
    try std.testing.expect(!std.mem.eql(u8, stateOf(try statusService(a, stopped)), "running"));
    for (ids, 0..) |id, i| {
        if (i == 2) continue;
        const status = try controlJson(&fixture, a, .{ .action = .status, .id = id }, &cancel);
        try std.testing.expectEqualStrings("running", stateOf(try statusService(a, status)));
    }

    // A repeated stop queries the retained terminal record and must not signal
    // the reaped pid again.
    const again = try controlJson(&fixture, a, .{ .action = .stop, .id = ids[2] }, &cancel);
    try std.testing.expect(!std.mem.eql(u8, stateOf(try statusService(a, again)), "running"));

    // Another instance's well-formed id is unknown here and is rejected, while
    // malformed ids fail strict validation before any lookup.
    const foreign = "deadbeefdead-7";
    try std.testing.expect(bg.validId(foreign));
    const unknown = try controlResult(&fixture, a, .{ .action = .status, .id = foreign }, &cancel);
    try std.testing.expect(unknown.is_error);
    const malformed = try controlResult(&fixture, a, .{ .action = .status, .id = "NOT-HEX" }, &cancel);
    try std.testing.expect(malformed.is_error);

    for (ids, 0..) |id, i| {
        if (i == 2) continue;
        _ = try controlJson(&fixture, a, .{ .action = .stop, .id = id }, &cancel);
    }
    try fixture.closeService();
    for (pids, 0..) |pid, i| {
        // The stopped sibling may already be reaped; all are gone after deinit.
        _ = i;
        try expectProcessGone(pid);
    }
}
test "logs use absolute raw cursors, bounded budgets and safe escaping" {
    var fixture: Fixture = undefined;
    try Fixture.init(&fixture);
    defer fixture.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cancel: p.Cancellation = .{};

    // Both streams retain all bytes beyond the former page budget.
    const receipt = try startJson(&fixture, a, "head -c 20000 /dev/zero | tr '\\0' A; head -c 20000 /dev/zero | tr '\\0' B >&2", 5000, &cancel);
    const id = try receiptId(a, receipt);
    const terminal = try waitTerminal(&fixture, a, id, &cancel);
    try std.testing.expect(!std.mem.eql(u8, stateOf(terminal), "running"));

    const zero = try controlJson(&fixture, a, .{ .action = .logs, .id = id, .stdout_offset = 0, .stderr_offset = 0, .limit = 1 }, &cancel);
    const out = zero.object.get("stdout").?.object;
    const err = zero.object.get("stderr").?.object;
    const out_total: u64 = @intCast(out.get("total_bytes").?.integer);
    const err_total: u64 = @intCast(err.get("total_bytes").?.integer);
    try std.testing.expectEqual(@as(u64, 20000), out_total);
    try std.testing.expectEqual(@as(u64, 20000), err_total);
    const all = try controlJson(&fixture, a, .{ .action = .logs, .id = id, .limit = 50000 }, &cancel);
    try std.testing.expectEqual(@as(usize, 20000), all.object.get("stdout").?.object.get("text").?.string.len);
    try std.testing.expectEqual(@as(usize, 20000), all.object.get("stderr").?.object.get("text").?.string.len);
    const out_available: u64 = @intCast(out.get("available_from").?.integer);
    const err_available: u64 = @intCast(err.get("available_from").?.integer);
    try std.testing.expectEqual(@as(u64, 0), out_available);
    try std.testing.expectEqual(@as(u64, 0), err_available);
    try std.testing.expectEqual(@as(i64, 0), out.get("lost_bytes").?.integer);
    try std.testing.expectEqual(@as(i64, 0), err.get("lost_bytes").?.integer);
    const out_next: u64 = @intCast(out.get("next_offset").?.integer);
    try std.testing.expect(out_next <= out_total);
    try std.testing.expect(out_next > out_available);

    // An odd budget is split fairly, one byte per stream, and offsets stay raw
    // source bytes rather than escaped text length.
    const odd = try controlJson(&fixture, a, .{ .action = .logs, .id = id, .stdout_offset = out_available, .stderr_offset = err_available, .limit = 3 }, &cancel);
    const odd_out = odd.object.get("stdout").?.object;
    const odd_err = odd.object.get("stderr").?.object;
    const odd_out_next: u64 = @intCast(odd_out.get("next_offset").?.integer);
    const odd_err_next: u64 = @intCast(odd_err.get("next_offset").?.integer);
    try std.testing.expect(odd_out_next > out_available);
    try std.testing.expect(odd_err_next > err_available);
    try std.testing.expect(odd_out_next - out_available <= 2);
    try std.testing.expect(odd_err_next - err_available <= 1);

    // A cursor past the retained end is rejected, not silently clamped.
    const beyond = try controlResult(&fixture, a, .{ .action = .logs, .id = id, .stdout_offset = out_total + 1 }, &cancel);
    try std.testing.expect(beyond.is_error);

    // Unsafe bytes and backslashes are escaped in text while the cursors keep
    // counting the original bytes. Tab/newline are printable by the shared
    // renderer, so only the invalid byte and backslash grow the text.
    const unsafe_receipt = try startJson(&fixture, a, "printf 'a\\377b\\\\c\\td\\n'", 5000, &cancel);
    const unsafe_id = try receiptId(a, unsafe_receipt);
    _ = try waitTerminal(&fixture, a, unsafe_id, &cancel);
    const escaped = try controlJson(&fixture, a, .{ .action = .logs, .id = unsafe_id, .stdout_offset = 0, .stderr_offset = 0, .limit = 4096 }, &cancel);
    const escaped_out = escaped.object.get("stdout").?.object;
    const text = escaped_out.get("text").?.string;
    const raw_total: u64 = @intCast(escaped_out.get("total_bytes").?.integer);
    try std.testing.expectEqual(@as(u64, 8), raw_total);
    try std.testing.expect(std.mem.indexOf(u8, text, "\\xff") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\\\\") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, text, '\t') != null);
    try std.testing.expect(text.len > raw_total);
    try std.testing.expectEqual(raw_total, @as(u64, @intCast(escaped_out.get("next_offset").?.integer)));

    // Short output remains available in full.
    const tiny_receipt = try startJson(&fixture, a, "printf 0123456789", 5000, &cancel);
    const tiny_id = try receiptId(a, tiny_receipt);
    _ = try waitTerminal(&fixture, a, tiny_id, &cancel);
    const tiny = try controlJson(&fixture, a, .{ .action = .logs, .id = tiny_id, .stdout_offset = 0, .stderr_offset = 0, .limit = 4096 }, &cancel);
    const tiny_out = tiny.object.get("stdout").?.object;
    try std.testing.expectEqual(@as(u64, 10), @as(u64, @intCast(tiny_out.get("total_bytes").?.integer)));
    try std.testing.expectEqualStrings("0123456789", tiny_out.get("text").?.string);
    try std.testing.expectEqual(@as(i64, 0), tiny_out.get("lost_bytes").?.integer);
}
test "non-zero exit and stdin EOF are observed, not guessed" {
    var fixture: Fixture = undefined;
    try Fixture.init(&fixture);
    defer fixture.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cancel: p.Cancellation = .{};

    // `cat` sees EOF immediately because stdin is /dev/null; the shell then
    // exits 7, which status must report without treating it as a tool failure.
    const receipt = try startJson(&fixture, a, "cat >/dev/null; exit 7", 5000, &cancel);
    const id = try receiptId(a, receipt);
    const terminal = try waitTerminal(&fixture, a, id, &cancel);
    try std.testing.expectEqualStrings("exited", stateOf(terminal));
    try std.testing.expectEqual(@as(i64, 7), terminal.object.get("exit_code").?.integer);
    try std.testing.expect(terminal.object.get("pid").?.integer > 1);
}
test "pre-cancel leaves no retained service; handshake cancel and startup timeout stay distinct" {
    var fixture: Fixture = undefined;
    try Fixture.init(&fixture);
    defer fixture.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var canceled_before: p.Cancellation = .{};
    canceled_before.cancel();
    const pre_cancel_result = try startText(&fixture, a, "printf NEVER", 5000, &canceled_before);
    try std.testing.expect(pre_cancel_result.is_error and pre_cancel_result.canceled);
    var cancel: p.Cancellation = .{};
    const after_pre_cancel = try controlJson(&fixture, a, .{ .action = .list }, &cancel);
    try std.testing.expectEqual(@as(i64, 0), after_pre_cancel.object.get("total").?.integer);

    // Test seam: hold the startup handshake so the caller token can be
    // delivered before fork/handoff. It must behave as caller cancellation.
    fixture.service.test_hold_handshake_ms = 300;
    var handshake_cancel: p.Cancellation = .{};
    const thread = try std.Thread.spawn(.{}, cancelAfter, .{ &handshake_cancel, 30 });
    defer thread.join();
    const handshake_result = try startText(&fixture, a, "printf HANDSHAKE", 5000, &handshake_cancel);
    try std.testing.expect(handshake_result.is_error and handshake_result.canceled);
    const after_handshake = try controlJson(&fixture, a, .{ .action = .list }, &cancel);
    try std.testing.expectEqual(@as(i64, 0), after_handshake.object.get("total").?.integer);

    // A startup timeout is a failed start, not cancellation, and does not
    // poison the manager for later ordinary starts.
    const timeout_result = try startText(&fixture, a, "printf TIMEOUT", 20, &cancel);
    try std.testing.expect(timeout_result.is_error and !timeout_result.canceled);
    const still_usable = try startJson(&fixture, a, "printf AFTER_TIMEOUT", 5000, &cancel);
    const usable_id = try receiptId(a, still_usable);
    _ = try waitTerminal(&fixture, a, usable_id, &cancel);
}
test "deterministic construction OOM fails before spawn and leaves no owned service" {
    var fixture: Fixture = undefined;
    try Fixture.init(&fixture);
    defer fixture.deinit();

    // Dedicated manager over the same real root/env but a failing allocator.
    // fail_index 0 makes the first reservation (viewport storage) fail
    // deterministically; it is disabled right after so the same fixture can
    // prove recovery. No checkAllAllocationFailures loop forks real commands.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var oom_service: manager.BackgroundService = .{};
    oom_service.deps = .{
        .allocator = failing.allocator(),
        .io = fixture.io,
        .root = &fixture.root,
        .environment = &fixture.env,
    };
    defer oom_service.deinit();
    var cancel: p.Cancellation = .{};
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    if (oom_service.service().start(a, startArgs("printf OOM", 5000), &cancel)) |_| {
        return error.ExpectedOutOfMemory;
    } else |err| try std.testing.expectEqual(error.OutOfMemory, err);

    failing.fail_index = std.math.maxInt(usize);
    const recovered = try oom_service.service().start(a, startArgs("printf RECOVERED", 5000), &cancel);
    try std.testing.expect(!recovered.is_error);
    const receipt = try std.json.parseFromSliceLeaky(std.json.Value, a, recovered.text, .{ .allocate = .alloc_always });
    const id = try receiptId(a, receipt);
    _ = try waitTerminalOf(&oom_service, a, id, &cancel);
}
test "receipt allocator OOM leaves no registered job and no dependency leak" {
    var fixture: Fixture = undefined;
    try Fixture.init(&fixture);
    defer fixture.deinit();
    var cancel: p.Cancellation = .{};
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var output = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const result = fixture.service.service().start(output.allocator(), startArgs("printf RECEIPT_OOM", 5000), &cancel);
    try std.testing.expectError(error.OutOfMemory, result);
    try std.testing.expectEqual(@as(usize, 0), output.allocated_bytes);

    const listed = try controlJson(&fixture, a, .{ .action = .list }, &cancel);
    try std.testing.expectEqual(@as(i64, 0), listed.object.get("total").?.integer);
    try std.testing.expectEqual(@as(usize, 0), listed.object.get("services").?.array.items.len);

    try fixture.closeService();
    try std.testing.expectEqual(@as(usize, 0), fixture.service.entries.items.len);
}
test "owned construction failure indices stay leak-free and recoverable" {
    // One pre-handoff viewport allocation, plus the original construction faults.
    for (0..8) |fail_index| {
        var fixture: Fixture = undefined;
        try Fixture.init(&fixture);
        defer fixture.deinit();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var cancel: p.Cancellation = .{};

        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        fixture.service.deps = .{
            .allocator = failing.allocator(),
            .io = fixture.io,
            .root = &fixture.root,
            .environment = &fixture.env,
        };
        const failed = fixture.service.service().start(a, startArgs("printf CONSTRUCT_FAIL", 5000), &cancel);
        try std.testing.expectError(error.OutOfMemory, failed);
        try std.testing.expectEqual(@as(usize, 0), fixture.service.entries.items.len);

        failing.fail_index = std.math.maxInt(usize);
        const listed = try controlJson(&fixture, a, .{ .action = .list }, &cancel);
        try std.testing.expectEqual(@as(i64, 0), listed.object.get("total").?.integer);

        const recovered = try startJson(&fixture, a, "printf CONSTRUCT_OK", 5000, &cancel);
        const id = try receiptId(a, recovered);
        _ = try waitTerminal(&fixture, a, id, &cancel);
        const stopped = try controlJson(&fixture, a, .{ .action = .stop, .id = id }, &cancel);
        try std.testing.expect(!std.mem.eql(u8, stateOf(try statusService(a, stopped)), "running"));

        try fixture.closeService();
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}
test "future creation failure leaves no registered job" {
    var fixture: Fixture = undefined;
    try Fixture.init(&fixture);
    defer fixture.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cancel: p.Cancellation = .{};

    var vtable = std.testing.io.vtable.*;
    vtable.concurrent = rejectConcurrent;
    var wrapped = std.testing.io;
    wrapped.vtable = &vtable;
    fixture.service.deps = .{
        .allocator = std.testing.allocator,
        .io = wrapped,
        .root = &fixture.root,
        .environment = &fixture.env,
    };

    const failed = fixture.service.service().start(a, startArgs("printf NO_FUTURE", 5000), &cancel);
    try std.testing.expectError(error.ConcurrencyUnavailable, failed);
    try std.testing.expectEqual(@as(usize, 0), fixture.service.entries.items.len);

    const listed = try controlJson(&fixture, a, .{ .action = .list }, &cancel);
    try std.testing.expectEqual(@as(i64, 0), listed.object.get("total").?.integer);
    try std.testing.expectEqual(@as(usize, 0), listed.object.get("services").?.array.items.len);
}
test "TERM-ignoring service is escalated to KILL without caller cancellation" {
    var fixture: Fixture = undefined;
    try Fixture.init(&fixture);
    defer fixture.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cancel: p.Cancellation = .{};

    const started = try fixture.service.service().start(a, .{
        .command = "trap '' TERM; printf KILL-READY; while :; do :; done",
        .startup_timeout_ms = 5000,
        .term_grace_ms = 40,
        .cleanup_timeout_ms = 3000,
    }, &cancel);
    try std.testing.expect(!started.is_error);
    const receipt = try std.json.parseFromSliceLeaky(std.json.Value, a, started.text, .{ .allocate = .alloc_always });
    const id = try receiptId(a, receipt);

    // Wait for the real trap-installed marker before stopping; sleeping would
    // race the shell setup and could test a default TERM disposition instead.
    _ = try waitLogContains(&fixture, a, id, "KILL-READY", &cancel);
    const stopped = try controlJson(&fixture, a, .{ .action = .stop, .id = id }, &cancel);
    const service = try statusService(a, stopped);
    try std.testing.expectEqual(@as(i64, 9), service.object.get("signal").?.integer);
    try std.testing.expectEqualStrings("SIGKILL", service.object.get("signal_name").?.string);
    try std.testing.expect(!cancel.isRequested());

    try fixture.closeService();
}
test "stopping an already exited job keeps its exit record" {
    var fixture: Fixture = undefined;
    try Fixture.init(&fixture);
    defer fixture.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cancel: p.Cancellation = .{};

    const receipt = try startJson(&fixture, a, "cat >/dev/null; exit 7", 5000, &cancel);
    const id = try receiptId(a, receipt);
    const terminal = try waitTerminal(&fixture, a, id, &cancel);
    try std.testing.expectEqualStrings("exited", stateOf(terminal));
    try std.testing.expectEqual(@as(i64, 7), terminal.object.get("exit_code").?.integer);

    // Repeated stop only reads the retained record; it must not rewrite the
    // natural exit code into a fabricated "stopped" state.
    const first = try controlJson(&fixture, a, .{ .action = .stop, .id = id }, &cancel);
    const first_service = try statusService(a, first);
    try std.testing.expectEqualStrings("exited", stateOf(first_service));
    try std.testing.expectEqual(@as(i64, 7), first_service.object.get("exit_code").?.integer);
    try std.testing.expect(!first_service.object.contains("signal_name"));

    const second = try controlJson(&fixture, a, .{ .action = .stop, .id = id }, &cancel);
    const second_service = try statusService(a, second);
    try std.testing.expectEqualStrings("exited", stateOf(second_service));
    try std.testing.expectEqual(@as(i64, 7), second_service.object.get("exit_code").?.integer);
}
test "graceful stop keeps both TERM cleanup streams in the log ring" {
    var fixture: Fixture = undefined;
    try Fixture.init(&fixture);
    defer fixture.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cancel: p.Cancellation = .{};

    // The trap writes to both pipes and exits 0, so a stopped job still owns
    // real post-TERM bytes on stdout and stderr.
    const receipt = try startJson(&fixture, a, "trap 'printf STOPPING-OUT; printf STOPPING-ERR >&2; exit 0' TERM; printf LOG-READY; while :; do :; done", 5000, &cancel);
    const id = try receiptId(a, receipt);

    // The live marker proves the trap is installed, not merely that a process exists.
    const running = try waitLogContains(&fixture, a, id, "LOG-READY", &cancel);
    try std.testing.expect(std.mem.indexOf(u8, running.object.get("text").?.string, "LOG-READY") != null);

    const stopped = try controlJson(&fixture, a, .{ .action = .stop, .id = id }, &cancel);
    const service = try statusService(a, stopped);
    try std.testing.expect(!std.mem.eql(u8, stateOf(service), "running"));
    // Stopping is the job owner's request, never the caller's token.
    try std.testing.expect(!cancel.isRequested());

    // Both cleanup writes must survive cancellation; their raw cursors count
    // source bytes (9+12 and 12), not escaped text length.
    const logs = try controlJson(&fixture, a, .{ .action = .logs, .id = id, .stdout_offset = 0, .stderr_offset = 0, .limit = 4096 }, &cancel);
    const out = logs.object.get("stdout").?.object;
    const err = logs.object.get("stderr").?.object;
    const out_text = out.get("text").?.string;
    const err_text = err.get("text").?.string;
    try std.testing.expect(std.mem.indexOf(u8, out_text, "LOG-READY") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_text, "STOPPING-OUT") != null);
    try std.testing.expect(std.mem.indexOf(u8, err_text, "STOPPING-ERR") != null);
    try std.testing.expectEqual(@as(u64, 21), @as(u64, @intCast(out.get("total_bytes").?.integer)));
    try std.testing.expectEqual(@as(u64, 21), @as(u64, @intCast(out.get("next_offset").?.integer)));
    try std.testing.expectEqual(@as(u64, 12), @as(u64, @intCast(err.get("total_bytes").?.integer)));
    try std.testing.expectEqual(@as(u64, 12), @as(u64, @intCast(err.get("next_offset").?.integer)));

    try fixture.closeService();
}
