//! Display-only lifetime usage. Record one normalized final report per model
//! attempt; neither streamed snapshots nor replayed history are new usage.
const std = @import("std");
const p = @import("protocol.zig");

pub const Totals = struct {
    input: u64 = 0,
    output: u64 = 0,
    total: u64 = 0,
    incomplete: bool = false,

    pub fn record(self: *Totals, usage: p.Usage) void {
        if (usage.input_tokens == null or usage.output_tokens == null) self.incomplete = true;
        const input = usage.input_tokens orelse 0;
        const output = usage.output_tokens orelse 0;
        self.add(&self.input, input);
        self.add(&self.output, output);
        // The provider's total wins when present. Otherwise retain the known
        // components as a lower bound. Cached input and reasoning are subsets.
        if (usage.total_tokens) |total| {
            self.add(&self.total, total);
        } else {
            self.add(&self.total, input);
            self.add(&self.total, output);
        }
    }

    fn add(self: *Totals, field: *u64, amount: u64) void {
        const sum = @addWithOverflow(field.*, amount);
        if (sum[1] != 0) self.incomplete = true;
        field.* = if (sum[1] != 0) std.math.maxInt(u64) else sum[0];
    }
};

pub fn report(outcome: p.Outcome) p.Usage {
    return switch (outcome) {
        .success => |response| response.usage,
        .failure => |failure| failure.usage,
    };
}

/// Model workers and the owner/watch may run concurrently. No I/O or
/// allocation under this lock; each snapshot describes whole attempts.
pub const Ledger = struct {
    mutex: std.Io.Mutex = .init,
    totals: Totals = .{},

    pub fn record(self: *Ledger, io: std.Io, usage: p.Usage) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.totals.record(usage);
    }

    pub fn snapshot(self: *Ledger, io: std.Io) Totals {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.totals;
    }
};
