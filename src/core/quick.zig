//! Transient, controller-only question and answer. Never a conversation turn.
const std = @import("std");

pub const max_question = 4096;
pub const max_context = 8192;
pub const context_tokens = 3000;
pub const max_answer = 24 * 1024;

pub const Query = struct {
    question: []const u8,
    context: []const u8 = "",
};

/// A poll names a byte boundary previously received from the same job.
pub const Request = union(enum) { start: Query, poll: usize };
pub const Status = enum { streaming, complete, failed, truncated };
pub const Reply = struct {
    status: Status,
    text: []const u8,

    pub fn deinit(self: Reply, a: std.mem.Allocator) void {
        a.free(self.text);
    }
};

pub fn prefix(bytes: []const u8, limit: usize) []const u8 {
    var end = @min(limit, bytes.len);
    while (end < bytes.len and end != 0 and (bytes[end] & 0xc0) == 0x80) end -= 1;
    return bytes[0..end];
}
