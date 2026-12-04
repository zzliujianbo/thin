fn expectCandidates(project: []const u8, home: ?[]const u8, partial: []const u8, expected: []const []const u8) !void {
    const t = std.testing;
    const items = try list(t.allocator, t.io, project, home, partial);
    defer free(t.allocator, items);
    try t.expectEqual(expected.len, items.len);
    for (expected, items) |want, got| try t.expectEqualStrings(want, got);
}
