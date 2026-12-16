test "idle expiry has exact boundary regression and overflow safe clock arithmetic" {
    const start: Io.Timestamp = .fromNanoseconds(100 * std.time.ns_per_ms);
    try std.testing.expectEqual(null, idleMs(null, start));
    try std.testing.expectEqual(null, idleMs(start, .fromNanoseconds(start.nanoseconds - 1)));
    try std.testing.expectEqual(null, idleMs(.fromNanoseconds(std.math.minInt(i96)), .fromNanoseconds(std.math.maxInt(i96))));
    for ([_]bool{ false, true }) |tools| {
        const limit: i96 = if (tools) 5_000 else 30_000;
        const end = start.nanoseconds + limit * std.time.ns_per_ms;
        try std.testing.expect(expired(null, tools));
        try std.testing.expect(!expired(idleMs(start, start), tools));
        try std.testing.expect(!expired(idleMs(start, .fromNanoseconds(end - 1)), tools));
        try std.testing.expect(expired(idleMs(start, .fromNanoseconds(end)), tools));
    }
}
// libcurl owns the opaque pool. Its active-owner safety is exercised by
// http_integration_test using a live held POST plus a canceling second caller;
// no fabricated std.http.Node, poll failure or array capacity exists there.
