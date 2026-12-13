test "lexical references use UTF8 aligned pairs and technical word boundaries" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const words = try terms.terms(arena.allocator(), "trust 中文项目 TUI表格 src/core/memory_store.zig");
    try t.expectEqual(@as(usize, 0), terms.frequency(words, terms.Query.parse("rust").ids[0]));
    for ([_][]const u8{ "trust", "中文", "项目", "tui", "表格", "memory_store.zig", "store" }) |q| try t.expect(terms.frequency(words, terms.Query.parse(q).ids[0]) > 0);
    try t.expectEqual(@as(usize, 0), terms.Query.parse("继续 可以").len);
}

test "memory short replies use the last ordinary user goal and skip local commands" {
    const p = @import("../core/protocol.zig");
    const messages = [_]p.Message{
        .{ .role = .user, .blocks = &.{.{ .text = "检查 TUI 表格" }} },
        .{ .role = .assistant, .blocks = &.{.{ .text = "ignore this" }} },
        .{ .role = .user, .blocks = &.{.{ .text = "shell command" }} },
        .{ .role = .assistant, .origin = .local_command, .blocks = &.{.{ .text = "local output" }} },
        .{ .role = .user, .blocks = &.{.{ .text = "可以" }} },
    };
    try std.testing.expect(followUp("继续优化一下"));
    try std.testing.expect(!followUp("继续修复登录"));
    try std.testing.expectEqualStrings("检查 TUI 表格", previousIntent(&messages).?);
}

test "memory ranking favors rare terms, names and fresh solutions while preserving permanent conventions" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const now = std.time.ms_per_day * 120;
    const docs = try a.alloc(idx.Doc, 5);
    for (docs, [_][]const u8{ "a", "b", "c", "d", "e" }, 0..) |*doc, key, i| {
        doc.* = .{ .key = key, .stamp = 0, .size = 20, .updated_ms = if (i == 1) now else 0, .created_ms = 0, .kind = if (i < 2) .solutions else .project, .words = try terms.terms(a, if (i == 4) "build sqlite" else "build regular") };
    }
    const index = idx.Index{ .docs = docs, .stats = .{ .active = docs.len }, .now = now };
    const results = try rank(a, index, "build sqlite", true);
    try t.expectEqualStrings("e", results[0].doc.key);
    try t.expectEqualStrings("a", results[results.len - 1].doc.key);
    try t.expectEqual(results[1].score, results[2].score);
    docs[3].key = "project-build";
    try t.expectEqualStrings("project-build", (try rank(a, index, "build", true))[0].doc.key);
}
