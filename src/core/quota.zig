//! Copyable public quota projection. No provider response, credentials, account
//! identifiers, or borrowed storage. Amounts cross IPC as decimal strings.
const std = @import("std");
const providers = @import("providers.zig");

pub const Status = enum { unsupported, loading, ready, unavailable };

pub const Amount = struct {
    bytes: [32]u8,
    len: u8,

    /// Retain source precision and sign; never parse money through a float.
    pub fn parse(s: []const u8) error{InvalidAmount}!Amount {
        var out: Amount = .{ .bytes = @splat(0), .len = 0 };
        if (s.len == 0 or s.len > out.bytes.len) return error.InvalidAmount;
        const digits = if (s[0] == '-') s[1..] else s;
        if (digits.len == 0 or !std.ascii.isDigit(digits[0]) or !std.ascii.isDigit(digits[digits.len - 1])) return error.InvalidAmount;
        var dot = false;
        for (digits) |ch| {
            if (std.ascii.isDigit(ch)) continue;
            if (ch != '.' or dot) return error.InvalidAmount;
            dot = true;
        }
        @memcpy(out.bytes[0..s.len], s);
        out.len = @intCast(s.len);
        return out;
    }

    pub fn text(self: *const Amount) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const Window = struct {
    used_percent: u8,
    duration_seconds: ?u32 = null,
    reset_unix: ?i64 = null,
};

pub const View = struct {
    provider: ?providers.Id = null,
    status: Status = .unsupported,
    /// Lifecycle-owned; provider parsing never invents a last-success time.
    updated_unix: ?i64 = null,
    stale: bool = false,
    /// DeepSeek balance sufficiency, Codex ordinary usage allowed, or Go
    /// subscription allowance availability (not Go extra-usage eligibility).
    available: ?bool = null,
    cny: ?Amount = null,
    usd: ?Amount = null,
    primary: ?Window = null,
    secondary: ?Window = null,
    monthly: ?Window = null,
};
