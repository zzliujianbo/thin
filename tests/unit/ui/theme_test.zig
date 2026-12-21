test "Markdown and status colors preserve hierarchy and text styles" {
    const testing = std.testing;
    try testing.expectEqualStrings("\x1b[1m\x1b[38;5;180m", heading);
    try testing.expectEqualStrings("\x1b[4m\x1b[38;5;110m", link);
    try testing.expectEqualStrings("\x1b[38;5;182m", inline_code);
    try testing.expectEqualStrings("\x1b[38;5;108m", code);
    try testing.expectEqualStrings(inline_code, bullet);
    try testing.expectEqualStrings("\x1b[1m", strong);
    for ([_][]const u8{ heading, link, inline_code, code, bullet }) |style| {
        for ([_][]const u8{ "38;2;", "48;" }) |rejected| try testing.expect(std.mem.indexOf(u8, style, rejected) == null);
    }
    for ([_][]const u8{ link, inline_code, code, bullet }) |style| try testing.expect(std.mem.indexOf(u8, style, "\x1b[1m") == null);
    try testing.expectEqualStrings("\x1b[38;5;108m", diff_added);
    try testing.expectEqualStrings("\x1b[38;5;174m", diff_removed);
    try testing.expectEqualStrings(reset, effortColor(.medium));
    try testing.expectEqualStrings("\x1b[38;5;110m", effortColor(.high));
    try testing.expectEqualStrings("\x1b[38;5;110m", tool_name);
    try testing.expect(!std.mem.eql(u8, tool_name, success));
    try testing.expect(!std.mem.eql(u8, tool_name, failure));
    try testing.expectEqualStrings("\x1b[38;5;146m", effortColor(.xhigh));
}

test "command highlights fade toward the resting gray on both backgrounds" {
    const t = std.testing;
    try t.expectEqual(@as(usize, 15), flow_band.len);
    var last: u8 = 252;
    var levels: usize = 1;
    for (flow_band) |tone| {
        try t.expect(std.mem.startsWith(u8, tone, "\x1b[38;5;"));
        try t.expectEqual(@as(usize, 11), tone.len);
        try t.expectEqual(@as(u8, 'm'), tone[tone.len - 1]);
        const index = try std.fmt.parseInt(u8, tone[7..10], 10);
        try t.expect(index >= 246 and index <= last);
        try t.expect(lightIndex(index) >= lightIndex(last) and lightIndex(index) < lightIndex(245));
        if (index != last) levels += 1;
        last = index;
    }
    try t.expectEqual(@as(usize, 7), levels);
}

test "thinking preview and tools retain distinct foregrounds in both modes" {
    const colors = [_][]const u8{ thinking, live_text, tool_name, inline_code, accent, success, failure, warning, muted };
    for (colors, 0..) |color, i| {
        const index = try std.fmt.parseInt(u8, color[7 .. color.len - 1], 10);
        try std.testing.expect(index != lightIndex(index));
        for (colors[0..i]) |other| {
            const prev = try std.fmt.parseInt(u8, other[7 .. other.len - 1], 10);
            try std.testing.expect(index != prev and lightIndex(index) != lightIndex(prev));
        }
    }
}

test "orange identifies the wordmark and interactive controls without recoloring text" {
    const t = std.testing;
    try t.expectEqualStrings("\x1b[38;2;255;104;0m", brand);
    try t.expectEqualStrings("\x1b[38;5;208m", prompt_marker);
    try t.expectEqualStrings("\x1b[38;5;215m", selection);
    const dark = brand ++ ">" ++ reset ++ "thin" ++ prompt_marker ++ ">" ++ reset ++ " " ++ selection ++ "/usage" ++ reset;
    var frame = dark.*;
    applyLight(&frame);
    try t.expectEqualStrings("\x1b[38;2;175;075;0m>" ++ reset ++ "thin\x1b[38;5;130m>" ++ reset ++ " \x1b[38;5;130m/usage" ++ reset, &frame);
    for (command_pulse) |tone| {
        const index = try std.fmt.parseInt(u8, tone[7..10], 10);
        try t.expect(index == 208 or index == 209 or index == 215);
        try t.expectEqual(@as(u8, 130), lightIndex(index));
    }
}

test "running dot fades from a solid orange bullet to a neutral outline with timed holds" {
    const t = std.testing;
    try t.expectEqualStrings("\x1b[38;5;172m", running);
    var steady = running.*;
    applyLight(&steady);
    try t.expectEqualStrings("\x1b[38;5;130m", &steady);
    for ([_]Mode{ .dark, .light }) |mode| {
        const orange = if (mode == .dark) "\x1b[38;2;255;124;016m" else "\x1b[38;2;195;076;000m";
        const neutral = if (mode == .dark) "\x1b[38;2;255;249;239m" else "\x1b[38;2;048;053;060m";
        const solid = Dot{ .tone = orange, .glyph = "•" };
        const outline = Dot{ .tone = neutral, .glyph = "◦" };
        try t.expectEqualDeep(solid, runningDot(mode, 0));
        try t.expectEqualDeep(solid, runningDot(mode, 240));
        try t.expectEqualDeep(outline, runningDot(mode, 480));
        try t.expectEqualDeep(outline, runningDot(mode, 720));
        try t.expectEqualDeep(solid, runningDot(mode, 960));
        var switches: usize = 0;
        for (0..dot_period_ms) |ms| {
            const here = runningDot(mode, ms);
            const wait = dotWaitMs(ms);
            try t.expectEqualDeep(here, runningDot(mode, ms + wait - 1));
            try t.expect(!std.mem.eql(u8, here.tone, runningDot(mode, ms + wait).tone));
            switches += @intFromBool(!std.mem.eql(u8, here.glyph, runningDot(mode, ms + 1).glyph));
        }
        try t.expectEqual(2, switches);
        for (0..dot_fade_steps + 1) |i| {
            const forward = runningDot(mode, (dot_hold_steps + i) * dot_interval_ms);
            try t.expectEqualDeep(forward, runningDot(mode, dot_period_ms - i * dot_interval_ms));
        }
    }
}

test "quick exchanges stay teal and italic beside purple Markdown bullets in both themes" {
    const dark = quick ++ "/q" ++ reset ++ bullet ++ "•" ++ reset;
    try std.testing.expectEqualStrings("\x1b[38;5;43m" ++ italic ++ "/q" ++ reset ++ "\x1b[38;5;182m•" ++ reset, dark);
    var frame = dark.*;
    applyLight(&frame);
    try std.testing.expectEqualStrings("\x1b[38;5;29m" ++ italic ++ "/q" ++ reset ++ "\x1b[38;5;054m•" ++ reset, &frame);
}

test "light palette preserves terminal geometry, control sequences and default text" {
    try std.testing.expectEqual(Mode.dark, Mode.parse(null));
    try std.testing.expectEqual(Mode.dark, Mode.parse("unknown"));
    try std.testing.expectEqual(Mode.light, Mode.parse("LIGHT"));
    const before = "\x1b[2K" ++ accent ++ "THIN" ++ reset ++ user ++ "用户" ++ reset ++ tool_name ++ "read" ++ thinking ++ "..." ++ live_text ++ "ok" ++ reset ++ "plain";
    var buf = before.*;
    applyLight(&buf);
    try std.testing.expect(std.mem.startsWith(u8, &buf, "\x1b[2K\x1b[38;5;094mTHIN"));
    try std.testing.expect(std.mem.endsWith(u8, &buf, reset ++ "plain"));
    try std.testing.expect(std.mem.find(u8, &buf, user_background) == null);
    const bg = std.mem.find(u8, before, user_background).?;
    try std.testing.expectEqualStrings("\x1b[48;5;00000255m", buf[bg..][0..user_background.len]);
    for (before, buf, 0..) |old, new, i| {
        if (i >= bg and i < bg + user_background.len) continue;
        if (old != new) try std.testing.expect(std.ascii.isDigit(old) and std.ascii.isDigit(new));
    }
    try std.testing.expect(occupancy(.light, 0)[0] < occupancy(.light, 900)[0]);
}
