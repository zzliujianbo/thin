fn rows(a: Allocator, p: Plan, line: []const u8, kind: Kind, ansi: bool, tone: output.Tone) !?[][]const u8 {
    const page = try rowPage(a, p, line, kind, ansi, tone, 0, std.math.maxInt(usize)) orelse return null;
    return page.lines;
}

fn freeTableTestRows(a: Allocator, rendered: [][]const u8) void {
    for (rendered) |line| a.free(line);
    a.free(rendered);
}

fn expectTableLines(p: Plan, line: []const u8, kind: Kind, expected: []const []const u8) !void {
    const a = std.testing.allocator;
    const rendered = (try rows(a, p, line, kind, false, .normal)).?;
    defer freeTableTestRows(a, rendered);
    try std.testing.expectEqual(expected.len, rendered.len);
    for (rendered, expected) |actual, want| {
        try std.testing.expectEqualStrings(want, actual);
        try std.testing.expect(text.width(actual) <= p.columns);
    }
}

test "table layout aligns outer-pipe and bare cells and emits just one header rule" {
    try text.initLocale();
    const p = plan("| ID | N", "| :--- | ---: |", null, 11).?;
    try std.testing.expectEqual(@as(u8, 0), (Plan{}).count);
    try std.testing.expectEqual(@as(u8, 2), p.count);
    try expectTableLines(p, "| ID | N |", .header, &.{"ID   |    N"});
    try expectTableLines(p, "|:---|---:", .separator, &.{"-----|-----"});
    try expectTableLines(p, "abcdefgh | 12", .body, &.{ "abcd |   12", "efgh |     " });
    const c = plan("A | B", ":---: | ---", null, 11).?;
    try expectTableLines(c, "|x||", .body, &.{" x   | "});
}

test "table layout estimates visible header and first body widths without retaining source" {
    try text.initLocale();
    const p = plan("| **ID** | 说明 | 类别", "|---|---|---", null, 80).?;
    try std.testing.expect(p.widths[1] > p.widths[0] and p.widths[1] > p.widths[2]);
    const q = plan("| ID | x", "|---|---", "|z|一段较长的中文文字说明", 32).?;
    try std.testing.expect(q.widths[1] >= text.width("一段较长的中文文字说明"));
    try std.testing.expect(q.widths[1] > q.widths[0]);
    const same = plan("| **Identifier** | x", "|---|---", null, 32).?;
    try std.testing.expectEqual(@as(u16, 10), same.widths[0]);
    const eight = "|a|b|c|d|e|f|g|h";
    try std.testing.expectEqual(@as(u8, 8), plan(eight, "|---|---|---|---|---|---|---|---|", null, 80).?.count);
}

test "table layout wraps whole CJK emoji and combining clusters never substitutes a wide cell" {
    try text.initLocale();
    const p = plan("|ID|内容", "|---|---", null, 11).?;
    try expectTableLines(p, "|x|中文👩‍💻é🇨🇳", .body, &.{ "x    | 中文", "     | 👩‍💻", "     | é", "     | 🇨🇳" });
    try expectTableLines(p, "|x|\u{301}x", .body, &.{"x    | ◌\u{301}x"});
    const too_wide = "|x|👩‍👩‍👧‍👦";
    try std.testing.expect((try rows(std.testing.allocator, p, too_wide, .body, false, .normal)) == null);
    try std.testing.expect(plan("|ID|内容", "|---|---", too_wide, 11) == null);
    const wide = plan("|ID|内容", "|---|---", too_wide, 20).?;
    const r = (try rows(std.testing.allocator, wide, too_wide, .body, true, .normal)).?;
    defer freeTableTestRows(std.testing.allocator, r);
    try std.testing.expectEqual(@as(usize, 1), r.len);
    try std.testing.expect(std.mem.indexOf(u8, r[0], "👩‍👩‍👧‍👦") != null and text.styledWidth(r[0]) <= 20);
}

test "table layout protects escaped and inline-code pipes and retains whitelist styles" {
    try text.initLocale();
    const h = "| h\\|x | ``a`|z`` |";
    const b = "|x\\|y|**B** *I* ~~S~~ `x|y` [L](u)";
    const p = plan(h, "|---|---", b, 80).?;
    const plain = (try rows(std.testing.allocator, p, b, .body, false, .normal)).?;
    defer freeTableTestRows(std.testing.allocator, plain);
    try std.testing.expectEqualStrings("x\\|y     | B I S x|y L (u)", plain[0]);
    try expectTableLines(p, h, .header, &.{"h\\|x     | a`|z"});
    const styled = (try rows(std.testing.allocator, p, b, .body, true, .normal)).?;
    defer freeTableTestRows(std.testing.allocator, styled);
    try std.testing.expectEqual(@as(usize, 1), styled.len);
    for ([_][]const u8{ "\x1b[1mB", "\x1b[3mI", "\x1b[9mS", theme.inline_code ++ "x|y", theme.link, theme.md_dim }) |marker|
        try std.testing.expect(std.mem.indexOf(u8, styled[0], marker) != null);
    try std.testing.expectEqual(text.width(plain[0]), text.styledWidth(styled[0]));
    try std.testing.expect(std.mem.endsWith(u8, styled[0], theme.reset));
}

test "table layout rejects invalid rows and enforces its inclusive per-line byte limit" {
    try text.initLocale();
    const p = plan("|a|b", "---|---", null, 11).?;
    try std.testing.expect(plan("|a|b", "---|---", null, 10) == null);
    for ([_][]const u8{ "---", "--|---", "---|----::", "---|x---", "---||---", "---|---|---", "---|---\r" }) |bad|
        try std.testing.expect(plan("|a|b", bad, null, 80) == null);
    try std.testing.expect(plan("|a|b|c|d|e|f|g|h|i", "|---|---|---|---|---|---|---|---|---", null, 80) == null);
    try std.testing.expect(plan("|a|`x|y", "|---|---", null, 80) == null);
    var long: [max_line_bytes + 1]u8 = @splat('x');
    @memcpy(long[0..3], "|a|");
    const exact = long[0..max_line_bytes];
    try std.testing.expect(plan(exact, "|---|---", null, 80) != null);
    try std.testing.expect(plan(&long, "|---|---", null, 80) == null);
    try std.testing.expect(plan("|a|b", "|---|---", &long, 80) == null);
    const r = (try rows(std.testing.allocator, p, exact, .body, false, .normal)).?;
    defer freeTableTestRows(std.testing.allocator, r);
    var count: usize = 0;
    for (r) |row| {
        try std.testing.expect(row.len <= 11);
        count += std.mem.count(u8, row, "x");
    }
    try std.testing.expectEqual(max_line_bytes - 3, count);
    for ([_][]const u8{ &long, "|a|b|c", "ordinary line", "|a|\xff", "|a|a\nb", "|a|\x1b[31m", "|a|\u{009b}", "|a|\u{202e}" }) |bad|
        try std.testing.expect((try rows(std.testing.allocator, p, bad, .body, true, .normal)) == null);
    try std.testing.expect((try rows(std.testing.allocator, .{}, "|a|b", .header, false, .normal)) == null);
}

test "table layout retains uncertain clusters only where alignment does not depend on their width" {
    try text.initLocale();
    const a = std.testing.allocator;
    const p = plan("|a|b", "|---|---", null, 20).?;
    inline for (.{ "🇨🇳", "👩‍💻", "👍🏽" }) |glyph| {
        const first = "|**" ++ glyph ++ "**|ok";
        const last = "|ok|" ++ glyph;
        try std.testing.expect(plan(first, "|---|---", null, 20) == null);
        try std.testing.expect(plan("|a|b", "|---|---", first, 20) == null);
        try std.testing.expect((try rowPage(a, p, first, .body, true, .normal, 0, 1)) == null);
        for ([_][]const u8{ "|---|---:", "|---|:---:" }) |rule| {
            try std.testing.expect(plan("|a|b", rule, last, 20) == null);
            const aligned = plan("|a|b", rule, null, 20).?;
            try std.testing.expect((try rowPage(a, aligned, last, .body, false, .normal, 0, 1)) == null);
        }
        try std.testing.expect(plan("|a|b", "|---|---", last, 20) != null);
        const page = (try rowPage(a, p, last, .body, false, .normal, 0, 1)).?;
        defer page.deinit(a);
        try std.testing.expect(std.mem.endsWith(u8, page.lines[0], glyph));
    }
    try std.testing.expect(plan("|é中|a", "|---|---:", "|🙂|中", 20) != null);
}

test "table layout guards post-tab extensions across markup and sizes visible description labels" {
    try text.initLocale();
    for ([_][]const u8{ "|x|a\t\u{fe0f}b", "|x|a\t**\u{301}**b" }) |bad| {
        try std.testing.expect(plan("|a|b", "|---|---", bad, 12) == null);
        try std.testing.expect(plan(bad, "|---|---", null, 12) == null);
    }
    try std.testing.expect(plan("|a|b", "|---|---", "|x|a\tb́", 12) != null);
    inline for (.{ "说明", "NoTeS" }) |label| {
        const bare = plan("|ID|" ++ label, "|---|---", null, 80).?;
        const bold = plan("|ID|**" ++ label ++ "**", "|---|---", null, 80).?;
        try std.testing.expectEqual(@as(u16, 24), bold.widths[1]);
        try std.testing.expectEqual(bare.widths, bold.widths);
    }
}

test "table layout page reports global fit even when the widest row is not on the page" {
    try text.initLocale();
    const a = std.testing.allocator;
    for ([_][]const u8{ "|---|---", "|---|:---:", "|---|---:" }) |rule| {
        const p = plan("|x|y", rule, null, 11).?;
        const line = "|x|abc中文";
        for ([_]bool{ false, true }) |ansi| {
            const all = (try rowPage(a, p, line, .body, ansi, .normal, 0, 10)).?;
            defer all.deinit(a);
            try std.testing.expectEqual(@as(usize, 2), all.total);
            const widest = @max(text.styledWidth(all.lines[0]), text.styledWidth(all.lines[1]));
            for (0..3) |skip| {
                const page = (try rowPage(a, p, line, .body, ansi, .normal, skip, 1)).?;
                defer page.deinit(a);
                try std.testing.expectEqual(widest, page.widest);
                try std.testing.expectEqual(all.total, page.total);
                try std.testing.expectEqual(@intFromBool(skip < all.total), page.lines.len);
                if (page.lines.len != 0) try std.testing.expectEqualStrings(all.lines[skip], page.lines[0]);
            }
            if (p.alignments[1] == .left) try std.testing.expect(text.styledWidth(all.lines[0]) < widest);
        }
    }
}

test "table layout fresh shrunk geometry checks later rows before committing the first slice" {
    try text.initLocale();
    const engine = @import("whitelist_render.zig");
    const a = std.testing.allocator;
    const p = plan("|x|y", "|---|---", null, 11).?;
    const state: scan.State = .{ .layout = p, .layout_stage = .body };
    const line = "|x|abc中文\n";
    for ([_]usize{ 10, 11 }) |cols| {
        const r = try engine.render(a, line, 0, state, true, cols, false, .normal, 4096, 1);
        defer {
            for (r.rows) |row| a.free(row.text);
            a.free(r.rows);
        }
        try std.testing.expectEqual(@as(usize, 1), r.rows.len);
        if (cols == 10) {
            // The first aligned fragment would fit, but the second would not.
            try std.testing.expectEqualStrings("|x|abc中文", r.rows[0].text);
            try std.testing.expectEqual(line.len, r.rows[0].end);
        } else {
            try std.testing.expectEqualStrings("x    | abc", r.rows[0].text);
            try std.testing.expectEqual(@as(usize, 0), r.rows[0].end);
            try std.testing.expectEqual(@as(u16, 1), r.rows[0].checkpoint.layout_part);
        }
    }
}

test "table layout one-row page does not allocate hundreds of padded final strings" {
    try text.initLocale();
    const Count = struct {
        allocs: usize,
        bytes: usize,
        fn run(p: Plan, skip: usize, take: usize) !@This() {
            var meter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
            const a = meter.allocator();
            var line: [3 + 1024]u8 = @splat('y');
            @memcpy(line[0..3], "|x|");
            const page = (try rowPage(a, p, &line, .body, false, .normal, skip, take)).?;
            {
                defer page.deinit(a);
                try std.testing.expectEqual(@as(usize, 256), page.total);
                try std.testing.expectEqual(@min(page.total - skip, take), page.lines.len);
                for (page.lines) |rendered| try std.testing.expectEqual(@as(usize, p.columns), rendered.len);
            }
            try std.testing.expectEqual(meter.allocated_bytes, meter.freed_bytes);
            return .{ .allocs = meter.alloc_index, .bytes = meter.allocated_bytes };
        }
    };
    const narrow = plan("|a|b", "|---|---", null, 11).?;
    var header: [1 + 505 + 2]u8 = @splat('a');
    header[0] = '|';
    @memcpy(header[header.len - 2 ..], "|b");
    const wide = plan(&header, "|---|---", null, 512).?;
    const no_pad = try Count.run(narrow, 200, 1);
    const one = try Count.run(wide, 200, 1);
    const all = try Count.run(wide, 0, 256);
    // Cell fragment counts are identical; widening only the padding must cost
    // about one assembled row, not 256 wide rows hidden behind a slice.
    try std.testing.expect(one.bytes < no_pad.bytes + 4096);
    try std.testing.expect(all.allocs >= one.allocs + 255);
    try std.testing.expect(all.bytes >= one.bytes + 255 * 512);
}

test "table layout releases partial cell and assembled line ownership at each allocation failure" {
    const Check = struct {
        fn run(a: Allocator) !void {
            const p = plan("|a|b", "|---|---", null, 11).?;
            const page = (try rowPage(a, p, "|**abcdefghijklmnop**|fg", .body, true, .normal, 1, 2)).?;
            defer page.deinit(a);
            try std.testing.expectEqual(@as(usize, 4), page.total);
            try std.testing.expectEqual(@as(usize, 2), page.lines.len);
        }
    };
    var backing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(backing.allocator(), Check.run, .{});
    try std.testing.expectEqual(backing.allocated_bytes, backing.freed_bytes);
}
