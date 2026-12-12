//! Pure presentation of the account snapshot. No owner, network, or credentials.
const std = @import("std");
const quota = @import("../core/quota.zig");
const theme = @import("theme.zig");
const Totals = @import("../core/session_usage.zig").Totals;
const display = @import("../presentation/state.zig");

fn countdown(buf: []u8, reset: i64, now: i64) []const u8 {
    if (reset <= now) return "—"; // A passed reset does not prove renewed allowance.
    const sec: u64 = @intCast(reset -| now);
    const hours = sec / 3600;
    if (hours >= 24) return std.fmt.bufPrint(buf, "{d}d{d}h", .{ hours / 24, hours % 24 }) catch "—";
    if (hours > 0) return std.fmt.bufPrint(buf, "{d}h", .{hours}) catch "—";
    if (sec < 60) return "<1m";
    return std.fmt.bufPrint(buf, "{d}m", .{sec / 60}) catch "—";
}

fn hasSnapshot(view: quota.View) bool {
    return view.status == .ready or view.stale;
}

/// Terminal exit report, using only the bound frontend projection. The two
/// exact decimal strings (32 bytes each) or three percentage windows fit here.
pub fn exitLine(buf: *[128]u8, view: quota.View) []const u8 {
    // A floating composer may have stale terminal cells below it. Clear only
    // the rows we advance onto, not the retained prompt or its scrollback.
    const balance = "\x1b[K\r\n\x1b[K" ++ theme.muted ++ "Balance: ";
    const balance_end = theme.reset ++ "\r\n\x1b[K\r\n\x1b[K";
    const unavailable = balance ++ "unavailable" ++ balance_end;
    if (view.provider == .openai and view.status == .unsupported) return balance ++ "not available with an OpenAI API key" ++ balance_end;
    if (!hasSnapshot(view)) return unavailable;
    var w = std.Io.Writer.fixed(buf);
    const is_balance = view.provider == .deepseek or view.provider == .openai;
    if (is_balance) {
        if (view.cny == null and view.usd == null) return unavailable;
        w.writeAll(balance) catch unreachable;
        if (view.cny) |amount| w.print("CNY {s}", .{amount.text()}) catch unreachable;
        if (view.usd) |amount| w.print("{s}USD {s}", .{ if (view.cny != null) ", " else "", amount.text() }) catch unreachable;
    } else if (view.provider == .openai_codex or view.provider == .opencode_go) {
        for ([_][]const u8{ "primary", "secondary", "monthly" }, [_]?quota.Window{ view.primary, view.secondary, view.monthly }) |label, maybe| {
            const window = maybe orelse continue;
            w.print("{s}{s} {d}% remaining", .{ if (w.end == 0) "Quota: " else ", ", label, 100 - window.used_percent }) catch unreachable;
        }
        if (w.end == 0) return unavailable;
    } else return unavailable;
    if (view.stale) w.writeAll(" (stale)") catch unreachable;
    w.writeAll(if (is_balance) balance_end else "\r\n") catch unreachable;
    return w.buffered();
}

/// A historical summary has no placeholder; label a reset so it cannot be
/// mistaken for a second task duration next to the elapsed time.
pub fn completionBadge(buf: []u8, view: quota.View, now: i64) ?[]const u8 {
    if (!hasSnapshot(view)) return null;
    var scratch: [64]u8 = undefined;
    var prefix: []const u8 = "";
    const label = value: {
        if (view.provider == .deepseek or view.provider == .openai) {
            if (view.cny) |amount| break :value std.fmt.bufPrint(&scratch, "¥{s}", .{amount.text()}) catch return null;
            if (view.usd) |amount| break :value std.fmt.bufPrint(&scratch, "${s}", .{amount.text()}) catch return null;
        }
        if (view.provider == .opencode_go or view.provider == .openai_codex) {
            var reset: ?i64 = null;
            var exhausted = false;
            for ([_]?quota.Window{ view.primary, view.secondary, view.monthly }) |maybe| {
                const window = maybe orelse continue;
                if (window.used_percent >= 100) {
                    // All blocking windows have to reset. Never show a normal
                    // window instead of an exhausted one with an unknown reset.
                    if (window.reset_unix == null) return null;
                    reset = if (exhausted) @max(reset.?, window.reset_unix.?) else window.reset_unix;
                    exhausted = true;
                } else if (reset == null) reset = window.reset_unix;
            }
            if (reset) |end| {
                if (end <= now) return null;
                prefix = "resets in ";
                break :value countdown(&scratch, end, now);
            }
        }
        break :value if (view.available == false) "unavailable" else return null;
    };
    return std.fmt.bufPrint(buf, "{s}{s}{s}", .{ prefix, label, if (view.stale) " stale" else "" }) catch null;
}

fn timestamp(w: *std.Io.Writer, unix: i64) !void {
    if (unix < 0 or unix > 253402300799) return w.print("{d} (Unix)", .{unix});
    const ts: std.time.epoch.EpochSeconds = .{ .secs = @intCast(unix) };
    const year = ts.getEpochDay().calculateYearDay();
    const day = year.calculateMonthDay();
    try w.print("{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} UTC", .{ year.year, day.month.numeric(), day.day_index + 1, ts.secs / 3600 % 24, ts.secs / 60 % 60, ts.secs % 60 });
}

const Size = @import("terminal.zig").Size;
pub const TerminalSnapshot = struct {
    embedded_ssh: bool,
    reported: Size,
    layout: Size,
    events: ?@import("../platform/terminal_remote.zig").WidthEvents = null,
};

pub fn details(a: std.mem.Allocator, totals: Totals, view: quota.View, now: i64, context: ?display.ContextSnapshot, terminal: ?TerminalSnapshot) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const w = &out.writer;
    try w.print("Session tokens\nTotal: {d}\nInput: {d}\nOutput: {d}", .{ totals.total, totals.input, totals.output });
    if (totals.incomplete) try w.writeAll("\nToken counts are partial.");
    try w.print("\nAccount: {s}\nStatus: {s}{s}", .{ if (view.provider) |id| id.label() else "unknown", @tagName(view.status), if (view.stale) " (stale)" else "" });
    if (view.available) |available| {
        const label: []const u8 = switch (view.provider orelse .openai) {
            .deepseek => "Sufficient balance",
            .openai_codex => "Standard usage allowed",
            .opencode_go => "Subscription quota available",
            else => "Quota available",
        };
        try w.print("\n{s}: {s}", .{ label, if (available) "yes" else "no" });
    }
    if (view.cny) |amount| try w.print("\nBalance (CNY): {s}", .{amount.text()});
    if (view.usd) |amount| try w.print("\nBalance (USD): {s}", .{amount.text()});
    for ([_][]const u8{ "Primary", "Secondary", "Monthly" }, [_]?quota.Window{ view.primary, view.secondary, view.monthly }) |name, maybe| {
        const window = maybe orelse continue;
        try w.print("\n{s}: {d}% used", .{ name, window.used_percent });
        if (window.duration_seconds) |duration| try w.print(" · {d}s window", .{duration});
        if (window.reset_unix) |reset| {
            var buf: [48]u8 = undefined;
            try w.writeAll(" · resets ");
            try timestamp(w, reset);
            try w.print(" ({s})", .{if (reset <= now) "elapsed" else countdown(&buf, reset, now)});
        }
    }
    if (view.updated_unix) |updated| {
        try w.writeAll("\nUpdated: ");
        try timestamp(w, updated);
        if (updated <= now) try w.print(" · {d}m ago", .{@divTrunc(now -| updated, 60)});
    } else try w.writeAll("\nUpdated: unknown");
    const ratio = if (context) |snapshot| display.occupancyRatio(snapshot) else null;
    if (ratio) |v| {
        const s = context.?;
        try w.print("\nContext ({s}): {d}.{d}% ({d}/{d} tokens)", .{
            if (s.estimated != 0) "estimated" else "reported", v / 10, v % 10, if (s.estimated != 0) s.estimated else s.tokens, s.limit,
        });
    } else try w.writeAll("\nContext: unknown");
    if (terminal) |t| {
        try w.print("\nTerminal: {s}\nReported columns: ", .{if (t.embedded_ssh) "embedded SSH" else "system TTY"});
        if (t.reported.columns != 0) try w.print("{d}", .{t.reported.columns}) else try w.writeAll("unknown");
        try w.print("\nLayout columns: {d}\nEditor/tool columns: {d}", .{ t.layout.columns, t.layout.chromeColumns() });
        if (t.events) |events| {
            try w.print("\nInitial SSH columns: {d}\nWindow changes: {d}\nLast change columns: ", .{ events.initial, events.changes });
            // With no intervening event loop, reported is the last callback's size.
            if (events.changes == 0) try w.writeAll("none") else try w.print("{d}", .{t.reported.columns});
        }
    }
    return out.toOwnedSlice();
}
