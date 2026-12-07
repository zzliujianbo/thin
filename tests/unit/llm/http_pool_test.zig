test "idle expiry has exact boundary regression and overflow safe clock arithmetic" {
    const start: Io.Timestamp = .fromNanoseconds(100 * std.time.ns_per_ms);
    try std.testing.expect(expired(null, start));
    try std.testing.expect(!expired(start, start));
    try std.testing.expect(!expired(start, .fromNanoseconds(start.nanoseconds + (idle_limit_ms - 1) * std.time.ns_per_ms)));
    try std.testing.expect(expired(start, .fromNanoseconds(start.nanoseconds + idle_limit_ms * std.time.ns_per_ms)));
    try std.testing.expect(expired(start, .fromNanoseconds(start.nanoseconds - 1)));
    try std.testing.expect(expired(.fromNanoseconds(std.math.minInt(i96)), .fromNanoseconds(std.math.maxInt(i96))));
}
// libcurl owns the opaque pool. Its active-owner safety is exercised by
// http_integration_test using a live held POST plus a canceling second caller;
// no fabricated std.http.Node, poll failure or array capacity exists there.
