test "background ready metadata refreshes one owned row" {
    const a = std.testing.allocator;
    const status = @import("../core/background_status.zig");
    var views: Views = .{};
    defer views.deinit(a);
    views.begin(a, 7);
    var event: r.ToolView = .{ .key = key(7, 1), .name = "bash", .fields = .{ .command = .{ .text = "old" } }, .ready = true };
    try views.upsert(a, event);
    event.display = .{ .action = .start, .command = status.Command.from("sleep 1") };
    try views.upsert(a, event);
    try std.testing.expectEqual(@as(usize, 1), views.entries.items.len);
    const caption = (try views.cloneReadyCaption(a, event.key)).?;
    defer caption.deinit(a);
    try std.testing.expectEqualStrings("▶ sleep 1", caption.label);
    try std.testing.expect(caption.display.?.action == .start);
    const line = try presentation.commandText(a, caption, presentation.statusGlyph(.success));
    defer a.free(line);
    try std.testing.expectEqualStrings("✓ bash ▶ sleep 1", line);
    event.display = null;
    event.fields.command = .{ .text = "unguarded preview" };
    try views.upsert(a, event);
    try std.testing.expectEqualStrings("▶ sleep 1", views.get(event.key).?.caption.label);
    const done = try presentation.completed(a, caption, null);
    defer done.deinit(a);
    try std.testing.expect(done.display.?.action == .start);
    const call = @import("../presentation.zig").tools.Call{ .kind = .bash, .detail = "unguarded", .display = caption.display };
    const fallback = try presentation.fromCall(a, call);
    defer fallback.deinit(a);
    try std.testing.expectEqualStrings("▶ sleep 1", fallback.label);
    try std.testing.expect(fallback.display.?.action == .start);
    const completion = @import("../presentation.zig").tools.Completion.fromExecution(.{ .text = "ok", .duration_ms = 22, .display = caption.display });
    try std.testing.expect(completion.duration_ms == null);
}
test "task tool numbering survives reordered ready rows, eviction and discarded attempts" {
    const a = std.testing.allocator;
    var views: Views = .{};
    defer views.deinit(a);
    views.begin(a, 20);
    for (0..limit) |i| try views.upsert(a, view(20, i, "same", false));
    try views.upsert(a, view(20, limit, "final only", true));
    try views.upsert(a, view(20, limit - 1, "evicted then ready", true));
    try views.upsert(a, view(20, 0, "first preview, last ready", true));
    views.commit(a, 20);
    for (views.entries.items, [_]u64{ limit + 1, limit, 1 }) |entry, expected|
        try std.testing.expectEqual(expected, entry.tool_number);
    views.discard(a, 20);
    views.begin(a, 21);
    try views.upsert(a, view(20, 0, "stale", false));
    try views.upsert(a, view(21, 0, "retry", false));
    try std.testing.expectEqual(@as(u64, limit + 2), views.get(key(21, 0)).?.tool_number);
    views.clear(a);
    views.begin(a, 22);
    try views.upsert(a, view(22, 0, "new task", true));
    try std.testing.expectEqual(@as(u64, 1), views.get(key(22, 0)).?.tool_number);
}
test "tool views same key updates in place and same names remain distinct" {
    const a = std.testing.allocator;
    var views: Views = .{};
    defer views.deinit(a);
    views.begin(a, 7);
    var label = [_]u8{ 'o', 'n', 'e' };
    try views.upsert(a, view(7, 12, &label, false));
    label[0] = 'X';
    try std.testing.expectEqualStrings("one", views.get(key(7, 12)).?.caption.label);
    const first = views.get(key(7, 12)).?;
    try views.upsert(a, view(7, 12, "new", false));
    try std.testing.expect(first == views.get(key(7, 12)).?);
    try std.testing.expectEqualStrings("new", first.caption.label);
    try views.upsert(a, view(7, 2, "other", false));
    try std.testing.expectEqual(@as(usize, 2), views.entries.items.len);
    try std.testing.expectEqualStrings("new", views.get(key(7, 12)).?.caption.label);
    try std.testing.expectEqualStrings("other", views.get(key(7, 2)).?.caption.label);
}
test "tool views require explicit begin and ignore stale generations and discard" {
    const a = std.testing.allocator;
    var views: Views = .{};
    defer views.deinit(a);
    try views.upsert(a, view(1, 0, "ignored", true));
    try std.testing.expectEqual(@as(usize, 0), views.entries.items.len);
    views.begin(a, 1);
    try views.upsert(a, view(1, 0, "old", true));
    const capacity = views.entries.capacity;
    views.begin(a, 2);
    try std.testing.expectEqual(capacity, views.entries.capacity);
    try views.upsert(a, view(2, 0, "new", false));
    views.discard(a, 1);
    views.commit(a, 1);
    try views.upsert(a, view(1, 0, "late", true));
    try std.testing.expect(views.get(key(1, 0)) == null);
    try std.testing.expectEqualStrings("new", views.get(key(2, 0)).?.caption.label);
    views.discard(a, 2);
    try std.testing.expect(views.generation == null);
    try views.upsert(a, view(2, 0, "late after discard", true));
    try std.testing.expectEqual(@as(usize, 0), views.entries.items.len);
}
test "tool views ready resists provisional rollback commit sorts and prunes" {
    const a = std.testing.allocator;
    var views: Views = .{};
    defer views.deinit(a);
    views.begin(a, 1);
    try views.upsert(a, view(1, 9, "nine", false));
    try views.upsert(a, view(1, 0, "zero", false));
    try views.upsert(a, view(1, 5, "prune", false));
    try std.testing.expect((try views.cloneReadyCaption(a, key(1, 9))) == null);
    try views.upsert(a, view(1, 0, "first ready", true));
    try views.upsert(a, view(1, 9, "second ready", true));
    try views.upsert(a, view(1, 0, "late provisional", false));
    try views.upsert(a, view(1, 0, "ready update", true));
    try std.testing.expectEqual(@as(usize, 2), views.ready_count);
    views.commit(a, 1);
    try std.testing.expectEqual(@as(usize, 2), views.entries.items.len);
    try std.testing.expect(views.entries.items[0].key.eql(key(1, 0)));
    try std.testing.expect(views.entries.items[1].key.eql(key(1, 9)));
    try std.testing.expectEqualStrings("ready update", views.entries.items[0].caption.label);
    try std.testing.expect(views.get(key(1, 5)) == null);
    views.commit(a, 1);
    try std.testing.expectEqual(@as(usize, 2), views.entries.items.len);
}
test "stream preview name withdrawal removes just its open command until canonical ready" {
    const t = std.testing;
    const a = t.allocator;
    const Controller = @import("../core/tool_stream.zig").Controller;
    const c = try a.create(Controller);
    defer a.destroy(c);
    c.* = .{ .allocator = a, .generation = 7, .schemas = &.{.{ .name = "bash", .description = "", .parameters_json = "{}" }} };
    defer c.deinit();
    var views: Views = .{};
    defer views.deinit(a);
    views.begin(a, 7);
    try views.upsert(a, view(7, 2, "keep", true));
    const first = c.observe(.{ .index = 1, .name = "bash", .arguments = "{\"command\":\"part" }).?;
    try views.upsert(a, first);
    const number = views.get(first.key).?.tool_number;
    try t.expectEqualStrings("part", views.get(first.key).?.caption.label);
    const withdrawn = c.observe(.{ .index = 1, .name = "bash_other", .arguments = "" }).?;
    try views.upsertOwned(a, .{ .key = key(6, 1), .name = "" }, 99);
    try t.expectEqualStrings("part", views.get(first.key).?.caption.label);
    try t.expectEqual(number, views.last_number);
    try views.upsertOwned(a, withdrawn, number);
    try views.upsert(a, withdrawn); // Never allocate a fake row for a missing key.
    try t.expect(views.get(first.key) == null);
    try t.expectEqual(@as(usize, 1), views.entries.items.len);
    try t.expectEqualStrings("keep", views.get(key(7, 2)).?.caption.label);
    try views.upsert(a, .{ .key = first.key, .name = "bash_other", .ready = true });
    try views.upsert(a, withdrawn); // A late withdrawal cannot remove a ready row.
    try t.expectEqual(number, views.get(first.key).?.tool_number);
    try t.expectEqualStrings("bash_other", views.get(first.key).?.caption.name.?);
}
test "stream preview invalid arguments revoke a previously displayed write diff" {
    const t = std.testing;
    const a = t.allocator;
    const Controller = @import("../core/tool_stream.zig").Controller;
    const c = try a.create(Controller);
    defer a.destroy(c);
    c.* = .{ .allocator = a, .generation = 7, .schemas = &.{.{ .name = "write_file", .description = "", .parameters_json = "{}" }} };
    defer c.deinit();
    var views: Views = .{};
    defer views.deinit(a);
    views.begin(a, 7);
    const first = c.observe(.{ .index = 1, .name = "write_file", .arguments = "{\"path\":\"x\",\"content\":\"y\"," }).?;
    try views.upsert(a, first);
    try t.expectEqualStrings("x", c.takeBaselineRequest(1).?.path);
    try views.upsert(a, c.resolveBaseline(1, try write_preview.Baseline.fromBytes(a, "")).?);
    try t.expectEqualDeep(write_preview.Progress{ .added = 1, .deleted = 0 }, views.get(first.key).?.write_progress.?);
    try views.upsert(a, c.observe(.{ .index = 1, .name = "write_file", .arguments = "\"content\":\"z\"}" }).?);
    const entry = views.get(first.key).?;
    try t.expectEqualStrings("", entry.caption.label);
    const display = try presentation.provisionalWrite(a, entry.caption, entry.write_progress.?);
    defer display.deinit(a);
    try t.expectEqualStrings(" +? -? preview", display.label);
    try t.expect(display.write_marks == null);
}
test "tool views preserve known write progress across late unknown updates" {
    const a = std.testing.allocator;
    var views: Views = .{};
    defer views.deinit(a);
    views.begin(a, 5);
    var known = view(5, 1, "file", false);
    known.name = "write_file";
    known.write_progress = .{ .added = 4, .deleted = 2 };
    try views.upsert(a, known);
    var unknown = known;
    unknown.write_progress = .{};
    try views.upsert(a, unknown);
    try std.testing.expectEqualDeep(@import("../core/write_preview.zig").Progress{ .added = 4, .deleted = 2 }, views.get(key(5, 1)).?.write_progress.?);
    unknown.ready = true;
    try views.upsert(a, unknown);
    try std.testing.expect(views.get(key(5, 1)).?.ready);
    try std.testing.expectEqualDeep(@import("../core/write_preview.zig").Progress{ .added = 4, .deleted = 2 }, views.get(key(5, 1)).?.write_progress.?);
}
test "tool views cloned caption owns label and preserves renderer metadata" {
    const a = std.testing.allocator;
    var views: Views = .{};
    defer views.deinit(a);
    views.begin(a, 3);
    try views.upsert(a, view(3, 0, "source", true));
    const marks: presentation.WriteMarks = .{
        .added = .{ .start = 0, .end = 1 },
        .removed = .{ .start = 2, .end = 3 },
    };
    views.entries.items[0].caption.write_marks = marks;
    views.entries.items[0].caption.failure_reason = "static reason";
    const original = views.get(key(3, 0)).?.caption;
    const clone = (try views.cloneReadyCaption(a, key(3, 0))).?;
    defer clone.deinit(a);
    try std.testing.expect(original.label.ptr != clone.label.ptr);
    try std.testing.expectEqual(original.kind, clone.kind);
    try std.testing.expectEqualDeep(original.write_marks, clone.write_marks);
    try std.testing.expectEqualStrings("static reason", clone.failure_reason.?);
    try views.upsert(a, view(3, 0, "replacement", true));
    views.remove(a, key(3, 0));
    try std.testing.expectEqualStrings("source", clone.label);
    try std.testing.expect((try views.cloneReadyCaption(a, key(3, 0))) == null);
    try std.testing.expectEqual(@as(usize, 0), views.ready_count);
}
test "tool views cap ignores only new entries and remove keeps bounded ready order" {
    const a = std.testing.allocator;
    var views: Views = .{};
    defer views.deinit(a);
    views.begin(a, 4);
    for (0..limit) |i| try views.upsert(a, view(4, i, "row", true));
    try views.upsert(a, view(4, limit, "ignored", true));
    try std.testing.expectEqual(@as(usize, limit), views.entries.items.len);
    try std.testing.expectEqual(@as(usize, limit), views.ready_count);
    try views.upsert(a, view(4, 0, "updated at cap", true));
    try std.testing.expectEqualStrings("updated at cap", views.get(key(4, 0)).?.caption.label);
    for (0..128) |_| {
        views.remove(a, key(4, 0));
        views.remove(a, key(999, 1));
        try views.upsert(a, view(4, 0, "reinserted", true));
        try std.testing.expectEqual(@as(usize, limit), views.ready_count);
        try std.testing.expectEqual(@as(usize, limit - 1), views.get(key(4, 0)).?.order);
    }
    views.commit(a, 4);
    for (views.entries.items, 0..) |entry, i| try std.testing.expectEqual(i, entry.order);
    views.remove(a, key(4, 0));
    views.remove(a, key(4, 0));
    try std.testing.expectEqual(@as(usize, limit - 1), views.ready_count);
    views.clear(a);
    try std.testing.expect(views.entries.capacity >= limit);
    try std.testing.expect(views.generation == null);
    try std.testing.expectEqual(@as(usize, 0), views.ready_count);
    views.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), views.entries.capacity);
}
test "canonical ready row replaces provisional metadata at the display cap" {
    const a = std.testing.allocator;
    var views: Views = .{};
    defer views.deinit(a);
    views.begin(a, 5);
    for (0..limit) |i| try views.upsert(a, view(5, i, "provisional", false));
    try views.upsert(a, view(5, limit, "authoritative", true));
    try std.testing.expectEqual(@as(usize, limit), views.entries.items.len);
    try std.testing.expect(views.get(key(5, limit)).?.ready);
    try std.testing.expectEqual(@as(usize, 1), views.ready_count);
    views.commit(a, 5);
    try std.testing.expectEqual(@as(usize, 1), views.entries.items.len);
    try std.testing.expectEqualStrings("authoritative", views.entries.items[0].caption.label);
}
test "tool views upsert and clone allocation failures preserve ownership and state" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationScenario, .{});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, growthScenario, .{});
}
