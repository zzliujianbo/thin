//! Synchronous batch delivery. The producer owns all jobs until append returns
//! successfully; the consumer must own the report bytes before accepting them.
pub const Sink = struct {
    context: *anyopaque,
    append_fn: *const fn (*anyopaque, []const u8) anyerror!void,

    pub fn append(self: Sink, reports: []const u8) !void {
        return self.append_fn(self.context, reports);
    }
};
