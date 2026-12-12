//! A suggestion worker owns the prepared work until it publishes completion.
const std = @import("std");
const p = @import("../core/protocol.zig");
const suggestion = @import("../core/suggestion.zig");

/// Only the owner writes the list/view. Workers own their input and never call
/// back into the Session, App, Bridge, or history. Release/acquire hands the
/// fixed-size result back after the worker has destroyed its private work.
pub const SuggestionJob = struct {
    generation: u64,
    cancel: p.Cancellation = .{},
    done: std.atomic.Value(bool) = .init(false),
    result: suggestion.Result = .idle,
    usage: ?p.Usage = null,
    future: ?std.Io.Future(void) = null,
    next: ?*SuggestionJob,

    pub fn start(job: *SuggestionJob, allocator: std.mem.Allocator, io: std.Io, generation: u64, previous: ?*SuggestionJob, work: anytype) bool {
        const Runner = struct {
            fn run(worker: *SuggestionJob, owned: @TypeOf(work)) void {
                defer worker.done.store(true, .release);
                defer owned.destroy();
                if (!worker.cancel.isRequested()) worker.result = owned.run(&worker.cancel);
            }
        };
        job.* = .{ .generation = generation, .next = previous };
        job.future = std.Io.concurrent(io, Runner.run, .{ job, work }) catch {
            work.destroy();
            allocator.destroy(job);
            return false;
        };
        return true;
    }

    pub fn cancelAll(head: ?*SuggestionJob) void {
        var next = head;
        while (next) |job| : (next = job.next) job.cancel.cancel();
    }

    /// Ownership of the completed result moves to the caller exactly once.
    pub fn joinReady(job: *SuggestionJob, io: std.Io) bool {
        if (job.future == null or !job.done.load(.acquire)) return false;
        job.future.?.await(io);
        job.future = null;
        return true;
    }
};
