test "proposal accepts one printable literal draft including command prefixes and never clips" {
    for ([_][]const u8{ "验证双向转发", "Review the change.", "检查路径 /tmp/example", "/review", "!pwd" }) |valid|
        try std.testing.expectEqualStrings(valid, Text.from(valid).slice());
    for ([_][]const u8{ "", " ", " /login", "x\nnext", "x\ty", "\x1b[31mx", "a\xc2\x85b", "bad\xff", "\u{202e}hidden", "\u{feff}cmd" }) |bad|
        try std.testing.expectEqual(@as(usize, 0), Text.from(bad).len);
    const max: [Text.max_bytes]u8 = @splat('x');
    try std.testing.expectEqual(max.len, Text.from(&max).len);
    try std.testing.expectEqual(@as(usize, 0), Text.from(&max ++ "!").len);
}
