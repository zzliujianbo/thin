test "automatic compaction waits for growth unless the hard budget is exceeded" {
    const t = @import("std").testing;
    var rejection: ?Rejection = null;
    try t.expect(decide(&rejection, null, 799, 799, 1000) == .pass);
    try t.expectEqual(CompactionReason.automatic_threshold, decide(&rejection, null, 800, 800, 1000).attempt);
    try t.expectEqual(CompactionSkipReason.recent, decide(&rejection, 800, 849, 849, 1000).skip);
    try t.expectEqual(CompactionReason.automatic_threshold, decide(&rejection, 800, 850, 850, 1000).attempt);
    try t.expectEqual(CompactionReason.hard_budget, decide(&rejection, 990, 1001, 1001, 1000).attempt);
}

test "a rejected summary suppresses repeat attempts only for the same budget without shrinkage" {
    const t = @import("std").testing;
    var rejection: ?Rejection = .{ .before = 900, .budget = 1000 };
    try t.expectEqual(CompactionSkipReason.rejected, decide(&rejection, null, 950, 900, 1000).skip);
    try t.expect(decide(&rejection, null, 1001, 900, 1000) == .over_budget);
    try t.expectEqual(CompactionReason.hard_budget, decide(&rejection, null, 1001, 899, 1000).attempt);
    try t.expectEqual(CompactionReason.automatic_threshold, decide(&rejection, null, 950, 900, 1100).attempt);
    try t.expect(rejection == null);
}
