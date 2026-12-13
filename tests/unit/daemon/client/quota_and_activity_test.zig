test "usage and quota snapshot roundtrip uses original decimal and wide session counts" {
    const a = testing.allocator;
    const snapshot: protocol.Snapshot = .{
        .session = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".*,
        .project = "/test",
        .owner = .foreground,
        .usage_totals = .{ .input = std.math.maxInt(u64), .output = 2, .total = std.math.maxInt(u64), .incomplete = true },
        .quota = .{ .provider = .deepseek, .status = .ready, .available = true, .cny = try quota_view.Amount.parse("26.80000"), .updated_unix = 1700000000, .stale = true },
    };
    var window = snapshot;
    window.quota = .{ .provider = .openai_codex, .status = .ready, .primary = .{ .used_percent = 100, .duration_seconds = 18000, .reset_unix = 1700018000 }, .secondary = .{ .used_percent = 80 } };
    for ([_]protocol.Snapshot{ snapshot, window }) |sample| {
        var out = protocol.Out.init(a);
        defer out.deinit();
        try out.ok(1);
        try protocol.encodeSnapshot(&out, sample);
        const frame = try out.finish();
        defer a.free(frame);
        var reply = try parseObject(a, frame);
        defer reply.deinit();
        const map = reply.field("snapshot").?.object;
        try testing.expectEqualDeep(sample.usage_totals, try decodeSessionTotals(map));
        try testing.expectEqualDeep(sample.quota, try decodeQuota(map));
    }
    const empty: std.json.ObjectMap = .empty;
    try testing.expect((try decodeSessionTotals(empty)).incomplete);
    try testing.expectEqual(quota_view.Status.unsupported, (try decodeQuota(empty)).status);
}

test "watch projects recording failures independently and never adopts arbitrary peer error text" {
    var pair = try pairOf(testing.allocator);
    defer pair.deinit();
    const client = pair.client;
    client.session = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".*;
    var out = protocol.Out.init(testing.allocator);
    defer out.deinit();
    try out.ok(1);
    try protocol.encodeSnapshot(&out, .{ .session = client.session.?, .epoch = client.epoch, .project = "/fixture", .owner = .foreground, .log_error = error.SensitiveSelection, .checkpoint_error = error.ResumeConflict, .title_error = error.IsDir });
    const bytes = try out.finish();
    defer testing.allocator.free(bytes);
    var reply = try parseObject(testing.allocator, bytes);
    defer reply.deinit();
    const map = &reply.object.getPtr("snapshot").?.object;
    try client.adoptSnapshotMode(&reply, true);
    const view = try client.exportProjection();
    defer view.deinit();
    try testing.expectEqual(error.SensitiveSelection, view.state.log_error.?);
    try testing.expectEqual(error.ResumeConflict, view.state.checkpoint_error.?);
    try testing.expectEqual(error.IsDir, view.state.title_error.?);
    map.getPtr("title_error").?.* = .{ .string = "private path or credential" };
    try client.adoptSnapshotMode(&reply, true);
    try testing.expectEqual(error.StorageFailure, client.cache.title_error.?);
    _ = map.swapRemove("journal_error");
    _ = map.swapRemove("checkpoint_error");
    _ = map.swapRemove("title_error");
    try client.adoptSnapshot(&reply); // An overtaking control reply cannot erase the watch.
    try testing.expectEqual(error.SensitiveSelection, client.cache.log_error.?);
    try client.adoptSnapshotMode(&reply, true);
    try testing.expect(client.cache.log_error == null and client.cache.checkpoint_error == null and client.cache.title_error == null);
}

test "settings save errors belong to the owner, not to the client reading its reply" {
    var pair = try pairOf(testing.allocator);
    defer pair.deinit();
    const client = pair.client;
    for ([_]struct { fields: []const u8, owner_error: ?anyerror, invalid: bool = false }{
        .{ .fields = "\"settings_error\":\"AuthVersionConflict\"", .owner_error = error.AuthVersionConflict },
        // A malformed reply is a client advisory, not a new owner save result.
        .{ .fields = "\"settings_error\":42", .owner_error = error.AuthVersionConflict, .invalid = true },
        .{ .fields = "\"settings_error\":null", .owner_error = null },
        .{ .fields = "\"settings_error\":\"private path or credential\"", .owner_error = error.StorageFailure },
        .{ .fields = "\"available\":true", .owner_error = null }, // Legacy omission clears the prior failure.
        .{ .fields = "\"settings_error\":\"NoSpaceLeft\"", .owner_error = error.NoSpaceLeft },
    }) |case| {
        try pair.reply(pair.nextId(), case.fields);
        client.refreshSettings();
        const view = try client.exportProjection();
        defer view.deinit();
        try testing.expect(std.meta.eql(case.owner_error, view.state.settings_error));
        if (case.invalid) {
            const notice = view.state.settings_notice orelse return error.MissingClientAdvisory;
            try testing.expectEqual(.client, notice.event.source);
            try testing.expectEqualStrings("Cannot read settings reply: invalid response", notice.text);
        } else try testing.expect(view.state.settings_notice == null);
    }
    client.loseView();
    try testing.expect(client.state.settings_error == null);
}

const QuotaFixture = struct {
    fn settings(client: *Client, binding: ?u64) !void {
        var out = protocol.Out.init(testing.allocator);
        defer out.deinit();
        try out.ok(1);
        try out.field("base_url", "https://api.deepseek.com");
        try out.field("selection_name", "unchanged-alias/model");
        if (binding) |n| try out.field("quota_binding", n);
        const bytes = try out.finish();
        defer testing.allocator.free(bytes);
        var reply = try parseObject(testing.allocator, bytes);
        defer reply.deinit();
        try client.adoptSettings(reply.object, .worker);
    }

    fn snapshot(client: *Client, binding: ?u64, amount: []const u8, total: u64, ordered: bool) !void {
        var out = protocol.Out.init(testing.allocator);
        defer out.deinit();
        try out.ok(1);
        try out.field("through", client.cursor);
        try protocol.encodeSnapshot(&out, .{ .session = client.session.?, .owner = .foreground, .project = client.currentProject(), .epoch = client.epoch, .attached = true, .quota_binding = binding orelse 0, .quota = .{ .provider = .deepseek, .status = .ready, .usd = try quota_view.Amount.parse(amount) }, .usage_totals = .{ .input = total, .total = total } });
        const bytes = try out.finish();
        defer testing.allocator.free(bytes);
        var reply = try parseObject(testing.allocator, bytes);
        defer reply.deinit();
        if (binding == null) _ = reply.object.getPtr("snapshot").?.object.swapRemove("quota_binding");
        try client.adoptSnapshotMode(&reply, ordered);
    }

    fn expectDisplay(client: *Client, amount: ?[]const u8, total: u64, incomplete: bool) !void {
        const usage = @import("../ui/usage.zig");
        const projection = try client.exportProjection();
        defer projection.deinit();
        const state = projection.state;
        const doc = try usage.details(testing.allocator, state.usage_totals, state.quota, 0, state.initial_context, null);
        defer testing.allocator.free(doc);
        var buf: [96]u8 = undefined;
        const total_line = try std.fmt.bufPrint(&buf, "\nTotal: {d}\n", .{total});
        try testing.expect(std.mem.find(u8, doc, total_line) != null);
        try testing.expectEqual(incomplete, std.mem.find(u8, doc, "Token counts are partial.") != null);
        var badge_buf: [96]u8 = undefined;
        const badge = usage.completionBadge(&badge_buf, state.quota, 0);
        if (amount) |v| {
            try testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "${s}", .{v}), badge orelse return error.MissingBalance);
            try testing.expect(std.mem.find(u8, doc, try std.fmt.bufPrint(&buf, "Balance (USD): {s}\n", .{v})) != null);
        } else {
            try testing.expect(badge == null);
            try testing.expect(std.mem.find(u8, doc, "Balance (") == null);
        }
    }
};

test "setup quota settings cannot authorize an attached or disconnected worker" {
    const a = testing.allocator;
    const data = "{\"base_url\":\"https://api.deepseek.com\",\"quota_binding\":7,\"quota\":{\"provider\":\"deepseek\",\"status\":\"ready\",\"available\":true,\"stale\":false,\"updated_unix\":1,\"cny\":null,\"usd\":\"0.00\",\"primary\":null,\"secondary\":null,\"monthly\":null}}";
    var reply = try parseObject(a, data);
    defer reply.deinit();
    var setup = try connectClientWithControl(a);
    defer setup.deinit();
    const c = setup.client;
    try c.adoptSettings(reply.object, .control);
    try QuotaFixture.expectDisplay(c, "0.00", 0, false);
    // A changed binding followed by a refused settings read cannot leave a
    // spendable-looking amount from the previous setup identity.
    const poll_id = setup.nextId();
    try setup.reply(poll_id, "\"changed\":true,\"metadata_refresh\":null");
    try setup.replyErrorNamed(poll_id + 1, "internal", "ConfigurationUnavailable");
    try testing.expect(Client.pollModelsFn(c, false));
    try QuotaFixture.expectDisplay(c, null, 0, false);
    try c.adoptSettings(reply.object, .control);
    c.session = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".*;
    try QuotaFixture.expectDisplay(c, null, 0, true);
    var worker = try pairOf(a);
    defer worker.deinit();
    const w = worker.client;
    w.session = c.session;
    try QuotaFixture.snapshot(w, 7, "5", 1, true);
    try w.adoptSettings(reply.object, .control); // even the identical numeric binding belongs to a different host
    try QuotaFixture.expectDisplay(w, null, 1, false);
    try w.adoptSettings(reply.object, .worker);
    try QuotaFixture.expectDisplay(w, "5", 1, false);
}

test "quota projections join worker bindings, independently of provider alias and event watermark" {
    var pair = try pairOf(testing.allocator);
    defer pair.deinit();
    const c = pair.client;
    c.session = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".*;
    const a = std.math.maxInt(u64);
    try QuotaFixture.settings(c, a);
    try QuotaFixture.snapshot(c, a, "1.10", 0, true);
    try QuotaFixture.expectDisplay(c, "1.10", 0, false); // genuinely fresh
    try QuotaFixture.settings(c, 1); // same alias/key rotation, including generation wrap
    try QuotaFixture.expectDisplay(c, null, 0, false);
    try QuotaFixture.snapshot(c, 1, "2.20", 7, false); // newer control reply
    try QuotaFixture.snapshot(c, a, "1.10", 7, true); // delayed watch at the same through
    try QuotaFixture.expectDisplay(c, "2.20", 7, false);

    c.dirty = false;
    try QuotaFixture.snapshot(c, 2, "3.30", 7, true); // owner-side revalidation first
    try testing.expect(c.dirty);
    try QuotaFixture.expectDisplay(c, null, 7, false);
    c.dirty = false;
    try QuotaFixture.snapshot(c, 2, "3.30", 7, true);
    try testing.expect(!c.dirty); // not a refresh per frame
    try QuotaFixture.settings(c, null); // old settings cannot authorize an amount
    try QuotaFixture.expectDisplay(c, null, 7, false);
    try QuotaFixture.settings(c, 2);
    try QuotaFixture.expectDisplay(c, "3.30", 7, false);
    try QuotaFixture.snapshot(c, null, "4.40", 7, true); // old snapshot
    try QuotaFixture.expectDisplay(c, null, 7, false);
    try QuotaFixture.snapshot(c, 2, "3.30", 7, true);
    c.dropDisplayView();
    try testing.expect(c.session != null and c.conn == null);
    try QuotaFixture.expectDisplay(c, null, 0, true);
}

test "background view decoder requires exact bounded count" {
    const a = std.testing.allocator;
    const job = "{\"id\":\"test-1\",\"command\":\"sleep 3\",\"started_ms\":17}";
    const older = "{\"id\":\"old\",\"command\":\"first\",\"started_ms\":17}";
    const latest = "\"latest\":" ++ job ++ ",\"rows\":[" ++ older ++ "," ++ job ++ "]";
    const valid = try std.json.parseFromSlice(std.json.Value, a, "{\"active_count\":2," ++ latest ++ "}", .{});
    defer valid.deinit();
    const view = try decodeBackgroundView(a, valid.value);
    defer a.free(view.preview);
    try std.testing.expectEqual(@as(usize, 2), view.active_count);
    try std.testing.expectEqualStrings("test-1", view.latest.?.id.slice());
    try std.testing.expectEqualStrings("sleep 3", view.latest.?.command.slice());
    try std.testing.expectEqual(@as(u64, 17), view.latest.?.started_ms);
    try std.testing.expectEqualStrings("old", view.rows()[0].id.slice());
    try std.testing.expectEqualStrings("test-1", view.rows()[1].id.slice());
    const extra: [background.max_preview_rows + 1][]const u8 = @splat(job);
    const items = try std.mem.join(a, ",", &extra);
    defer a.free(items);
    const oversized = try std.fmt.allocPrint(a, "{{\"active_count\":{d},\"latest\":{s},\"rows\":[{s}]}}", .{ extra.len, job, items });
    defer a.free(oversized);
    for ([_][]const u8{
        "{}", "{\"active_count\":0}", "{\"active_count\":null," ++ latest ++ "}",
        "{\"active_count\":0,\"latest\":null}", // v16 shape is not an empty current list.
        "{\"active_count\":1,\"latest\":" ++ job ++ ",\"rows\":[]}",
        "{\"active_count\":2,\"latest\":" ++ job ++ ",\"rows\":[" ++ older ++ ",{}]}",
        oversized,
        "{\"active_count\":-1," ++ latest ++ "}",
        "{\"active_count\":1.0," ++ latest ++ "}",
        "{\"active_count\":1,\"extra\":0," ++ latest ++ "}",
        "{\"active_count\":1,\"latest\":null}",
        "{\"active_count\":0," ++ latest ++ "}",
    }) |json| {
        const invalid = try std.json.parseFromSlice(std.json.Value, a, json, .{});
        defer invalid.deinit();
        try std.testing.expectError(error.ProtocolError, decodeBackgroundView(a, invalid.value));
    }
}
test "tasks snapshots require an owned view even when empty" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    var reply = try parseObject(a, "{\"snapshot\":{\"metadata_refresh\":null,\"background\":{\"active_count\":0,\"latest\":null,\"rows\":[]},\"suggestion\":{\"generation\":0,\"status\":\"idle\",\"text\":\"\"}}}");
    defer reply.deinit();
    try testing.expectError(error.ProtocolError, pair.client.adoptSnapshot(&reply));
    try testing.expect(!pair.client.cache.valid);
}

test "child status handoff marks only event pages that replace registry rows" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    var watch = try TestWatch.start(client, 0);
    defer watch.peer.close();
    try watch.baseline(0, "");
    const tasks: subtask.View = .{ .revision = 9, .rows = &.{ .{ .id = 7 }, .{ .id = 8 } } };
    for (0..3) |seq| {
        var out = protocol.Out.init(a);
        defer out.deinit();
        try out.ok(1);
        try out.field("stream", "events");
        try out.field("epoch", client.epoch);
        try out.field("from", seq);
        try out.field("through", seq + 1);
        try protocol.encodeTaskView(&out, if (seq == 2) .{} else tasks);
        const job: background.Job = .{ .id = .from("job"), .command = .from("work"), .started_ms = 1 };
        try protocol.encodeBackgroundView(&out, if (seq == 1) .{ .active_count = 1, .latest = job, .preview = &.{job} } else .{});
        try out.beginArray("events");
        try out.endArray();
        const bytes = try out.finish();
        defer a.free(bytes);
        const before = client.publication_revision;
        try watch.deliver(bytes);
        try testing.expectEqual(before + 1, client.activity_publication_revision);
        try testing.expectEqual(seq != 1, client.activity_tasks_changed);
        try testing.expectEqual(if (seq == 2) @as(usize, 0) else tasks.rows.len, client.state.tasks.rows.len);
    }
}

test "maximum-height background viewport crosses watch without running processes or resending quiet rows" {
    const a = testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    const client = pair.client;
    var watch = try TestWatch.start(client, 0);
    defer watch.peer.close();
    try watch.baseline(0, "");
    const rows = try a.alloc(background.Job, @import("../core/display_limits.zig").max_terminal_rows);
    defer a.free(rows);
    try testing.expect(rows.len > 16);
    var buf: [32]u8 = undefined;
    for (rows, 0..) |*row, i| {
        const id = try std.fmt.bufPrint(&buf, "synthetic-{d}", .{i});
        row.* = .{ .id = .from(id), .command = .from(id), .started_ms = i };
    }
    var initial: ?[*]const background.Job = null;
    for (0..3) |seq| {
        var out = protocol.Out.init(a);
        defer out.deinit();
        try out.ok(1);
        try out.field("stream", "events");
        try out.field("epoch", client.epoch);
        try out.field("from", seq);
        try out.field("through", seq + 1);
        try protocol.encodeTaskView(&out, .{});
        if (seq == 0) {
            try protocol.encodeBackgroundView(&out, .{ .active_count = rows.len, .latest = rows[rows.len - 1], .preview = rows });
        } else if (seq == 1) {
            try out.field("background", @as(?u8, null));
        } else try protocol.encodeBackgroundView(&out, .{});
        try out.beginArray("events");
        try out.endArray();
        const bytes = try out.finish();
        defer a.free(bytes);
        const before = client.publication_revision;
        try watch.deliver(bytes);
        try testing.expectEqual(seq != 1, client.publication_revision != before);
        if (seq == 2) {
            try testing.expectEqual(@as(usize, 0), client.state.background.rows().len);
        } else {
            const jobs = client.state.background.rows();
            try testing.expectEqual(rows.len, jobs.len);
            for (jobs, rows) |actual, expected| try testing.expectEqualDeep(expected, actual);
            if (initial) |ptr| try testing.expectEqual(ptr, jobs.ptr) else initial = jobs.ptr;
            try testing.expectEqual(jobs.ptr, client.snap.background.rows().ptr);
        }
    }
}

test "owner tool ordinals reach owned client items and missing archive metadata stays absent" {
    const a = std.testing.allocator;
    var pair = try pairOf(a);
    defer pair.deinit();
    var page = try parseObject(a,
        \\{"epoch":5,"base":3,"entries":[{"t":"user","id":1,"v":"steer","tool_ordinal":7},{"t":"tool_started","id":3,"name":"bash","tool_ordinal":4},{"t":"user","id":2,"v":"archive"}]}
    );
    defer page.deinit();
    pair.client.epoch = 5;
    try pair.client.adoptHistory(&page);
    for (pair.client.pending.items, [_]?u64{ 7, 4, null }) |item, expected| {
        try std.testing.expect(item.history_replay);
        try std.testing.expectEqual(expected, item.tool_ordinal);
    }
}
