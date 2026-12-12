//! Automatic compaction thresholds and suppression of repeated rejected summaries.
const cfg = @import("config.zig");
const context = @import("context.zig");

pub const CompactionSkipReason = enum { recent, rejected };
pub const CompactionReason = enum { manual, automatic_threshold, hard_budget };
const auto_compaction_growth_divisor: usize = 20;
pub const Rejection = struct { before: usize, budget: usize };

pub const Decision = union(enum) { pass, skip: CompactionSkipReason, over_budget, attempt: CompactionReason };

pub fn decide(rejection: *?Rejection, auto_floor: ?usize, measured: usize, estimated: usize, budget: usize) Decision {
    if (measured < context.threshold(budget, cfg.Policy.compaction_trigger_percent)) return .pass;
    // Over the hard budget the run always tries a summary first, even when
    // the growth proxy still looks comfortable; refusing there is what made
    // a nearly full session fail without compacting.
    const over = measured > budget;
    // A previous automatic summary in this session was paid for and then
    // rejected. With the same budget and a context that has not shrunk,
    // another attempt can only buy the same result.
    if (rejection.*) |failed| {
        if (failed.budget != budget) {
            // A changed budget makes the remembered rejection stale.
            rejection.* = null;
        } else if (estimated >= failed.before) {
            if (over) return .over_budget;
            return .{ .skip = .rejected };
        }
    }
    // A just-finished summary only pays off once the context has grown
    // again; otherwise a task that cannot reach the target would summarize
    // on every round. Over the hard budget an emergency summary is allowed.
    if (auto_floor) |floor| {
        if (!over and measured < floor +| @max(@as(usize, 1), budget / auto_compaction_growth_divisor))
            return .{ .skip = .recent };
    }
    return .{ .attempt = if (over) .hard_budget else .automatic_threshold };
}
