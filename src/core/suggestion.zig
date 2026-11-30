//! UI-only, one-line user-text proposal. Never a command, queue entry or message.
const std = @import("std");
const display = @import("../util/display_text.zig");

pub const Text = struct {
    pub const max_bytes = 256;
    bytes: [max_bytes]u8 = @splat(0),
    len: usize = 0,

    /// Invalid input is no suggestion. Never show/adopt a clipped instruction.
    pub fn from(s: []const u8) Text {
        if (s.len == 0 or s.len > max_bytes or s[0] == '/' or s[0] == '!' or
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

pub const Status = enum { idle, generating, ready };
pub const View = struct {
    generation: u64 = 0,
    status: Status = .idle,
    text: Text = .{},
};
