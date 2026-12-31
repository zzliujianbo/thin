test "replay keeps the last answer summary across watch pages and respects visible prompts and failures" {
    const a = std.testing.allocator;
    var fixture_host: TestHost = .{};
    const host = try fixture_host.open(.foreground);
    defer fixture_host.deinit();
    const attached = try dispatchJson(host, a, "{\"v\":21,\"id\":1,\"op\":\"attach\"}", 7);
    defer a.free(attached);

    const answer: r.Event = .{ .assistant_committed = &.{.{ .text = "answer" }} };
    const done: r.Event = .{ .finished = .{ .status = .success, .archived_summary = true, .duration_ms = 42, .tool_calls = 1 } };
    const prompt: r.Event = .{ .user_committed = .{ .id = 1, .text = "next question" } };
    try std.testing.expect(host.seedEvent(prompt, 0));
    try std.testing.expect(host.seedEvent(answer, null));
    try std.testing.expect(host.seedEvent(.{ .finished = .{ .status = .success, .archived_summary = true, .duration_ms = 16200, .tool_calls = 4 } }, null));
    for (0..protocol.max_events) |i| {
        try std.testing.expect(host.seedEvent(.{ .tool_result = .{ .id = i, .name = "bash", .result = .{ .text = "" } } }, i));
    }
    const failure: r.Event = .{ .finished = .{ .status = .failed, .archived_summary = true, .duration_ms = 1 } };
    for ([_]r.Event{ answer, done, answer, done, prompt, answer, done, failure, answer, done }) |event|
        try std.testing.expect(host.seedEvent(event, null));

    var since: u64 = 0;
    var completed: usize = 0;
    var pages: usize = 0;
    while (try host.watchEvents(a, 2, 1, since)) |page| {
        defer a.free(page.frame);
        pages += 1;
        since = page.through;
        var doc = try parseJson(a, page.frame);
        defer doc.deinit();
        for (doc.value.object.get("events").?.array.items) |entry| {
            if (!std.mem.eql(u8, entry.object.get("t").?.string, "finished")) continue;
            var decoded = try protocol.decodeEventValue(a, entry);
            defer decoded.deinit();
            const result = decoded.event.finished;
            try std.testing.expectEqual(completed < 2, result.hide_replay_summary);
            if (completed == 0) {
                try std.testing.expectEqual(@as(u32, 4), result.tool_calls);
                try std.testing.expectEqual(@as(?u64, 16200), result.duration_ms);
            }
            if (completed == 4) try std.testing.expectEqual(r.Status.failed, result.status);
            completed += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), pages);
    try std.testing.expectEqual(@as(usize, 6), completed);
}

test "cold checkpoint joins with a bounded first page and continues exactly once before live events" {
    const a = std.testing.allocator;
    var fixture_host: TestHost = .{};
    const host = try fixture_host.open(.daemon);
    defer fixture_host.deinit();
    for (0..protocol.max_events) |_| {
        try std.testing.expect(host.seedEvent(.{ .user_committed = .{ .id = 1, .text = "first page" } }, 0));
    }
    try std.testing.expect(host.seedEvent(.{ .assistant_committed = &.{.{ .text = "last answer" }} }, null));
    host.startup_history_through = host.startupHistoryThrough();
    host.observe(.{ .text = "live draft" }, false, true);
    const attached = try dispatchJson(host, a, "{\"v\":21,\"id\":1,\"op\":\"attach\"}", 7);
    defer a.free(attached);
    const cursor = try host.watchResume(1, null);
    try std.testing.expectEqual(@as(u64, protocol.max_events), cursor);
    const baseline = try host.watchBaseline(a, 2, 1);
    defer a.free(baseline);
    try std.testing.expectEqual(@as(usize, protocol.max_events), std.mem.count(u8, baseline, "first page"));
    try std.testing.expect(std.mem.find(u8, baseline, "last answer") == null);
    try std.testing.expect(std.mem.find(u8, baseline, "live draft") == null);
    try std.testing.expectError(error.InvalidSequence, host.watchResume(1, cursor));
    try host.watchOffered(1, cursor);
    try std.testing.expectEqual(cursor, try host.watchResume(1, cursor));
    try std.testing.expectEqual(0, host.events.reclaimed_through);
    const page = (try host.watchEvents(a, 2, 1, cursor)).?;
    defer a.free(page.frame);
    try std.testing.expectEqual(cursor + 2, page.through);
    try std.testing.expect(std.mem.find(u8, page.frame, "first page") == null);
    try std.testing.expectEqual(1, std.mem.count(u8, page.frame, "last answer"));
    try std.testing.expectEqual(1, std.mem.count(u8, page.frame, "live draft"));
}

test "watch coverage, bounded admission and epoch bound acknowledgements" {
    const a = std.testing.allocator;
    var fixture_host: TestHost = .{};
    const host = try fixture_host.open(.foreground);
    defer fixture_host.deinit();
    try std.testing.expectError(error.StaleControl, host.watchOwner(1));
    const attached = try dispatchJson(host, a, "{\"v\":21,\"id\":1,\"op\":\"attach\"}", 7);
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
    const future = try dispatchJson(host, a, "{\"v\":21,\"id\":4,\"op\":\"ack\",\"epoch\":1,\"sequence\":999}", 7);
    defer a.free(future);
    try std.testing.expect(std.mem.indexOf(u8, future, "invalid_input") != null);
    const stale = try dispatchJson(host, a, "{\"v\":21,\"id\":5,\"op\":\"ack\",\"epoch\":2,\"sequence\":1}", 7);
    defer a.free(stale);
    try std.testing.expect(std.mem.indexOf(u8, stale, "stale_control") != null);
    const ack = try dispatchJson(host, a, "{\"v\":21,\"id\":6,\"op\":\"ack\",\"epoch\":1,\"sequence\":2}", 7);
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
    const ack_all = try std.fmt.allocPrint(a, "{{\"v\":21,\"id\":7,\"op\":\"ack\",\"epoch\":1,\"sequence\":{d}}}", .{resumed_page.through});
    defer a.free(ack_all);
    const ack_result = try dispatchJson(host, a, ack_all, 7);
    defer a.free(ack_result);
    try std.testing.expect(std.mem.indexOf(u8, ack_result, "\"ok\":true") != null);
    const before_state = host.watchStamp();
    host.observe(.{ .state = .calling_model }, false, true);
    try std.testing.expect(!before_state.eql(host.watchStamp()));
    const takeover = try dispatchJson(host, a, "{\"v\":21,\"id\":2,\"op\":\"attach\",\"takeover\":true}", 8);
    defer a.free(takeover);
    try std.testing.expectError(error.StaleControl, host.watchEvents(a, 9, 1, next.through));
    try std.testing.expectEqual(@as(u64, 8), try host.watchOwner(2));
}
test "current batch reconnect restores acknowledged rows through cutoff and deletes them at task end" {
    const a = std.testing.allocator;
    var fixture_host: TestHost = .{};
    const host = try fixture_host.open(.foreground);
    defer fixture_host.deinit();
    a.free(try dispatchJson(host, a, "{\"v\":21,\"id\":1,\"op\":\"attach\"}", 7));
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
    a.free(try dispatchJson(host, a, "{\"v\":21,\"id\":2,\"op\":\"attach\",\"takeover\":true}", 8));
    try std.testing.expectError(error.StaleControl, host.watchBaseline(a, 3, 1));
    const old = try dispatchJson(host, a, "{\"v\":21,\"id\":4,\"op\":\"history\"}", 7);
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
    const after = try dispatchJson(host, a, "{\"v\":21,\"id\":7,\"op\":\"history\"}", 8);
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
    var fixture_host: TestHost = .{};
    const host = try fixture_host.open(.foreground);
    defer fixture_host.deinit();
    const attached = try dispatchJson(host, a, "{\"v\":21,\"id\":1,\"op\":\"attach\"}", 7);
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
    var fixture_host: TestHost = .{};
    const host = try fixture_host.open(.foreground);
    defer fixture_host.deinit();
    const attached = try dispatchJson(host, a, "{\"v\":21,\"id\":1,\"op\":\"attach\"}", 7);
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
    const takeover = try dispatchJson(host, a, "{\"v\":21,\"id\":2,\"op\":\"attach\",\"takeover\":true}", 8);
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
        const frame = try dispatchJson(host, a, "{\"v\":21,\"id\":1,\"op\":\"hello\"}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"ok\":true") != null);
        var hello = try std.json.parseFromSlice(std.json.Value, a, frame, .{});
        defer hello.deinit();
        try std.testing.expectEqual(@as(i64, protocol.version), hello.value.object.get("protocol").?.integer);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"owner\":\"foreground\"") != null);
    }
    {
        const frame = try dispatchJson(host, a, "{\"v\":21,\"id\":2,\"op\":\"snapshot\"}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"busy\":false") != null);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"read_only\":false") != null);
    }
    {
        const frame = try dispatchJson(host, a, "{\"v\":21,\"id\":3,\"op\":\"settings\"}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"ok\":true") != null);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"effort\":null") != null);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"available\":false") != null);
        try std.testing.expect(std.mem.indexOf(u8, frame, "api_key") == null);
    }
    // Attach assigns an epoch bound to this connection.
    {
        const frame = try dispatchJson(host, a, "{\"v\":21,\"id\":4,\"op\":\"attach\",\"write\":true}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"epoch\":1") != null);
    }
    // A second controller is refused without takeover.
    {
        const frame = try dispatchJson(host, a, "{\"v\":21,\"id\":5,\"op\":\"attach\",\"write\":true}", 8);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"ok\":false") != null);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"err\":\"busy\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"name\":\"ControllerAttached\"") != null);
    }
    // Another connection cannot act with the first connection's epoch.
    {
        const frame = try dispatchJson(host, a, "{\"v\":21,\"id\":6,\"op\":\"submit\",\"epoch\":1,\"req\":10,\"kind\":\"prompt\",\"text\":\"hi\"}", 8);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "stale_control") != null);
    }
    // Queue enqueue/withdraw uses its own field name and is connection bound.
    var queued_id: u64 = 0;
    {
        const frame = try dispatchJson(host, a, "{\"v\":21,\"id\":7,\"op\":\"enqueue\",\"epoch\":1,\"kind\":\"steering\",\"text\":\"more\"}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"ok\":true") != null);
        const at = std.mem.indexOf(u8, frame, "\"queue\":").?;
        queued_id = try std.fmt.parseInt(u64, frame[at + 8 .. std.mem.indexOfScalarPos(u8, frame, at, '}').?], 10);
    }
    {
        const frame = try dispatchJson(host, a, "{\"v\":21,\"id\":8,\"op\":\"withdraw\",\"epoch\":1,\"queue_id\":9,\"text\":\"x\"}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"ok\":false") != null);
    }
    {
        const buf = try std.fmt.allocPrint(a, "{{\"v\":21,\"id\":9,\"op\":\"withdraw\",\"epoch\":1,\"queue_id\":{d}}}", .{queued_id});
        defer a.free(buf);
        const frame = try dispatchJson(host, a, buf, 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"text\":\"more\"") != null);
    }
    // Approvals for an id that is not pending are rejected by the Bridge.
    {
        const frame = try dispatchJson(host, a, "{\"v\":21,\"id\":10,\"op\":\"approve\",\"epoch\":1,\"permission_id\":3,\"allow\":true}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "permission_expired") != null);
    }
    // History base is the last represented sequence and includes current state.
    {
        const frame = try dispatchJson(host, a, "{\"v\":21,\"id\":11,\"op\":\"history\"}", 7);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"entries\":[") != null);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"base\":") != null);
    }
    // Disconnect revokes the controller but keeps the host usable.
    host.disconnected(7);
    {
        const frame = try dispatchJson(host, a, "{\"v\":21,\"id\":12,\"op\":\"attach\",\"write\":true}", 8);
        defer a.free(frame);
        try std.testing.expect(std.mem.indexOf(u8, frame, "\"epoch\":2") != null);
    }
    try host.shutdown();
    try std.testing.expect(host.isClosing());
}

test "owner and restored tool ordinals skip child launch and collection" {
    var numbers: @import("display_ordinals.zig").Ordinals = .{};
    _ = numbers.observe(.{ .tool_views = .{ .generation = 8, .phase = .begin } });
    for ([_][]const u8{ "subagent", "get_subagent_result" }, 1..) |name, id| {
        const key = p.ToolDisplayKey{ .generation = 8, .index = id };
        try std.testing.expect(numbers.observe(.{ .tool_view = .{ .key = key, .name = name, .ready = true } }) == null);
        try std.testing.expect(numbers.observe(.{ .tool_started = .{ .id = id, .name = name, .display_key = key } }) == null);
        try std.testing.expect(numbers.observe(.{ .tool_result = .{ .id = id, .name = name, .display_key = key, .result = .{ .text = "" } } }) == null);
    }
    try std.testing.expectEqual(1, numbers.observe(.{ .tool_started = .{ .id = 3, .name = "bash" } }).?);

    var fixture_host: TestHost = .{};
    const host = try fixture_host.open(.foreground);
    defer fixture_host.deinit();
    const messages = [_]p.Message{
        .{ .role = .assistant, .blocks = &.{
            .{ .tool_call = .{ .id = "launch", .name = "subagent", .arguments = "{}" } },
            .{ .tool_call = .{ .id = "collect", .name = "get_subagent_result", .arguments = "{}" } },
            .{ .tool_call = .{ .id = "visible", .name = "bash", .arguments = "{}" } },
        } },
        .{ .role = .tool, .blocks = &.{
            .{ .tool_result = .{ .call_id = "launch", .text = "started" } },
            .{ .tool_result = .{ .call_id = "collect", .text = "blocked", .is_error = true } },
            .{ .tool_result = .{ .call_id = "visible", .text = "ok" } },
        } },
    };
    const before = host.history.items.items.len;
    host.seedHistory(&messages, &.{}, &.{});
    const events = host.history.items.items[before..];
    try std.testing.expectEqual(3, events.len);
    var failure = try protocol.decodeEvent(std.testing.allocator, events[1].json);
    defer failure.deinit();
    try std.testing.expect(failure.event.tool_result.result.is_error and failure.tool_ordinal == null);
    var visible = try protocol.decodeEvent(std.testing.allocator, events[2].json);
    defer visible.deinit();
    try std.testing.expectEqualStrings("bash", visible.event.tool_result.name);
    try std.testing.expectEqual(1, visible.tool_ordinal.?);
}
