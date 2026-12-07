test "saved session titles fit cells and empty titles fall back to short ids" {
    try text.initLocale();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Title = @import("../core/session_metadata.zig").Title;
    var items = [_]session.SavedSession{
        .{ .id = "0123456789abcdef0123456789abcdef".*, .modified_ms = 1234, .title = Title.fromText("中文长标题和更多内容") },
        .{ .id = "abcdef0123456789abcdef0123456789".*, .modified_ms = 0 },
    };
    var picker = Picker{ .sessions = &items, .epoch = 1, .session_id = null, .launcher = null };
    const shown = try rows(a, &picker, 80, 5, "/local/project");
    try std.testing.expect(std.mem.indexOf(u8, shown.lines[0], "  project  ") != null);
    try std.testing.expect(shown.can_confirm);
    try std.testing.expect(std.mem.indexOf(u8, shown.lines[0], "中文长标题和更多内容") != null);
    var stamp: [17]u8 = undefined;
    try std.testing.expect(std.mem.endsWith(u8, shown.lines[0], savedTime(&stamp, items[0].modified_ms)));
    try std.testing.expect(std.mem.indexOf(u8, shown.lines[1], "abcdef01") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown.lines[1], &items[1].id) == null);
    const narrow = try rows(a, &picker, 6, 5, null);
    try std.testing.expectEqualStrings("> 中文", narrow.lines[0]);
    try std.testing.expect(narrow.can_confirm);
    try std.testing.expect(!(try rows(a, &picker, 3, 5, "/local/project")).can_confirm);
    try std.testing.expect(!(try rows(a, &picker, 2, 5, null)).can_confirm);
    try std.testing.expect(!(try rows(a, &picker, 80, 0, null)).can_confirm);
    picker.selected = 1;
    try std.testing.expect((try rows(a, &picker, 3, 5, null)).can_confirm);
}
test "daemon session row shows its project as a single safe line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const items = try std.testing.allocator.alloc(session.SavedSession, 1);
    items[0] = .{ .id = "0123456789abcdef0123456789abcdef".*, .modified_ms = 0 };
    var picker = Picker{ .sessions = items, .epoch = 1, .session_id = null, .launcher = null };
    defer picker.deinit(std.testing.allocator);
    items[0].project = try std.testing.allocator.dupe(u8, "/work/one\ntwo");
    const shown = try rows(arena.allocator(), &picker, 80, 1, "/other/project");
    var stamp: [17]u8 = undefined;
    const expected = try std.fmt.allocPrint(arena.allocator(), "> 01234567  one two  {s}", .{savedTime(&stamp, 0)});
    try std.testing.expectEqualStrings(expected, shown.lines[0]);
    items[0].title = metadata.Title.fromText("a title too long for the window");
    const narrow = try rows(arena.allocator(), &picker, 20, 1, null);
    try std.testing.expectEqualStrings("> a title t  one two", narrow.lines[0]);
}
test "saved time formats local minutes and rejects out of range" {
    var first: [17]u8 = undefined;
    var second: [17]u8 = undefined;
    const pre_epoch = savedTime(&first, -1000);
    try std.testing.expectEqual(@as(usize, 16), pre_epoch.len);
    try std.testing.expectEqualStrings(pre_epoch, savedTime(&second, -1));
    try std.testing.expectEqualStrings("time unavailable", savedTime(&first, -62135596800001));
    try std.testing.expectEqualStrings("time unavailable", savedTime(&first, 253402300800000));
}
