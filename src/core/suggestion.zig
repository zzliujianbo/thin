//! UI-only, one-line draft proposal. Adopting it does not submit or execute it.
const std = @import("std");
const display = @import("../util/display_text.zig");

pub const Text = struct {
    pub const max_bytes = 256;
    bytes: [max_bytes]u8 = @splat(0),
    len: usize = 0,

    /// Invalid input is no suggestion. Never show/adopt a clipped instruction.
    pub fn from(s: []const u8) Text {
        if (s.len == 0 or s.len > max_bytes or
            s[0] == ' ' or s[s.len - 1] == ' ' or !std.unicode.utf8ValidateSlice(s)) return .{};
        var i: usize = 0;
        while (i < s.len) {
            const r = display.decode(s, i);
            if (r.cp < 0x20 or r.cp == 0xfeff or display.displayCodepoint(r.cp) != r.cp) return .{};
            i = r.end;
        }
        var result: Text = .{ .len = s.len };
        @memcpy(result.bytes[0..s.len], s);
        return result;
    }

    pub fn slice(self: *const Text) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const Status = enum { idle, generating, ready, channel_unavailable, model_unavailable };
/// A local explanation only. Never carry provider messages or conversation text.
pub const Diagnostic = enum { no_follow_up, empty_response, invalid_format, timeout, request_failed, filtered };

/// Terminal outcome of a private helper; warnings never carry adoptable text.
pub const Result = union(enum) {
    idle,
    skipped: Diagnostic,
    ready: Text,
    channel_unavailable,
    model_unavailable,

    pub fn view(self: Result, generation: u64) View {
        return switch (self) {
            .idle => .{ .generation = generation },
            .skipped => |reason| .{ .generation = generation, .diagnostic = reason },
            .ready => |text| .{ .generation = generation, .status = .ready, .text = text },
            .channel_unavailable => .{ .generation = generation, .status = .channel_unavailable },
            .model_unavailable => .{ .generation = generation, .status = .model_unavailable },
        };
    }
};

pub const View = struct {
    generation: u64 = 0,
    status: Status = .idle,
    text: Text = .{},
    diagnostic: ?Diagnostic = null,

    pub fn present(self: *const View) bool {
        return self.status != .idle or self.diagnostic != null;
    }
};
