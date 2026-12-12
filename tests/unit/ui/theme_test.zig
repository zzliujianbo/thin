test "Markdown uses vivid yellow green and cool violet without changing font styles" {
    const testing = std.testing;
    try testing.expectEqualStrings("\x1b[1m\x1b[38;5;220m", heading);
    try testing.expectEqualStrings("\x1b[4m\x1b[38;5;12m", link);
    try testing.expectEqualStrings("\x1b[38;5;141m", inline_code);
    try testing.expectEqualStrings("\x1b[38;5;77m", code);
    try testing.expectEqualStrings(inline_code, bullet);
    try testing.expectEqualStrings("\x1b[1m", strong);
    for ([_][]const u8{ heading, link, inline_code, code, bullet }) |style| {
        for ([_][]const u8{ "38;2;", "48;" }) |rejected| try testing.expect(std.mem.indexOf(u8, style, rejected) == null);
    }
    for ([_][]const u8{ link, inline_code, code, bullet }) |style| try testing.expect(std.mem.indexOf(u8, style, "\x1b[1m") == null);
    try testing.expectEqualStrings("\x1b[38;5;2m", diff_added);
    try testing.expectEqualStrings("\x1b[38;5;1m", diff_removed);
    try testing.expectEqualStrings(reset, effortColor(.medium));
    try testing.expectEqualStrings("\x1b[38;5;75m", effortColor(.high));
    try testing.expectEqualStrings("\x1b[38;5;75m", tool_name);
    try testing.expect(!std.mem.eql(u8, tool_name, success));
    try testing.expect(!std.mem.eql(u8, tool_name, failure));
    try testing.expectEqualStrings("\x1b[38;5;171m", effortColor(.xhigh));
}
test "executing row flow uses only warm foreground levels in a fading band" {
    const testing = std.testing;
    const warm = [_][]const u8{
        "\x1b[38;5;223m", "\x1b[38;5;222m", "\x1b[38;5;221m", "\x1b[38;5;220m",
        "\x1b[38;5;214m", "\x1b[38;5;209m", "\x1b[38;5;208m", "\x1b[38;5;203m",
        "\x1b[38;5;202m", "\x1b[38;5;197m", "\x1b[38;5;196m", "\x1b[38;5;173m",
        "\x1b[38;5;137m", "\x1b[38;5;130m", "\x1b[38;5;94m",
    };
    // The requested band is 15 cells wide: one distinct foreground per column.
    try testing.expectEqual(@as(usize, 15), flow_band.len);
    for (flow_band, 0..) |tone, i| {
        // Foreground-only standard palette; never truecolor, background or bold.
        for ([_][]const u8{ "38;2;", "48;", "\x1b[1m", "\x1b[4m", "\x1b[7m" }) |rejected| try testing.expect(std.mem.indexOf(u8, tone, rejected) == null);
        var supported = false;
        for (warm) |allowed| supported = supported or std.mem.eql(u8, allowed, tone);
        try testing.expect(supported);
        // Adjacent columns always differ: the band never repeats one level.
        if (i != 0) try testing.expect(!std.mem.eql(u8, tone, flow_band[i - 1]));
    }
}

test "light palette preserves terminal geometry, control sequences and default text" {
    try std.testing.expectEqual(Mode.dark, Mode.parse(null));
    try std.testing.expectEqual(Mode.dark, Mode.parse("unknown"));
    try std.testing.expectEqual(Mode.light, Mode.parse("LIGHT"));
    const before = "\x1b[2K" ++ accent ++ "THIN" ++ reset ++ user ++ "用户" ++ reset ++ tool_name ++ "read" ++ thinking ++ "..." ++ live_text ++ "ok" ++ reset ++ "plain";
    var buf = before.*;
    applyLight(&buf);
    try std.testing.expect(std.mem.startsWith(u8, &buf, "\x1b[2K\x1b[38;5;166mTHIN"));
    try std.testing.expect(std.mem.endsWith(u8, &buf, reset ++ "plain"));
    try std.testing.expect(std.mem.find(u8, &buf, user_background) == null);
    const bg = std.mem.find(u8, before, user_background).?;
    try std.testing.expectEqualStrings("\x1b[48;5;00000230m", buf[bg..][0..user_background.len]);
    for (before, buf, 0..) |old, new, i| {
        if (i >= bg and i < bg + user_background.len) continue;
        if (old != new) try std.testing.expect(std.ascii.isDigit(old) and std.ascii.isDigit(new));
    }
    try std.testing.expect(occupancy(.light, 0)[0] < occupancy(.light, 900)[0]);
}
