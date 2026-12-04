test "synchronous codex login requires async action" {
    var context: u8 = 0;
    try std.testing.expectError(error.AsyncRequired, Frontend.noCodexLogin(&context, .start, 1));
}
test "pending codex URL publication wakes once" {
    var frontend: Frontend = .{ .a = std.testing.allocator, .communication = undefined, .view = try testProjection(false, "model"), .revision = 10 };
    defer frontend.view.deinit();
    defer if (frontend.retired) |retired| retired.deinit();
    frontend.view.state.codex_login = .{ .generation = 3, .status = .pending };
    const pending = try testProjection(false, "model");
    pending.state.codex_login = .{ .generation = 3, .status = .pending, .url_len = frontend_test_url.len };
    @memcpy(pending.state.codex_login.url[0..frontend_test_url.len], frontend_test_url);
    frontend.adopt(.{ .generation = 1, .revision = 11, .watermark = 0, .ordered = false, .projection = pending });
    try std.testing.expect(Frontend.metadataOwned(&frontend, false));
    try std.testing.expect(!Frontend.metadataOwned(&frontend, false));
}
test "metadata-only view wakes once; old watch and old owner cannot replace its result" {
    var frontend: Frontend = .{ .a = std.testing.allocator, .communication = undefined, .view = try testProjection(false, "model"), .revision = 10 };
    defer frontend.view.deinit();
    defer if (frontend.retired) |retired| retired.deinit();
    const done = try testProjection(false, "model");
    done.state.metadata_refresh = .{ .generation = 5, .revision = 2, .origin = .manual, .phase = .finished, .result = .official_failed };
    frontend.adopt(.{ .generation = 1, .revision = 12, .watermark = 0, .ordered = false, .projection = done });
    try std.testing.expect(Frontend.metadataOwned(&frontend, false));
    for ([_]u64{ 10, 13 }) |rev| {
        const watch = try testProjection(false, "model");
        watch.state.metadata_refresh = if (rev == 13) frontend.view.state.metadata_refresh else .{};
        frontend.adopt(.{ .generation = 1, .revision = rev, .watermark = 0, .ordered = true, .projection = watch });
        try std.testing.expect(!Frontend.metadataOwned(&frontend, false));
        try std.testing.expectEqual(.official_failed, frontend.view.state.metadata_refresh.result);
    }
    frontend.adopt(.{ .generation = 2, .revision = 1, .watermark = 0, .ordered = true, .projection = try testProjection(false, "new") });
    frontend.adopt(.{ .generation = 1, .revision = 14, .watermark = 0, .ordered = true, .projection = try testProjection(false, "old") });
    try std.testing.expectEqual(@as(u64, 0), frontend.view.state.metadata_refresh.generation);
    try std.testing.expectEqualStrings("new", frontend.view.state.model);
}

test "identical and stale codex views do not wake" {
    var frontend: Frontend = .{ .a = std.testing.allocator, .communication = undefined, .view = try testProjection(false, "model"), .revision = 10 };
    defer frontend.view.deinit();
    defer if (frontend.retired) |retired| retired.deinit();
    frontend.view.state.codex_login = .{ .generation = 3, .status = .pending, .url_len = frontend_test_url.len };
    @memcpy(frontend.view.state.codex_login.url[0..frontend_test_url.len], frontend_test_url);
    const same = try testProjection(false, "model");
    same.state.codex_login = frontend.view.state.codex_login;
    same.state.codex_login.url[frontend_test_url.len] = 42; // Unused array padding is not presentation.
    frontend.adopt(.{ .generation = 1, .revision = 11, .watermark = 0, .ordered = false, .projection = same });
    try std.testing.expect(!Frontend.metadataOwned(&frontend, false));
    const stale = try testProjection(false, "model");
    stale.state.codex_login = .{ .generation = 2, .status = .failed, .failure = .denied };
    frontend.adopt(.{ .generation = 1, .revision = 10, .watermark = 0, .ordered = false, .projection = stale });
    try std.testing.expect(!Frontend.metadataOwned(&frontend, false));
    try std.testing.expectEqualStrings(frontend_test_url, frontend.view.state.codex_login.authorizationUrl());
}
test "configuration-only publications notify the UI once without polling the owner" {
    var frontend: Frontend = .{ .a = std.testing.allocator, .communication = undefined, .view = try testProjection(false, "old"), .revision = 10 };
    defer frontend.view.deinit();
    defer if (frontend.retired) |retired| retired.deinit();
    try std.testing.expect(!Frontend.metadataOwned(&frontend, false));
    const changed = try testProjection(false, "new");
    changed.configuration_revision = 1;
    frontend.adopt(.{ .generation = 1, .revision = 11, .watermark = 0, .ordered = false, .projection = changed });
    try std.testing.expectEqualStrings("new", Frontend.current(&frontend).model);
    try std.testing.expect(Frontend.metadataOwned(&frontend, false));
    try std.testing.expect(!Frontend.metadataOwned(&frontend, true));
    frontend.adopt(.{ .generation = 1, .revision = 9, .watermark = 0, .ordered = false, .projection = try testProjection(false, "stale") });
    try std.testing.expect(!Frontend.metadataOwned(&frontend, false));
    try std.testing.expectEqualStrings("new", Frontend.current(&frontend).model);
    const activity_only = try testProjection(true, "new");
    activity_only.configuration_revision = 1;
    frontend.adopt(.{ .generation = 1, .revision = 12, .watermark = 1, .ordered = true, .projection = activity_only });
    try std.testing.expect(frontend.view.snapshot.busy);
    try std.testing.expect(!Frontend.metadataOwned(&frontend, false));
}
test "task projections publish without bypassing visible row invalidation" {
    const a = std.testing.allocator;
    var owner: Communication = .{ .client = undefined, .a = a, .io = std.testing.io, .wake = try @import("../platform/wakeup.zig").Wakeup.init(), .ready = undefined, .identity = undefined, .revision = 0, .stream_revision = 0 };
    defer owner.wake.deinit();
    defer owner.displays.deinit(a);
    var f: Frontend = .{ .a = a, .communication = &owner, .view = try testProjection(true, "model"), .revision = 1 };
    defer f.view.deinit();
    defer if (f.retired) |retired| retired.deinit();
    const projection = try testProjection(true, "model");
    var rows: [8]@import("../core/subagent_status.zig").Row = @splat(.{});
    var tasks: @import("../core/subagent_status.zig").View = .{ .revision = 2, .rows = &rows };
    for (&rows, 1..) |*row, id| row.id = id;
    projection.snapshot.tasks = tasks;
    projection.state.tasks = tasks;
    f.adopt(.{ .generation = 1, .revision = 2, .ordered = true, .watermark = 1, .projection = projection });
    try std.testing.expectEqualDeep(tasks, Frontend.current(&f).tasks);
    try std.testing.expect(!Frontend.metadataOwned(&f, false));
    for (3..5) |rev| {
        tasks.revision = rev;
        rows[7].unread = rev;
        const jobs: @import("../core/background_status.zig").View = .{ .active_count = @intFromBool(rev == 4) };
        try owner.displays.append(a, .{ .generation = 1, .value = .{ .activity = .{ .a = a, .revision = rev, .jobs = jobs, .tasks = try tasks.clone(a) } } });
        try std.testing.expect(try Frontend.poll(&f, a) == null);
        try std.testing.expectEqualDeep(tasks, Frontend.current(&f).tasks);
        try std.testing.expectEqualDeep(tasks, Frontend.snapshot(&f).tasks);
        try std.testing.expectEqual(rev == 4, Frontend.metadataOwned(&f, false));
    }
}

test "child status handoff jobs-only delta retains overtaking full baseline and drops stale owned rows and events" {
    const a = std.testing.allocator;
    var owner: Communication = .{ .client = undefined, .a = a, .io = std.testing.io, .wake = try @import("../platform/wakeup.zig").Wakeup.init(), .ready = undefined, .identity = undefined, .revision = 0, .stream_revision = 0 };
    defer owner.wake.deinit();
    defer owner.displays.deinit(a);
    var f: Frontend = .{ .a = a, .communication = &owner, .view = try testProjection(true, "old"), .revision = 1 };
    defer f.view.deinit();
    defer if (f.retired) |retired| retired.deinit();
    const rows: @import("../core/subagent_status.zig").View = .{ .revision = 7, .rows = &.{ .{ .id = 2 }, .{ .id = 8 } } };
    const ahead = try testProjection(true, "control");
    ahead.state.tasks = try rows.clone(ahead.arena.allocator());
    ahead.snapshot.tasks = ahead.state.tasks;
    const obsolete: @import("../core/subagent_status.zig").View = .{ .revision = 6, .rows = &.{.{ .id = 1 }} };
    for ([_]u64{ 1, 2 }) |generation| try owner.displays.append(a, .{ .generation = generation, .value = .{ .activity = .{ .a = a, .revision = 5, .jobs = .{}, .tasks = try obsolete.clone(a) } } });
    try owner.displays.append(a, .{ .generation = 1, .value = .{ .event = try session.ownEvent(a, 1, .{ .text = "stale event" }) } });
    f.adopt(.{ .generation = 2, .revision = 6, .ordered = false, .watermark = 1, .projection = ahead });
    try owner.displays.append(a, .{ .generation = 2, .value = .{ .activity = .{ .a = a, .revision = 7, .jobs = .{ .active_count = 2 }, .tasks = null } } });
    try std.testing.expect((try Frontend.poll(&f, a)) == null);
    try std.testing.expectEqual(@as(u64, 7), f.revision);
    try std.testing.expectEqual(@as(usize, 2), f.view.state.background.active_count);
    try std.testing.expect(rows.eql(f.view.state.tasks) and rows.eql(f.view.snapshot.tasks));
    try std.testing.expect(f.view.activity_rows.len == 0 and f.view.state.tasks.rows.ptr == ahead.state.tasks.rows.ptr);
}

test "idle suggestion is delivered only by the ordered view even if a completion overtakes it" {
    var f: Frontend = .{ .a = std.testing.allocator, .communication = undefined, .view = try testProjection(false, "old"), .revision = 1 };
    defer f.view.deinit();
    defer if (f.retired) |retired| retired.deinit();
    const ahead = try testProjection(false, "new settings");
    ahead.state.suggestion = .{ .status = .ready, .generation = 2, .text = .from("Later") };
    f.adopt(.{ .generation = 1, .revision = 8, .ordered = false, .watermark = 5, .projection = ahead });
    try std.testing.expectEqual(.idle, Frontend.current(&f).suggestion.status);
    try std.testing.expect(!Frontend.metadataOwned(&f, false));
    for ([_]u64{ 4, 5, 6 }, 0..) |rev, index| {
        const ordered = try testProjection(false, "old settings");
        ordered.state.suggestion = if (index == 1) .{ .status = .generating, .generation = 2 } else .{ .status = .ready, .generation = 2, .text = .from("Later") };
        f.adopt(.{ .generation = 1, .revision = rev, .ordered = true, .watermark = if (index == 0) 4 else 5, .projection = ordered });
        try std.testing.expect(!Frontend.metadataOwned(&f, false));
        try std.testing.expectEqual(([_]@import("../core/suggestion.zig").Status{ .idle, .generating, .ready })[index], Frontend.current(&f).suggestion.status);
        try std.testing.expectEqualDeep(Frontend.current(&f).suggestion, Frontend.snapshot(&f).suggestion);
        try std.testing.expect(!Frontend.snapshot(&f).busy);
    }
    try std.testing.expectEqualStrings("Later", f.view.state.suggestion.text.slice());
    f.adopt(.{ .generation = 2, .revision = 9, .ordered = false, .watermark = 0, .projection = try testProjection(false, "replacement") });
    const stale = try testProjection(false, "old session");
    stale.state.suggestion = .{ .status = .ready, .generation = 99, .text = .from("Old") };
    f.adopt(.{ .generation = 1, .revision = 100, .ordered = true, .watermark = 10, .projection = stale });
    try std.testing.expectEqual(.idle, f.view.state.suggestion.status);
    try std.testing.expectEqualStrings("", f.view.snapshot.suggestion.text.slice());
}
test "suggestion lost watch fence survives queued frames and overtaking same-epoch control replies" {
    var fence: std.atomic.Value(u64) = .init(1);
    var f: Frontend = .{ .a = std.testing.allocator, .communication = undefined, .view = try testProjection(false, "initial"), .revision = 1, .suggestion_fence = &fence };
    defer f.view.deinit();
    defer if (f.retired) |retired| retired.deinit();
    const old = try testProjection(false, "initial");
    old.suggestion_stamp = 1;
    old.state.suggestion = .{ .generation = 5, .status = .ready, .text = .from("Before EOF") };
    old.snapshot.suggestion = old.state.suggestion;
    f.adopt(.{ .generation = 1, .revision = 2, .ordered = true, .watermark = 5, .projection = old });
    try std.testing.expectEqual(.ready, Frontend.current(&f).suggestion.status);
    fence.store(2, .release);
    const control = try testProjection(false, "new settings");
    control.suggestion_stamp = 2;
    control.state.suggestion = .{ .generation = 6, .status = .ready, .text = .from("Control is not proof") };
    control.snapshot.suggestion = control.state.suggestion;
    f.adopt(.{ .generation = 1, .revision = 8, .ordered = false, .watermark = 5, .projection = control });
    try std.testing.expectEqual(.idle, Frontend.snapshot(&f).suggestion.status);
    const queued = try testProjection(false, "old settings");
    queued.suggestion_stamp = 1;
    queued.state.suggestion = .{ .generation = 5, .status = .ready, .text = .from("Old queued snapshot") };
    f.adopt(.{ .generation = 1, .revision = 3, .ordered = true, .watermark = 5, .projection = queued });
    try std.testing.expectEqual(.idle, Frontend.current(&f).suggestion.status);
    const caught_up = try testProjection(false, "old settings");
    caught_up.suggestion_stamp = 2;
    caught_up.state.suggestion = .{ .generation = 5, .status = .ready, .text = .from("After catchup") };
    f.adopt(.{ .generation = 1, .revision = 7, .ordered = true, .watermark = 5, .projection = caught_up });
    try std.testing.expectEqualStrings("After catchup", Frontend.current(&f).suggestion.text.slice());
    try std.testing.expectEqualStrings("new settings", Frontend.current(&f).model);
}

test "newer control settings cannot erase an ordered idle acknowledgement" {
    var frontend: Frontend = .{ .a = std.testing.allocator, .communication = undefined, .view = try testProjection(true, "old-settings"), .generation = 2, .revision = 10 };
    defer frontend.view.deinit();
    defer if (frontend.retired) |retired| retired.deinit();
    frontend.adopt(.{ .generation = 2, .revision = 12, .watermark = 20, .ordered = false, .projection = try testProjection(false, "new-settings") });
    try std.testing.expect(frontend.view.snapshot.busy);
    // Older task's idle must not settle the accepted task at watermark 20.
    frontend.adopt(.{ .generation = 2, .revision = 11, .watermark = 19, .ordered = true, .projection = try testProjection(false, "stale-settings") });
    try std.testing.expect(frontend.view.snapshot.busy);
    // This reaches the consumer only after its preceding terminal event. Even
    // though settings overtook its revision, idle must still be acknowledged.
    frontend.adopt(.{ .generation = 2, .revision = 11, .watermark = 20, .ordered = true, .projection = try testProjection(false, "stale-settings") });
    try std.testing.expect(!frontend.view.snapshot.busy);
    try std.testing.expect(!frontend.view.state.busy);
    try std.testing.expectEqualStrings("new-settings", frontend.view.state.model);
    frontend.adopt(.{ .generation = 1, .revision = 100, .watermark = 100, .ordered = true, .projection = try testProjection(true, "old-session") });
    try std.testing.expectEqual(@as(u64, 2), frontend.generation);
    try std.testing.expect(!frontend.view.snapshot.busy);
}
