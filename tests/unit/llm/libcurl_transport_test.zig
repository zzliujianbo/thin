test "libcurl 7.84 runtime fallback sets exact protocol masks" {
    const Boundary = struct {
        extern fn thin_curl_legacy_protocol_mask(version: c_uint, https_only: c_int) c_long;
    };
    // CURLPROTO_HTTP and CURLPROTO_HTTPS are stable bits 0 and 1. Neither
    // request mode may select PROTOCOLS_STR (mask zero) on a 7.84 runtime.
    try std.testing.expectEqual(@as(c_long, 3), Boundary.thin_curl_legacy_protocol_mask(0x075400, 0));
    try std.testing.expectEqual(@as(c_long, 2), Boundary.thin_curl_legacy_protocol_mask(0x075400, 1));
}

test "only a completed OAuth transfer bypasses the final budget check" {
    const t = std.testing;
    const Sink = struct {
        stopped: bool = false,
        fn check(ctx: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.stopped) return error.Canceled;
        }
        fn write(_: *anyopaque, _: StreamHead, _: []const u8) !void {}
    };
    var sink: Sink = .{};
    var facts: p.TransportDiagnostic = .{};
    var stream = Stream{ .sink = .{ .context = &sink, .check_fn = Sink.check, .write_fn = Sink.write }, .remaining = null, .facts = &facts };
    try t.expectError(error.InvalidHttpHead, stream.finish(.ok, .oauth_token_post));
    try stream.header("HTTP/1.1 200 OK\r\n");
    try stream.header("\r\n");
    try t.expectError(error.CurlTransport, stream.finish(.failed, .oauth_token_post));
    sink.stopped = true;
    try t.expectError(error.Canceled, stream.finish(.failed, .oauth_token_post));
    try t.expectError(error.Canceled, stream.finish(.ok, .json_post));
    try t.expectError(error.Canceled, stream.finish(.ok, .buffered_https));
    try t.expectEqual(@as(u16, 200), (try stream.finish(.ok, .oauth_token_post)).status);
    // A cancellation observed during the actual write callback is sticky,
    // even if the prefix already looks like a complete application response.
    try t.expectEqual(@as(c_int, 1), Stream.bodyCb(&stream, "{}", 2));
    try t.expectError(error.Canceled, stream.finish(.ok, .oauth_token_post));
}

test "libcurl origin parser preserves Codex missing type, rejects conflicting or oversized heads" {
    const t = std.testing;
    const Sink = struct {
        fn write(_: *anyopaque, _: StreamHead, _: []const u8) !void {}
    };
    var facts: p.TransportDiagnostic = .{};
    const init: Stream = .{ .sink = .{ .context = &facts, .write_fn = Sink.write }, .facts = &facts, .remaining = 2 };
    for ([_][]const u8{ "", "Content-Type:\r\n", "Content-Type: application/json\r\n", "Content-Type: text/event-stream\r\n" }, 0..) |header, i| {
        var stream = init;
        try stream.header("HTTP/1.1 100 Continue\r\n");
        try stream.header("\r\n");
        try t.expect(stream.head == null);
        try stream.header("HTTP/1.1 200 OK\r\n");
        if (header.len != 0) try stream.header(header);
        try stream.header("\r\n");
        try t.expectEqual(i == 0 or i == 3, stream.head.?.acceptsStream(.codex_responses));
        for ([_]p.WireCodec{ .responses, .chat, .anthropic }) |codec| try t.expectEqual(i == 3, stream.head.?.acceptsStream(codec));
    }
    for ([_][]const u8{ "HTTP/1.1 101 Switching\r\n", "HTTP/1.1 999 Strange\r\n" }) |line| {
        var stream = init;
        try t.expectError(error.InvalidHttpHead, stream.header(line));
    }
    for ([_][]const u8{ " folded: no\r\n", "X: a\x00b\r\n", "Content-Length: nope\r\n", "Content-Type: text/plain\r\n" }) |line| {
        var stream = init;
        try stream.header("HTTP/1.1 200 OK\r\n");
        try stream.header("content-type: text/event-stream\r\n");
        try t.expectError(error.InvalidHttpHead, stream.header(line));
    }
    var stream = init;
    try stream.header("HTTP/1.1 200 OK\r\n");
    try stream.header("Content-Length: 3\r\n");
    try t.expectError(error.CurlResponseTooLarge, stream.header("\r\n"));
    stream = init;
    const huge: [65537]u8 = @splat('x');
    try t.expectError(error.InvalidHttpHead, stream.header(&huge));
}
