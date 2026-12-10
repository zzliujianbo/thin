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
    const shown = try rows(a, &picker, 80, 5, "/local/project", 0);
    try std.testing.expect(std.mem.indexOf(u8, shown.lines[0], "  project  ") != null);
    try std.testing.expect(shown.can_confirm);
    try std.testing.expect(std.mem.indexOf(u8, shown.lines[0], "中文长标题和更多内容") != null);
    var stamp: [17]u8 = undefined;
    try std.testing.expect(std.mem.endsWith(u8, shown.lines[0], savedTime(&stamp, items[0].modified_ms)));
    try std.testing.expect(std.mem.indexOf(u8, shown.lines[1], "abcdef01") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown.lines[1], &items[1].id) == null);
    const narrow = try rows(a, &picker, 6, 5, null, 0);
    try std.testing.expectEqualStrings("> 中文", narrow.lines[0]);
    try std.testing.expect(narrow.can_confirm);
    try std.testing.expect(!(try rows(a, &picker, 3, 5, "/local/project", 0)).can_confirm);
    try std.testing.expect(!(try rows(a, &picker, 2, 5, null, 0)).can_confirm);
    try std.testing.expect(!(try rows(a, &picker, 80, 0, null, 0)).can_confirm);
    picker.selected = 1;
    try std.testing.expect((try rows(a, &picker, 3, 5, null, 0)).can_confirm);
}
test "daemon session row shows its project as a single safe line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const items = try std.testing.allocator.alloc(session.SavedSession, 1);
    items[0] = .{ .id = "0123456789abcdef0123456789abcdef".*, .modified_ms = 0 };
    var picker = Picker{ .sessions = items, .epoch = 1, .session_id = null, .launcher = null };
    defer picker.deinit(std.testing.allocator);
    items[0].project = try std.testing.allocator.dupe(u8, "/work/one\ntwo");
    const shown = try rows(arena.allocator(), &picker, 80, 1, "/other/project", 0);
    var stamp: [17]u8 = undefined;
    const expected = try std.fmt.allocPrint(arena.allocator(), "> 01234567  one two  {s}", .{savedTime(&stamp, 0)});
    try std.testing.expectEqualStrings(expected, shown.lines[0]);
    items[0].title = metadata.Title.fromText("a title too long for the window");
    const narrow = try rows(arena.allocator(), &picker, 20, 1, null, 0);
    try std.testing.expectEqualStrings("> a title t  one two", narrow.lines[0]);
}
test "saved snapshot marks animate only visible running rows without changing selection" {
    try text.initLocale();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const states = [_]@FieldType(session.SavedSession, "activity"){ .none, .running, .attached, .running_attached, .unknown };
    var items: [states.len]session.SavedSession = undefined;
    for (&items, states) |*item, state| item.* = .{ .id = "0123456789abcdef0123456789abcdef".*, .modified_ms = 0, .title = metadata.Title.fromText("Title"), .activity = state };
    var picker = Picker{ .sessions = &items, .selected = 3, .epoch = 1, .session_id = null, .launcher = null };
    const first = try rows(a, &picker, 80, 5, "/work/project", 0);
    const next = try rows(a, &picker, 80, 5, "/work/project", activity.spinner_interval_ms);
    var stamp: [17]u8 = undefined;
    for ([_][]const u8{ "", "  ⠋ Running", "  Attached", "  ⠋ Running · Attached", "  Unknown" }, 0..) |mark, i| {
        const prefix = if (i == picker.selected) "> " else "  ";
        const expected = try std.fmt.allocPrint(a, "{s}Title{s}  project  {s}", .{ prefix, mark, savedTime(&stamp, 0) });
        try std.testing.expectEqualStrings(expected, first.lines[i]);
        if (i == 1 or i == 3) {
            try std.testing.expect(std.mem.indexOf(u8, next.lines[i], "⠙ Running") != null);
        } else try std.testing.expectEqualStrings(first.lines[i], next.lines[i]);
    }
    try std.testing.expect(first.spinner_visible and next.spinner_visible);
    try std.testing.expect(first.can_confirm and next.can_confirm);
    try std.testing.expectEqual(@as(?usize, 3), next.selected_line);
    try std.testing.expectEqual(first.selected_line, next.selected_line);
    try std.testing.expectEqual(@as(u64, 1), picker.generation);
    picker.move(true);
    const quiet_window = try rows(a, &picker, 80, 1, null, 0);
    try std.testing.expect(!quiet_window.spinner_visible);
    try std.testing.expect(std.mem.startsWith(u8, quiet_window.lines[0], "> Title  Unknown"));
}

test "narrow saved rows keep visible title ahead of whole activity marks" {
    try text.initLocale();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var items = [_]session.SavedSession{.{ .id = "0123456789abcdef0123456789abcdef".*, .modified_ms = 0, .title = metadata.Title.fromText("中文长标题"), .activity = .running_attached }};
    const picker = Picker{ .sessions = &items, .epoch = 1, .session_id = null, .launcher = null };
    for ([_][]const u8{ "> 中文长标题  ⠋ Attached", "> 中文长标题  ⠋ A", "> 中  ⠋ A" }) |expected| {
        const marked = try rows(a, &picker, text.width(expected), 1, "/work/project", 0);
        try std.testing.expectEqualStrings(expected, marked.lines[0]);
        try std.testing.expect(marked.can_confirm and marked.spinner_visible);
    }
    const title_only = try rows(a, &picker, 4, 1, "/work/project", 0);
    try std.testing.expectEqualStrings("> 中", title_only.lines[0]);
    try std.testing.expect(title_only.can_confirm and !title_only.spinner_visible);
    const hidden = try rows(a, &picker, 3, 1, "/work/project", 0);
    try std.testing.expect(!hidden.can_confirm and !hidden.spinner_visible);
}

test "saved title clipping and activity marks use the final safe glyphs" {
    try text.initLocale();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var items = [_]session.SavedSession{.{ .id = "0123456789abcdef0123456789abcdef".*, .modified_ms = 0, .activity = .running, .title = metadata.Title.fromText("A\u{200e}\u{200e}") }};
    const picker = Picker{ .sessions = &items, .epoch = 1, .session_id = null, .launcher = null };
    const expected = "> A�  ⠋ Running";
    const marked = try rows(a, &picker, text.width(expected), 1, null, 0);
    try std.testing.expectEqualStrings(expected, marked.lines[0]);
    try std.testing.expect(marked.can_confirm and marked.spinner_visible);
    for ([_][]const u8{ "\u{200e}", "\u{2800}", "\u{0301}" }) |blank| {
        items[0].title = metadata.Title.fromText(blank);
        const fallback = try rows(a, &picker, 80, 1, null, 0);
        try std.testing.expect(std.mem.startsWith(u8, fallback.lines[0], "> 01234567  ⠋ Running"));
        try std.testing.expect(fallback.can_confirm);
    }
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
