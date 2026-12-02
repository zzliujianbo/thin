//! Read-only authenticated GETs. No credential discovery, account refresh,
//! retries, redirects, inferred billing balances, or server-provided destinations.
//! DeepSeek: https://api-docs.deepseek.com/api/get-user-balance/
//! OpenCode Go: https://opencode.ai/docs/go/ (Checking usage).
//! Codex: first-party client, not a public Platform API contract:
//! https://github.com/openai/codex/blob/8f32b721518ed23248d81ecf653317182acb3951/codex-rs/backend-client/src/client/rate_limit_resets.rs
//! https://github.com/openai/codex/blob/8f32b721518ed23248d81ecf653317182acb3951/codex-rs/backend-client/src/client.rs
//! No verified ordinary-key balance endpoint for Zen or OpenAI API. Usage
//! exports/organization costs are spending history, not remaining credits:
//! https://opencode.ai/docs/console/api/
//! https://github.com/openai/openai-cookbook/blob/main/examples/completions_usage_api.ipynb
const std = @import("std");
const curl = @import("../llm/curl_http.zig");
const quota = @import("../core/quota.zig");
const Id = @import("../core/providers.zig").Id;
const Cancellation = @import("../core/protocol.zig").Cancellation;
const codex_auth = @import("../core/codex_auth.zig");
const WipingAllocator = @import("../core/config.zig").WipingAllocator;
const j = @import("../util/json.zig");
const max_body = 64 * 1024;

fn endpoint(id: Id) ?[]const u8 {
    return switch (id) {
        .deepseek => "https://api.deepseek.com/user/balance",
        .opencode_go => "https://opencode.ai/inference/go/v1/usage",
        .openai_codex => "https://chatgpt.com/backend-api/wham/usage",
        .opencode_zen, .openai => null,
    };
}

pub fn supported(id: Id, base_url: []const u8) bool {
    return Id.fromUrl(base_url) == id and endpoint(id) != null;
}

/// Borrowed only during fetch. The caller binds this to the same selected
/// connection as init, including both halves of the *same* Codex credential.
pub const Credential = union(enum) { api_key: []const u8, codex: *const codex_auth.RequestCredential };

pub const Client = struct {
    id: Id,
    transport: curl.Client,

    pub fn init(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, id: Id, base_url: []const u8, proxy_url: ?[]const u8) !Client {
        if (!supported(id, base_url)) return error.UnsupportedQuotaProvider;
        return .{ .id = id, .transport = try curl.Client.initModel(a, io, env, endpoint(id).?, proxy_url, true) };
    }

    /// Failure retains ownership; call again to reap before destroying client.
    pub fn deinit(self: *Client) error{CleanupFailed}!void {
        self.transport.deinit();
        if (self.transport.unreaped_pid != null) return error.CleanupFailed;
    }

    pub fn fetch(self: *Client, credential: Credential, cancel: *const Cancellation, timeout_ms: u32) !quota.View {
        return self.fetchWith(&self.transport, credential, cancel, timeout_ms);
    }

    fn fetchWith(self: *Client, wire: anytype, credential: Credential, cancel: *const Cancellation, timeout_ms: u32) !quota.View {
        const io = self.transport.io;
        const start = std.Io.Clock.awake.now(io);
        _ = try remaining(io, cancel, start, timeout_ms);
        const url = endpoint(self.id) orelse return error.UnsupportedQuotaProvider;
        const account = switch (credential) {
            .codex => |c| if (self.id == .openai_codex) try headerText(c.account_id) else return error.InvalidCredential,
            .api_key => if (self.id == .openai_codex) return error.InvalidCredential else null,
        };
        const token = try headerText(switch (credential) {
            .codex => |c| c.access_token,
            .api_key => |k| k,
        });
        var wiping: WipingAllocator = .{ .backing = self.transport.allocator };
        const a = wiping.allocator();
        const auth = try std.fmt.allocPrint(a, "Bearer {s}", .{token});
        defer a.free(auth);
        const headers = [_]std.http.Header{
            .{ .name = "Authorization", .value = auth },
            .{ .name = "Accept", .value = "application/json" },
            .{ .name = "User-Agent", .value = "thin-quota/1.0" },
            .{ .name = "ChatGPT-Account-Id", .value = account orelse "" },
        };
        // curl.Client.request uses `--disable`, no-location, HTTPS only, a
        // private config fd and owned cancel/reap. A null payload means GET.
        const response = try wire.request(a, url, headers[0..if (account == null) @as(usize, 3) else 4], null, try remaining(io, cancel, start, timeout_ms), max_body, cancel);
        defer response.deinit(a);
        _ = try remaining(io, cancel, start, timeout_ms);
        if (response.status != 200) return error.QuotaHttpStatus;
        const view = try parse(a, self.id, response.body, account);
        _ = try remaining(io, cancel, start, timeout_ms);
        return view;
    }
};

fn remaining(io: std.Io, cancel: *const Cancellation, start: std.Io.Timestamp, timeout: u32) !u32 {
    if (cancel.isRequested()) return error.Canceled;
    try io.checkCancel();
    const elapsed = @max(0, start.untilNow(io, .awake).toMilliseconds());
    if (elapsed >= timeout) return error.Timeout;
    return timeout - @as(u32, @intCast(elapsed));
}

fn headerText(s: []const u8) ![]const u8 {
    if (s.len == 0 or s.len > 16384) return error.InvalidCredential;
    for (s) |c| if (c < 0x21 or c >= 0x7f) return error.InvalidCredential;
    return s;
}

fn parse(a: std.mem.Allocator, id: Id, body: []const u8, account: ?[]const u8) !quota.View {
    if (body.len > max_body) return error.InvalidQuota;
    try @import("json_bound.zig").validate(a, body);
    const parsed = try std.json.parseFromSlice(j.Value, a, body, .{});
    defer parsed.deinit();
    const obj = parsed.value;
    var view: quota.View = .{ .status = .ready, .provider = id };
    switch (id) {
        .deepseek => {
            view.available = try boolean(obj, "is_available");
            const infos = j.get(obj, "balance_infos") orelse return error.InvalidQuota;
            if (infos != .array or infos.array.items.len > 2) return error.InvalidQuota;
            for (infos.array.items) |entry| {
                const code = try string(entry, "currency");
                const slot = if (std.mem.eql(u8, code, "USD")) &view.usd else if (std.mem.eql(u8, code, "CNY")) &view.cny else return error.InvalidQuota;
                if (slot.* != null) return error.InvalidQuota;
                slot.* = try quota.Amount.parse(try string(entry, "total_balance"));
            }
        },
        .openai_codex => {
            const expected = account orelse return error.InvalidCredential;
            if (j.get(obj, "account_id")) |v| {
                if (v != .null and (v != .string or !std.mem.eql(u8, expected, v.string))) return error.WrongQuotaAccount;
            }
            // Main Codex windows only. Other model/review/promo limits and
            // credits cannot be substituted for ordinary subscription quota.
            const rate = j.get(obj, "rate_limit") orelse return error.InvalidQuota;
            view.available = try boolean(rate, "allowed");
            view.primary = try codexWindow(rate, "primary_window");
            view.secondary = try codexWindow(rate, "secondary_window");
        },
        .opencode_go => {
            const usage = j.get(obj, "usage") orelse return error.InvalidQuota;
            var available = true;
            view.primary = try goWindow(usage, "rolling", 5 * 3600, &available);
            view.secondary = try goWindow(usage, "weekly", 7 * 86400, &available);
            view.monthly = try goWindow(usage, "monthly", null, &available);
            view.available = available;
        },
        else => return error.UnsupportedQuotaProvider,
    }
    return view;
}

fn boolean(obj: j.Value, key: []const u8) !bool {
    const v = j.get(obj, key) orelse return error.InvalidQuota;
    return if (v == .bool) v.bool else error.InvalidQuota;
}

fn string(obj: j.Value, key: []const u8) ![]const u8 {
    return j.string(j.get(obj, key)) orelse error.InvalidQuota;
}

fn uint(obj: j.Value, key: []const u8, max: u64) !u64 {
    const n = j.uint(j.get(obj, key)) orelse return error.InvalidQuota;
    return if (n <= max) n else error.InvalidQuota;
}

fn codexWindow(rate: j.Value, name: []const u8) !?quota.Window {
    const v = j.get(rate, name) orelse return null;
    if (v == .null) return null;
    const duration = try uint(v, "limit_window_seconds", std.math.maxInt(u32));
    return .{
        .used_percent = @intCast(try uint(v, "used_percent", 100)),
        .duration_seconds = if (duration > 0) @intCast(duration) else null,
        .reset_unix = @intCast(try uint(v, "reset_at", 253402300799)),
    };
}

fn goWindow(usage: j.Value, name: []const u8, duration: ?u32, available: *bool) !quota.Window {
    const meter = j.get(usage, name) orelse return error.InvalidQuota;
    const status = try string(meter, "status");
    if (std.mem.eql(u8, status, "rate-limited")) available.* = false else if (!std.mem.eql(u8, status, "ok")) return error.InvalidQuota;
    return .{ .used_percent = @intCast(try uint(meter, "percent", 100)), .duration_seconds = duration, .reset_unix = try resetTime(try string(meter, "resetsAt")) };
}

fn digits(s: []const u8) !u16 {
    for (s) |c| if (!std.ascii.isDigit(c)) return error.InvalidQuota;
    return std.fmt.parseUnsigned(u16, s, 10) catch error.InvalidQuota;
}

/// Go emits UTC ISO timestamps (e.g. 2026-11-21T15:00:00.000Z). Never use
/// local timezone or guess a reset from request time. Ignore fractional seconds.
fn resetTime(s: []const u8) !i64 {
    if (s.len < 20 or s[4] != '-' or s[7] != '-' or s[10] != 'T' or s[13] != ':' or s[16] != ':' or s[s.len - 1] != 'Z') return error.InvalidQuota;
    if (s.len != 20) {
        if (s[19] != '.' or s.len < 22) return error.InvalidQuota;
        for (s[20 .. s.len - 1]) |c| if (!std.ascii.isDigit(c)) return error.InvalidQuota;
    }
    const year = try digits(s[0..4]);
    const month = try digits(s[5..7]);
    const day = try digits(s[8..10]);
    const hour = try digits(s[11..13]);
    const minute = try digits(s[14..16]);
    const second = try digits(s[17..19]);
    const epoch = std.time.epoch;
    if (year < 1970 or month < 1 or month > 12 or day == 0 or day > epoch.getDaysInMonth(year, @fromBackingInt(@intCast(month))) or hour > 23 or minute > 59 or second > 59) return error.InvalidQuota;
    const y: i64 = year - 1;
    const leap_days = @divTrunc(y, 4) - @divTrunc(y, 100) + @divTrunc(y, 400) - 477; // through 1969
    var days: i64 = @as(i64, year - 1970) * 365 + leap_days + day - 1;
    for (1..month) |m| days += epoch.getDaysInMonth(year, @fromBackingInt(@intCast(m)));
    return days * 86400 + @as(i64, hour) * 3600 + @as(i64, minute) * 60 + second;
}
