test "stream links require complete ids and raw arguments" {
    const t = std.testing;
    const c = try t.allocator.create(Controller);
    defer t.allocator.destroy(c);
    c.* = .{ .allocator = t.allocator, .generation = 7, .schemas = &.{.{ .name = "read_file", .description = "", .parameters_json = "{}" }} };
    defer c.deinit();
    try t.expect(c.observe(.{ .index = 19, .name = "read_", .arguments = "{\"path\":", .call_id = "one" }) == null);
    const v = c.observe(.{ .index = 19, .name = "read_file", .arguments = "\"a\"}", .call_id = "one" }).?;
    try t.expectEqualStrings("a", v.fields.path.?.text);
    const links = c.links();
    try t.expectEqual(@as(usize, 19), links.lookup("one", "{\"path\":\"a\"}").?.key.index);
    try t.expect(links.lookup("one", "{\"path\":\"b\"}") == null);
    try t.expect(links.lookup("missing", "{\"path\":\"a\"}") == null);
}
test "stream display prefix follows exact names and never requests a partial baseline" {
    const t = std.testing;
    const c = try t.allocator.create(Controller);
    defer t.allocator.destroy(c);
    c.* = .{ .allocator = t.allocator, .generation = 3, .schemas = &.{.{ .name = "write_file", .description = "", .parameters_json = "{}" }} };
    defer c.deinit();
    // A hint without a matching declared name must not open a baseline or
    // manufacture a write_file view, even when the path itself is complete.
    try t.expect(c.observe(.{ .index = 0, .name = "write_", .write_file = true, .arguments = "{\"path\":\"secret\"}" }) == null);
    try t.expect(c.takeBaselineRequest(0) == null);
    const header = c.observe(.{ .index = 1, .name = "write_file", .arguments = "" }).?;
    try t.expectEqualStrings("write_file", header.name);
    try t.expect(!header.ready and header.fields.path == null);
    const partial = c.observe(.{ .index = 1, .name = "write_file", .arguments = "{\"path\":\"dir/" }).?;
    try t.expectEqualStrings("dir/", partial.fields.path.?.text);
    try t.expect(!partial.ready and c.takeBaselineRequest(1) == null);
    const full = c.observe(.{ .index = 1, .name = "write_file", .arguments = "file\",\"content\":\"private" }).?;
    try t.expectEqualStrings("dir/file", full.fields.path.?.text);
    try t.expectEqualStrings("dir/file", c.takeBaselineRequest(1).?.path);
    try t.expect(c.takeBaselineRequest(1) == null);
    const revoked = c.observe(.{ .index = 1, .name = "write_file", .arguments = "\",\"path\":\"other\"}" }).?;
    try t.expect(revoked.fields.path == null);
}
test "stream write progress decodes content and binds canonical digest" {
    const t = std.testing;
    const c = try t.allocator.create(Controller);
    defer t.allocator.destroy(c);
    c.* = .{ .allocator = t.allocator, .generation = 3, .schemas = &.{.{ .name = "write_file", .description = "", .parameters_json = "{}" }} };
    defer c.deinit();
    const first = c.observe(.{ .index = 2, .name = "write_file", .arguments = "{\"path\":\"x\",\"content\":\"a\\n", .call_id = "w" }).?;
    try t.expect(first.write_progress != null);
    const request = c.takeBaselineRequest(2).?;
    try t.expectEqualStrings("x", request.path);
    _ = c.resolveBaseline(2, try write_preview.Baseline.fromBytes(t.allocator, "old\n"));
    const final = c.observe(.{ .index = 2, .name = "write_file", .arguments = "b\"}", .call_id = "w" }).?;
    try t.expectEqualDeep(write_preview.Progress{ .added = 2, .deleted = 1 }, final.write_progress.?);
    const links = c.links();
    try t.expect(links.lookup("w", "{\"path\":\"x\",\"content\":\"a\\nb\"}") != null);
}
test "stream write invalid duplicate and late identity stay unknown" {
    const t = std.testing;
    const c = try t.allocator.create(Controller);
    defer t.allocator.destroy(c);
    c.* = .{ .allocator = t.allocator, .generation = 4, .schemas = &.{.{ .name = "write_file", .description = "", .parameters_json = "{}" }} };
    defer c.deinit();
    _ = c.observe(.{ .index = 1, .name = "", .arguments = "{\"content\":\"lost\"", .call_id = "late" });
    const late = c.observe(.{ .index = 1, .name = "write_file", .arguments = ",\"path\":\"x\"}", .call_id = "late" }).?;
    try t.expect(late.write_progress == null);
    try t.expect(c.takeBaselineRequest(1) == null); // A late tracker cannot use a baseline.

    _ = c.observe(.{ .index = 2, .name = "write_file", .arguments = "{\"path\":\"x\",\"content\":\"a\",", .call_id = "dup" });
    _ = c.resolveBaseline(2, try write_preview.Baseline.fromBytes(t.allocator, ""));
    const duplicate = c.observe(.{ .index = 2, .name = "write_file", .arguments = "\"content\":\"b\"}", .call_id = "dup" }).?;
    try t.expect(duplicate.write_progress == null);
    const links = c.links();
    try t.expect(links.lookup("late", "{\"content\":\"lost\",\"path\":\"x\"}").?.write_progress.?.added == null);
    try t.expect(links.lookup("dup", "{\"path\":\"x\",\"content\":\"a\",\"content\":\"b\"}").?.write_progress.?.added == null);
}
test "stream write identity revokes when accumulated name changes" {
    const t = std.testing;
    const c = try t.allocator.create(Controller);
    defer t.allocator.destroy(c);
    c.* = .{ .allocator = t.allocator, .generation = 9, .schemas = &.{.{ .name = "write_file", .description = "", .parameters_json = "{}" }} };
    defer c.deinit();
    const first = c.observe(.{ .index = 3, .name = "write_file", .arguments = "{\"path\":\"x\",\"content\":\"a", .call_id = "id", .write_file = true }).?;
    try t.expect(first.write_progress != null);
    const withdrawn = c.observe(.{ .index = 3, .name = "write_file_other", .arguments = "\"}", .call_id = "id" }).?;
    try t.expectEqualDeep(View{ .key = first.key, .name = "" }, withdrawn);
    try t.expect(c.takeBaselineRequest(3) == null);
    try t.expect(c.observe(.{ .index = 3, .name = "write_file_other", .arguments = "" }) == null);
    const links = c.links();
    try t.expect(links.lookup("id", "{\"path\":\"x\",\"content\":\"a\"}").?.write_progress == null);
}
test "stream preview baseline admission skips tracker exhaustion" {
    const a = std.testing.allocator;
    const c = try a.create(Controller);
    defer a.destroy(c);
    c.* = .{ .allocator = a, .generation = 1, .schemas = &.{.{ .name = "write_file", .description = "", .parameters_json = "{}" }} };
    defer c.deinit();
    var requests: usize = 0;
    for (0..tracker_limit + 1) |i| {
        _ = c.observe(.{ .index = i, .name = "write_file", .arguments = "{\"path\":\"x\"}" });
        const request = c.takeBaselineRequest(i);
        try std.testing.expectEqual(i < tracker_limit, request != null);
        if (request != null) requests += 1;
    }
    try std.testing.expectEqual(tracker_limit, requests);
}
test "stream final-only keys cannot collide with anonymous preview indices" {
    const t = std.testing;
    const c = try t.allocator.create(Controller);
    defer t.allocator.destroy(c);
    c.* = .{ .allocator = t.allocator, .generation = 3, .schemas = &.{} };
    defer c.deinit();
    _ = c.observe(.{ .index = 0, .arguments = "{}" });
    const links = c.links();
    try t.expect(links.lookup("final", "{}") == null);
    try t.expectEqual(@as(usize, 1), links.fresh(&.{}).index);
}
test "stream controller caps previews and generations isolate reused indices" {
    const t = std.testing;
    const c = try t.allocator.create(Controller);
    defer t.allocator.destroy(c);
    c.* = .{ .allocator = t.allocator, .generation = 8, .schemas = &.{.{ .name = "bash", .description = "", .parameters_json = "{}" }} };
    defer c.deinit();
    for (0..limit) |index| try t.expect(c.observe(.{ .index = index, .name = "bash", .arguments = "{}" }) != null);
    try t.expect(c.observe(.{ .index = limit, .name = "bash", .arguments = "{}" }) == null);
}
