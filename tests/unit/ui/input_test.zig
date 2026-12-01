test "AltEnter is distinct across split sequences and suppressed in paste and secret modes" {
    var record = Record{};
    var parser = Parser{};
    const sink = Sink{ .context = &record, .emit_fn = Record.event };
    for ("\x1b\r\x1b\n\x1b[13;3u") |byte_| try parser.feed(&.{byte_}, sink);
    try std.testing.expectEqual(@as(usize, 3), record.follow_ups);
    try std.testing.expectEqual(@as(usize, 0), record.enters);
    try parser.feed("\x1b[200~\x1b\r\x1b[13;3u\x1b[201~", sink);
    try std.testing.expectEqual(@as(usize, 3), record.follow_ups);
    try parser.feed("\x1b[13;", sink);
    try parser.expireEscape(sink);
    try std.testing.expectEqual(@as(usize, 3), record.follow_ups);
    parser.secretMode(true);
    try parser.feed("\x1b\r\x1b\n\x1b[13;3u", sink);
    try std.testing.expectEqual(@as(usize, 3), record.follow_ups);
}
test "split UTF8 and bracketed paste cannot submit, cancel or authorize" {
    var record = Record{};
    var parser = Parser{};
    const sink = Sink{ .context = &record, .emit_fn = Record.event };

    const sequence = "你好\x1b[200~y\r\ny\x03\x1b[A\x1b[201~\r\x03";
    for (sequence) |b| try parser.feed(&.{b}, sink);

    try std.testing.expectEqualStrings("你好y\ny", record.data[0..record.len]);
    try std.testing.expectEqual(@as(usize, 1), record.enters);
    try std.testing.expectEqual(@as(usize, 1), record.cancels);
    try std.testing.expect(record.pasted > 0);
}
test "pasted CRLF requires immediate byte adjacency across feeds" {
    const cases = .{
        .{ "A\r你\nB", "A\n你\nB" },
        .{ "A\r\nB", "A\nB" },
        .{ "A\r\r\nB", "A\n\nB" },
        .{ "A\r\x1b[A\nB", "A\n\nB" },
        .{ "A\r\xe4\nB", "A\n\nB" },
    };
    inline for (cases) |case| {
        for ([_]bool{ false, true }) |split| {
            var record = Record{};
            var parser = Parser{};
            const sink = Sink{ .context = &record, .emit_fn = Record.event };
            const sequence = "\x1b[200~" ++ case[0] ++ "\x1b[201~";
            if (split) {
                for (sequence) |b| try parser.feed(&.{b}, sink);
            } else try parser.feed(sequence, sink);
            try std.testing.expectEqualStrings(case[1], record.data[0..record.len]);
            try std.testing.expectEqual(@as(usize, 0), record.enters);
            try std.testing.expectEqual(@as(usize, 0), record.cancels);
        }
    }
}
test "split ShiftTab cannot change secret settings and only fresh Escape cancels" {
    var record = Record{};
    var parser = Parser{};
    const sink = Sink{ .context = &record, .emit_fn = Record.event };
    for ("\x1b[Z\x1b[1;2Z\x1b[9;2u") |byte| try parser.feed(&.{byte}, sink);
    try std.testing.expectEqual(@as(usize, 3), record.cycles);
    try parser.feed("\x1b[200~\x1b[Z\x1b[201~", sink);
    try std.testing.expectEqual(@as(usize, 3), record.cycles);
    try parser.feed("\x1b[", sink);
    try parser.expireEscape(sink);
    try std.testing.expectEqual(@as(usize, 0), record.escapes);
    try parser.feed("Z", sink);
    try std.testing.expectEqual(@as(usize, 4), record.cycles);
    try parser.feed("\x1b", sink);
    try parser.expireEscape(sink);
    try std.testing.expectEqual(@as(usize, 1), record.escapes);
    parser.secretMode(true);
    try parser.feed("\x1b[Z", sink);
    try parser.feed("\x1b", sink);
    try parser.expireEscape(sink);
    try std.testing.expectEqual(@as(usize, 4), record.cycles);
    try std.testing.expectEqual(@as(usize, 2), record.escapes);
    try parser.feed("\x1b[200~key\x1b[201~\x1b", sink);
    try parser.expireEscape(sink);
    try std.testing.expectEqual(@as(usize, 2), record.escapes);
    parser.secretMode(true);
    try parser.feed("\x1b[200~\x1b", sink);
    try parser.expireEscape(sink);
    try std.testing.expectEqual(@as(usize, 2), record.escapes);
    parser.secretMode(true);
    try parser.feed("\x1b[", sink);
    try parser.expireEscape(sink);
    try std.testing.expectEqual(@as(usize, 2), record.escapes);
}
test "paste-tail escape provenance survives split CSI and AltEnter without blocking fresh keys" {
    for ([_]bool{ false, true }) |secret| {
        var record: Record = .{};
        var parser: Parser = .{};
        if (secret) parser.secretMode(true);
        const sink: Sink = .{ .context = &record, .emit_fn = Record.event };
        try parser.feed("\x1b[200~\x1b[201~\x1b[", sink);
        try parser.feed("Z", sink);
        try std.testing.expectEqual(@as(usize, 0), record.cycles);
        try parser.feed("\x1b[200~\x1b[201~\x1b", sink);
        try parser.feed("\r", sink);
        try std.testing.expectEqual(@as(usize, 0), record.follow_ups);
        try parser.feed("\x1b[Z", sink);
        try std.testing.expectEqual(@as(usize, if (secret) 0 else 1), record.cycles);
        try parser.feed("\x1b\r", sink);
        try std.testing.expectEqual(@as(usize, if (secret) 0 else 1), record.follow_ups);
    }
}
test "delayed paste framing escapes still parse and tainted timeout is consumed" {
    for ([_]bool{ false, true }) |secret| {
        var record: Record = .{};
        var parser: Parser = .{};
        if (secret) parser.secretMode(true);
        const sink: Sink = .{ .context = &record, .emit_fn = Record.event };
        try parser.feed("\x1b[200~\x1b", sink);
        try parser.expireEscape(sink); // Could still be a split paste terminator.
        try std.testing.expect(parser.pasted and parser.escape_len == 1);
        for ("[201~") |byte_| try parser.feed(&.{byte_}, sink);
        try std.testing.expect(!parser.pasted and parser.escape_len == 0);
        try parser.feed("\x1b[200~\x1b[201~\x1b", sink);
        try parser.feed("", sink); // Reset per-read flags, not escape provenance.
        try parser.expireEscape(sink);
        try std.testing.expectEqual(@as(usize, 0), record.escapes);
        try std.testing.expectEqual(@as(usize, 0), parser.escape_len);
        try parser.feed("", sink);
        try parser.expireEscape(sink);
        try std.testing.expectEqual(@as(usize, 0), record.escapes);
        try parser.feed("\x1b", sink);
        try parser.expireEscape(sink);
        try std.testing.expectEqual(@as(usize, 1), record.escapes);
    }
}
test "abandoned ambiguous ESC consumes the old continuation read but does not wait for a nonexistent paste" {
    var unused: u8 = 0;
    const key: Sink = .{ .context = &unused, .emit_fn = struct {
        fn reject(_: *anyopaque, _: Event) !void {
            return error.UnexpectedInput;
        }
    }.reject };
    for ([_][]const u8{ "\x1b", "\x1b[20", "\x1b[201" }) |prefix| {
        var parser: Parser = .{};
        try parser.feed(prefix, key);
        parser.abandonPaste();
        try parser.expireEscape(key);
        try parser.feed("x\x03\r", key);
        var record: Record = .{};
        try parser.feed("ok", .{ .context = &record, .emit_fn = Record.event });
        try std.testing.expectEqualStrings("ok", record.data[0..record.len]);
    }
}

test "failed UTF8 paste insertion leaves framing and the next scalar retryable" {
    const Reject = struct {
        fn emit(_: *anyopaque, ev: Event) !void {
            if (ev == .text) return error.OutOfMemory;
        }
    };
    var parser: Parser = .{};
    var record: Record = .{};
    const key: Sink = .{ .context = &record, .emit_fn = Record.event };
    try parser.feed("\x1b[200~\xf0\x9f", key);
    try std.testing.expectError(error.OutOfMemory, parser.feed("\x98\x80", .{ .context = &record, .emit_fn = Reject.emit }));
    try std.testing.expect(parser.pasted and parser.utf8_len == 0);
    try parser.feed("\u{1f600}\x1b[201~", key);
    try std.testing.expect(!parser.pasted);
    try std.testing.expectEqualStrings("\u{1f600}", record.data[0..record.len]);
}

test "editor preserves UTF8 cluster boundaries and accepts large input" {
    try text.initLocale();

    var editor = Editor{ .allocator = std.testing.allocator };
    defer editor.deinit();

    try std.testing.expect(try editor.insert("a你e\u{301}"));
    editor.backspace();
    try std.testing.expectEqualStrings("a你", editor.bytes.items);

    editor.left();
    editor.delete();
    try std.testing.expectEqualStrings("a", editor.bytes.items);

    const huge: [65536]u8 = @splat('x');
    try std.testing.expect(try editor.insert(&huge));
    try std.testing.expectEqual(@as(usize, 65537), editor.bytes.items.len);
    try std.testing.expectEqual(@as(u8, 'a'), editor.bytes.items[0]);
    try std.testing.expectEqual(@as(u8, 'x'), editor.bytes.items[65536]);
}
test "editor folds only explicit pastes, promotes at first LF and counts trailing LF once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var e = Editor{ .allocator = std.testing.allocator };
    defer e.deinit();
    const literal = "[paste #1 +2 lines]";
    _ = try e.insert(literal);
    e.beginPaste();
    _ = try e.insertPasted(literal);
    const plain = try e.displayText(a);
    try std.testing.expectEqualStrings(literal ++ literal, plain);
    try std.testing.expect(plain.ptr == e.bytes.items.ptr);

    e.beginPaste();
    _ = try e.insertPasted("a");
    _ = try e.insertPasted("\n");
    try std.testing.expectEqualStrings(literal ++ literal ++ "[paste #1 +1 line]", try e.displayText(a));
    _ = try e.insertPasted("b");
    try std.testing.expectEqualStrings(literal ++ literal ++ literal, try e.displayText(a));
    _ = try e.insertPasted("\n");
    _ = try e.insertPasted("");
    try std.testing.expectEqualStrings(literal ++ literal ++ literal, try e.displayText(a));
    try std.testing.expectEqualStrings(literal ++ literal ++ "a\nb\n", e.bytes.items);
    try std.testing.expectEqual(e.bytes.items.len, e.cursor);

    e.clear(); // A late pasted chunk does not own the replacement draft.
    _ = try e.insertPasted("x\ny");
    try std.testing.expectEqualStrings("x\ny", try e.displayText(a));
    e.beginPaste();
    _ = try e.insertPasted("\n\n");
    try std.testing.expectEqualStrings("x\ny" ++ literal, try e.displayText(a));
}

test "editor maps adjacent fold endpoints in raw and display byte coordinates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var e = Editor{ .allocator = std.testing.allocator };
    defer e.deinit();
    _ = try e.insert("前后");
    e.cursor = "前".len;
    e.beginPaste();
    _ = try e.insertPasted("你\n");
    e.left();
    e.beginPaste(); // Newer fold inserted before older fold.
    _ = try e.insertPasted("\n");
    _ = try e.insertPasted("好");
    const tag2 = "[paste #2 +2 lines]";
    const tag1 = "[paste #1 +1 line]";
    const view = "前" ++ tag2 ++ tag1 ++ "后";
    try std.testing.expectEqualStrings(view, try e.displayText(arena.allocator()));
    try std.testing.expectEqualStrings("前\n好你\n后", e.bytes.items);
    const starts = [_]usize{ "前".len, "前\n好".len, "前\n好你\n".len };
    const shown = [_]usize{ "前".len, ("前" ++ tag2).len, ("前" ++ tag2 ++ tag1).len };
    for (starts, shown) |r, d| {
        try std.testing.expectEqual(d, e.displayOffset(r));
        try std.testing.expectEqual(r, e.rawOffset(d));
    }
    for (0..2) |i| {
        for (shown[i]..shown[i + 1]) |d| {
            const nearer = if (d - shown[i] <= shown[i + 1] - d) starts[i] else starts[i + 1];
            try std.testing.expectEqual(nearer, e.rawOffset(d));
        }
    }
    try std.testing.expectEqual(view.len, e.displayOffset(e.bytes.items.len));
    try std.testing.expectEqual(e.bytes.items.len, e.rawOffset(view.len));
    e.wordLeft();
    try std.testing.expectEqual(starts[0], e.cursor);
    e.wordRight();
    try std.testing.expectEqual(starts[1], e.cursor);
    e.right();
    try std.testing.expectEqual(starts[2], e.cursor);
    e.killWord();
    try std.testing.expectEqualStrings("前" ++ tag2 ++ "后", try e.displayText(arena.allocator()));
    e.backspace();
    try std.testing.expectEqualStrings("前后", try e.displayText(arena.allocator()));
    try std.testing.expectEqual(starts[0], e.cursor);
}

test "editor fold edges bound clusters and survive prefix and suffix kills" {
    try text.initLocale();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var e = Editor{ .allocator = std.testing.allocator };
    defer e.deinit();
    const prefix = "界\u{200d}";
    const mark = "\u{301}";
    _ = try e.insert(prefix);
    e.beginPaste();
    _ = try e.insertPasted("你\n好");
    const end = e.cursor;
    _ = try e.insert(mark ++ "z");
    e.cursor = 0;
    e.right();
    try std.testing.expectEqual(prefix.len, e.cursor);
    e.killStart();
    e.right();
    try std.testing.expectEqual(end - prefix.len, e.cursor);
    e.right();
    try std.testing.expectEqual(end - prefix.len + mark.len, e.cursor);
    e.left();
    try std.testing.expectEqual(end - prefix.len, e.cursor);
    e.killEnd();
    try std.testing.expectEqualStrings("[paste #1 +2 lines]", try e.displayText(arena.allocator()));
    e.left();
    e.delete();
    try std.testing.expectEqualStrings("", try e.displayText(arena.allocator()));
}

test "editor fold promotion allocation failures leave raw text endpoints and paste retryable" {
    var data: [8193]u8 = @splat('x');
    data[0] = '\n';
    for (0..2) |failure| {
        var e = Editor{ .allocator = std.testing.allocator };
        defer e.deinit();
        _ = try e.insert("[]");
        e.cursor = 1;
        e.beginPaste();
        _ = try e.insertPasted("a");
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = failure, .resize_fail_index = 0 });
        e.allocator = failing.allocator();
        defer e.allocator = std.testing.allocator;
        try std.testing.expectError(error.OutOfMemory, e.insertPasted(&data));
        try std.testing.expectEqual(@as(usize, 2), e.cursor);
        try std.testing.expectEqualStrings("[a]", try e.displayText(e.allocator));
        e.allocator = std.testing.allocator;
        _ = try e.insertPasted(&data);
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        try std.testing.expectEqualStrings("[[paste #1 +2 lines]]", try e.displayText(arena.allocator()));
        try std.testing.expectEqual(@as(usize, 2 + data.len), e.cursor);
        try std.testing.expectEqualSlices(u8, &data, e.bytes.items[2..e.cursor]);
        try std.testing.expectEqualStrings("]", e.bytes.items[e.cursor..]);
    }
}

test "editor extends one large fold from scalar-sized parser chunks" {
    var e = Editor{ .allocator = std.testing.allocator };
    defer e.deinit();
    e.beginPaste();
    for (0..32768) |_| _ = try e.insertPasted("a");
    _ = try e.insertPasted("\n");
    for (0..32768) |_| _ = try e.insertPasted("b");
    try std.testing.expectEqual(@as(usize, 65537), e.cursor);
    const view = try e.displayText(std.testing.allocator);
    defer std.testing.allocator.free(view);
    try std.testing.expectEqualStrings("[paste #1 +2 lines]", view);
    e.backspace();
    try std.testing.expectEqual(@as(usize, 0), e.bytes.items.len);
}

test "editor allocation failure preserves draft and cursor" {
    var editor = Editor{ .allocator = std.testing.allocator };
    defer editor.deinit();
    try std.testing.expect(try editor.insert("a你"));
    editor.left();
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
    editor.allocator = failing.allocator();
    defer editor.allocator = std.testing.allocator;
    const large: [65537]u8 = @splat('x');
    try std.testing.expectError(error.OutOfMemory, editor.insert(&large));
    try std.testing.expectEqualStrings("a你", editor.bytes.items);
    try std.testing.expectEqual(@as(usize, 1), editor.cursor);
}
test "secret storage erases removed bytes and fails closed on invalid input and overflow" {
    var secret = SecretInput{};
    defer secret.deinit();
    secret.insert("abc");
    secret.erase();
    try std.testing.expectEqualStrings("ab", secret.value().?);
    try std.testing.expectEqual(@as(u8, 0), secret.bytes[2]);
    secret.wipe();
    const full: [16384]u8 = @splat('x');
    secret.insert(&full);
    try std.testing.expectEqual(@as(usize, 16384), secret.len);
    secret.insert("x");
    try std.testing.expect(secret.failed and secret.value() == null);
    for (secret.bytes) |b| try std.testing.expectEqual(@as(u8, 0), b);
    secret.insert("not-a-recovery");
    try std.testing.expect(secret.value() == null);
    secret.wipe();
    secret.insert("abc\n");
    try std.testing.expect(secret.failed and secret.len == 0);
    secret.wipe();
    secret.insert("abc");
    secret.deinit();
    for (secret.bytes) |b| try std.testing.expectEqual(@as(u8, 0), b);
}
test "secret parser transitions erase scratch and discard the rest of the feed" {
    const State = struct {
        parser: *Parser,
        events: usize = 0,
        fn emit(ctx: *anyopaque, _: Event) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.events += 1;
            self.parser.secretMode(false);
        }
    };
    var parser = Parser{};
    parser.secretMode(true);
    var state = State{ .parser = &parser };
    try parser.feed("\xc3\xa9trailing-secret", .{ .context = &state, .emit_fn = State.emit });
    try std.testing.expectEqual(@as(usize, 1), state.events);
    for (parser.utf8) |b| try std.testing.expectEqual(@as(u8, 0), b);
    for (parser.escape) |b| try std.testing.expectEqual(@as(u8, 0), b);
}
test "secret paste control bytes and embedded terminator enter never become save" {
    var record = Record{};
    var parser = Parser{};
    parser.secretMode(true);
    const sink = Sink{ .context = &record, .emit_fn = Record.event };
    try parser.feed("\x1b[200~key\x00\r\n\x1b[201~\r", sink);
    try std.testing.expectEqual(@as(usize, 0), record.enters);
    try std.testing.expect(std.mem.findScalar(u8, record.data[0..record.len], 0) != null);
    try parser.feed("\xff", sink);
    try std.testing.expectEqual(@as(u8, 0), record.data[record.len - 1]);
}

test "ssh editing control bytes map to cursor word and kill events" {
    var record = Record{};
    var parser = Parser{};
    const sink = Sink{ .context = &record, .emit_fn = Record.event };
    try parser.feed("\x02\x06\x17\x15", sink);
    try std.testing.expectEqual(@as(usize, 1), record.cursor_lefts);
    try std.testing.expectEqual(@as(usize, 1), record.cursor_rights);
    try std.testing.expectEqual(@as(usize, 1), record.kill_words);
    try std.testing.expectEqual(@as(usize, 1), record.kill_starts);

    try parser.feed("\x1bb\x1bB\x1bf\x1bF", sink);
    try std.testing.expectEqual(@as(usize, 2), record.word_lefts);
    try std.testing.expectEqual(@as(usize, 2), record.word_rights);

    try parser.feed("\x1b[1;5D\x1b[1;3C\x1b[5D\x1b[5C", sink);
    try std.testing.expectEqual(@as(usize, 4), record.word_lefts);
    try std.testing.expectEqual(@as(usize, 4), record.word_rights);

    try parser.feed("\x1b\x7f", sink);
    try std.testing.expectEqual(@as(usize, 2), record.kill_words);
    try std.testing.expectEqual(@as(usize, 0), record.len);
}
test "editor ssh word motions and kills preserve cluster boundaries" {
    try text.initLocale();
    var editor = Editor{ .allocator = std.testing.allocator };
    defer editor.deinit();
    try std.testing.expect(try editor.insert("one two  three"));
    editor.wordLeft();
    try std.testing.expectEqual(@as(usize, 9), editor.cursor);
    editor.wordRight();
    try std.testing.expectEqual(editor.bytes.items.len, editor.cursor);
    editor.killWord();
    try std.testing.expectEqualStrings("one two  ", editor.bytes.items);
    editor.wordLeft();
    try std.testing.expectEqual(@as(usize, 4), editor.cursor);
    editor.cursor = 9;
    editor.killWord();
    try std.testing.expectEqualStrings("one ", editor.bytes.items);
    editor.killStart();
    try std.testing.expectEqualStrings("", editor.bytes.items);
    try std.testing.expectEqual(@as(usize, 0), editor.cursor);

    try std.testing.expect(try editor.insert("abcdef"));
    editor.cursor = 3;
    editor.killStart();
    try std.testing.expectEqualStrings("def", editor.bytes.items);
    try std.testing.expectEqual(@as(usize, 0), editor.cursor);
}
