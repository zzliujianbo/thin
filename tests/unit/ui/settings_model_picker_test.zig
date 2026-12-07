test "direct choices intersect exact providers preserve raw IDs and never invent current" {
    try std.testing.expectEqual(@as(usize, 2), count(.off, &profiles, &logged, ""));
    try std.testing.expectEqual(@as(usize, 1), count(.off, &profiles, null, ""));
    try std.testing.expect(choice(.off, &profiles, null, "", 0).? == .off);
    try std.testing.expect(choice(.off, &profiles, null, "", 1) == null);
    try std.testing.expectEqualStrings("login/Family/Judge", choice(.off, &profiles, &logged, "", 1).?.model);
    try std.testing.expectEqual(@as(usize, 1), indexOf(.off, &profiles, &logged, "", "login/Family/Judge"));
    try std.testing.expectEqual(@as(usize, 0), indexOf(.off, &profiles, &logged, "", "login/ghost"));
    try std.testing.expectEqual(@as(usize, 0), indexOf(.off, &profiles, &logged, "", "login/family/judge"));
    const before = fingerprint(&profiles, &logged).?;
    var changed = profiles;
    changed[0].protocol = .responses;
    try std.testing.expect(!std.mem.eql(u8, &before, &fingerprint(&changed, &logged).?));
    changed = profiles;
    changed[0].name = "login/another";
    try std.testing.expect(!std.mem.eql(u8, &before, &fingerprint(&changed, &logged).?));
    try std.testing.expect(!std.mem.eql(u8, &before, &fingerprint(&profiles, null).?));
}
test "direct settings windows keep selection visible and reject paste or clipping" {
    const a = std.testing.allocator;
    const expected = fingerprint(&profiles, &logged).?;
    for (0..count(.off, &profiles, &logged, "")) |selected| for (0..7) |height| for (0..65) |columns| {
        const rendered = try rows(a, .{ .selected = selected }, .off, &profiles, &logged, "", columns, height);
        defer freeRows(a, rendered);
        const label = if (selected == 0) "Off" else profiles[0].name;
        try std.testing.expect(rendered.lines.len <= height);
        try std.testing.expectEqual(height != 0 and columns >= 2 + label.len, rendered.can_confirm);
        try std.testing.expectEqual(if (rendered.can_confirm) @as(?Fingerprint, expected) else null, rendered.picker_fingerprint);
        if (rendered.selected_line) |index| {
            try std.testing.expect(index < rendered.lines.len);
            if (rendered.can_confirm) try std.testing.expect(std.mem.find(u8, rendered.lines[index], label) != null);
        } else try std.testing.expect(height == 0);
        for (rendered.lines) |line| try std.testing.expect(text.width(line) <= columns);
    };
    const pasted = try rows(a, .{ .pasted = true }, .off, &profiles, &logged, "", 80, 1);
    defer freeRows(a, pasted);
    try std.testing.expect(!pasted.can_confirm and pasted.picker_fingerprint == null);
}
test "settings rows release every partial allocation" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationCase, .{});
}
test "settings search AND tokens fold ASCII preserve slash IDs and filter Off" {
    const providers = [_]Provider{ .{ .name = "login" }, .{ .name = "second" } };
    try std.testing.expectEqual(@as(usize, 2), count(.off, &profiles, &providers, " JUDGE\tFAMILY/ "));
    try std.testing.expectEqual(@as(usize, 1), count(.off, &profiles, &providers, "SECOND /JUDGE"));
    try std.testing.expectEqualStrings("second/family/judge", choice(.off, &profiles, &providers, "SECOND /JUDGE", 0).?.model);
    try std.testing.expectEqual(@as(usize, 0), indexOf(.off, &profiles, &providers, "SECOND", "second/family/judge"));
    try std.testing.expectEqual(@as(usize, 0), count(.off, &profiles, &logged, "SECOND"));
    try std.testing.expectEqual(@as(usize, 1), count(.off, &profiles, null, "oFf"));
    try std.testing.expect(choice(.off, &profiles, null, "oFf", 0).? == .off);
    try std.testing.expect(choice(.off, &profiles, &logged, "missing", 0) == null);
    try std.testing.expect(choice(.current_task, &profiles, null, "CURRENT task", 0).? == .off);
    try std.testing.expect(choice(.current_task, &profiles, null, "Off", 0) == null);
    const chinese = [_]cfg.Model{.{ .name = "login/中文/Judge", .context_tokens = 16384 }};
    try std.testing.expectEqual(@as(usize, 1), count(.off, &chinese, &logged, "中文 judge"));
    try std.testing.expectEqual(@as(usize, 0), count(.off, &chinese, &logged, "中文 JUDGES"));
    for (0..5) |height| for (0..30) |columns| {
        const rendered = try rows(std.testing.allocator, .{ .selected = std.math.maxInt(usize) }, .off, &profiles, &logged, "missing", columns, height);
        defer freeRows(std.testing.allocator, rendered);
        try std.testing.expect(!rendered.can_confirm and rendered.selected_line == null);
        try std.testing.expect(rendered.lines.len <= height);
        if (height != 0 and columns >= 18) try std.testing.expectEqualStrings("No matching models", rendered.lines[0]);
    };
    var menu: Menu = .{};
    menu.move(true, 0);
    menu.move(false, 0);
    try std.testing.expectEqual(@as(usize, 0), menu.selected);
}
test "settings and proxy windows select the same ordered catalog names after filtering" {
    const proxy = @import("proxy_picker.zig");
    const a = std.testing.allocator;
    const names = [_][]const u8{ "login/Fam/One", "Login/Fam/One", "login/Fam/\xff", "login/Fam/One", "login/Fam/\x7f", "login/Fam/Last" };
    var models: [names.len]cfg.Model = undefined;
    for (&models, names) |*model, name| model.* = .{ .name = name, .context_tokens = 0 };
    for ([_][]const u8{ "", "AM/\x0bLoG\x0c" }) |query| {
        const fallback_rows: usize = @intFromBool(query.len == 0);
        try std.testing.expectEqual(3 + fallback_rows, count(.current_task, &models, &logged, query));
        try std.testing.expectEqual(@as(usize, 3), proxy.count(&models, &logged, query));
        for ([_][]const u8{ names[0], names[3], names[5] }, 0..) |name, i| {
            try std.testing.expectEqualStrings(name, choice(.current_task, &models, &logged, query, i + fallback_rows).?.model);
            try std.testing.expectEqualStrings(name, proxy.candidate(&models, &logged, query, i).?);
            const direct = try rows(a, .{ .selected = i + fallback_rows }, .current_task, &models, &logged, query, 80, 1);
            defer freeRows(a, direct);
            const route = try proxy.rows(a, .{ .selected = i }, &models, &logged, &.{names[5]}, true, "localhost", 1234, query, 80, 1);
            defer freeRows(a, route);
            try std.testing.expect(direct.can_confirm and route.can_confirm);
            try std.testing.expectEqualStrings(name, direct.lines[0][2..]);
            try std.testing.expectEqualStrings(name, route.lines[0][6..]);
            try std.testing.expectEqualStrings(if (i == 2) "> [x] " else "> [ ] ", route.lines[0][0..6]);
        }
    }
}
test "large exact model lists stay bounded" {
    const a = std.testing.allocator;
    const models: [40]cfg.Model = @splat(.{ .name = "login/Native/Judge", .protocol = .chat, .context_tokens = 16384 });
    try std.testing.expectEqual(@as(usize, 41), count(.off, &models, &logged, ""));
    try std.testing.expectEqualStrings("login/Native/Judge", choice(.off, &models, &logged, "", 40).?.model);
    for ([_]usize{ 1, 2, 3, 10, 100 }) |height| {
        const rendered = try rows(a, .{ .selected = 40 }, .off, &models, &logged, "", 80, height);
        defer freeRows(a, rendered);
        try std.testing.expect(rendered.can_confirm);
        try std.testing.expect(rendered.lines.len <= @min(height, 11));
        try std.testing.expect(rendered.selected_line.? < rendered.lines.len);
        try std.testing.expect(std.mem.find(u8, rendered.lines[rendered.selected_line.?], "login/Native/Judge") != null);
    }
    const many: [4097]cfg.Model = @splat(models[0]);
    try std.testing.expect(fingerprint(&many, &logged) != null);
    try std.testing.expectEqual(@as(usize, 4098), count(.off, &many, &logged, ""));
    try std.testing.expectEqualStrings(models[0].name, choice(.off, &many, &logged, "", 4097).?.model);
    var providers: [257]Provider = @splat(.{ .name = "other" });
    providers[256] = .{ .name = "login" };
    try std.testing.expectEqual(@as(usize, 41), count(.off, &models, &providers, ""));
    try std.testing.expect(fingerprint(&models, &providers) != null);
    const long_name: [max_name_bytes + 1]u8 = @splat('a');
    const too_long = [_]cfg.Model{.{ .name = &long_name, .context_tokens = 16384 }};
    try std.testing.expect(fingerprint(&too_long, &logged) == null);
    const invalid = try rows(a, .{}, .off, &too_long, &logged, "", 80, 1);
    defer freeRows(a, invalid);
    try std.testing.expectEqualStrings("> Off", invalid.lines[0]);
    try std.testing.expect(!invalid.can_confirm and invalid.picker_fingerprint == null);
}
