//! 实例内后台命令的纯契约层：DTO、参数校验与服务回调。
//!
//! 本模块不导入 App / TTY / 平台进程，也不持有任何状态。
//! 由 `app/background_service.zig` 实现 `Service`，由 Tools 构造 `Start` 并消费 `Result`。
const std = @import("std");
const protocol = @import("protocol.zig");
const tool_args = @import("../util/tool_arguments.zig");

pub const Cancellation = protocol.Cancellation;

/// 工具层 `{"action":"list"}` 的默认页大小（不是服务数量上限）。
pub const default_page_limit: u32 = 20;
/// `logs` 默认的 stdout+stderr 原始字节总读取预算。
pub const default_log_budget: u32 = 4096;
/// ID 最大长度（随机实例前缀 + 单调序号）。
pub const max_id_len: usize = 64;

pub const Action = enum {
    list,
    status,
    logs,
    stop,

    pub fn name(self: Action) []const u8 {
        return switch (self) {
            .list => "list",
            .status => "status",
            .logs => "logs",
            .stop => "stop",
        };
    }
};

/// Reject rather than silently keep an unchecked prefix. Keep the original bytes
/// intact so the owner can check newly registered credentials on each revision.
pub const max_title_bytes = 64;

pub fn validateTitle(raw: []const u8) error{InvalidBackgroundTitle}!void {
    const display = @import("../util/display_text.zig");
    if (raw.len > max_title_bytes) return error.InvalidBackgroundTitle;
    const view = std.unicode.Utf8View.init(raw) catch return error.InvalidBackgroundTitle;
    var it = view.iterator();
    var nonblank = false;
    while (it.nextCodepoint()) |cp| {
        if (cp < 0x20 or cp == 0xfeff or display.displayCodepoint(cp) != cp) return error.InvalidBackgroundTitle;
        nonblank = nonblank or !display.isWhitespace(cp);
    }
    if (!nonblank) return error.InvalidBackgroundTitle;
}

/// 由 Tools 依据已接受的参数与配置构造；不直接来自工具 JSON。
/// 只描述启动窗口与清理预算，不包含命令运行期 deadline（后台命令无 deadline）。
pub const Start = struct {
    command: []const u8,
    title: ?[]const u8 = null,
    /// 有界启动等待（config 的 u32 毫秒，0 视为无效）。
    startup_timeout_ms: u32,
    term_grace_ms: u32,
    cleanup_timeout_ms: u32,
};

pub const Query = struct {
    action: Action,
    id: ?[]const u8 = null,
    after: ?u64 = null,
    stdout_offset: ?u64 = null,
    stderr_offset: ?u64 = null,
    limit: ?usize = null,
};

/// 已编码的响应；Tools 不再重复编码。
pub const Result = struct {
    text: []const u8,
    /// The process started, even if the subsequent handoff was canceled.
    launched: bool = false,
    is_error: bool = false,
    cleanup_failed: bool = false,
    canceled: bool = false,
    truncated: bool = false,

    pub fn ok(text: []const u8) Result {
        return .{ .text = text };
    }

    pub fn failed(text: []const u8) Result {
        return .{ .text = text, .is_error = true };
    }
};

pub const ValidationError = error{InvalidQuery};

/// 按 action 严格校验：拒绝无关字段、非法游标、超限读取与非法 ID。
pub fn validateQuery(q: Query) ValidationError!void {
    switch (q.action) {
        .list => {
            if (q.id != null) return error.InvalidQuery;
            if (q.stdout_offset != null or q.stderr_offset != null) return error.InvalidQuery;
            if (q.limit) |limit| {
                if (limit == 0) return error.InvalidQuery;
            }
        },
        .status, .stop => {
            if (q.id == null) return error.InvalidQuery;
            if (q.after != null or q.stdout_offset != null or q.stderr_offset != null) return error.InvalidQuery;
            if (q.limit != null) return error.InvalidQuery;
        },
        .logs => {
            if (q.id == null) return error.InvalidQuery;
            if (q.after != null) return error.InvalidQuery;
            if (q.limit) |limit| {
                if (limit == 0) return error.InvalidQuery;
            }
        },
    }
    if (q.id) |id| {
        if (!validId(id)) return error.InvalidQuery;
    }
}

/// 严格管理参数解析的错误面：任何无效 JSON/类型/字段/数字问题都是 `InvalidQuery`，
/// 只有分配失败原样传播为 `OutOfMemory`。
pub const ParseError = error{ InvalidQuery, OutOfMemory };

/// Explicit null is never accepted; validateQuery then enforces the per-action fields.
/// Only the returned id is caller-owned, even with a non-arena allocator.
pub fn parseQuery(a: std.mem.Allocator, bytes: []const u8) ParseError!Query {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    var q = tool_args.parse(Query, scratch.allocator(), bytes, .{ .unsigned_digits_only = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidQuery,
    };
    try validateQuery(q);
    if (q.id) |id| q.id = try a.dupe(u8, id);
    return q;
}

/// ID 形如 `<随机实例前缀>-<单调序号>`，仅小写十六进制/数字与 `-`。
pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > max_id_len) return false;
    var separator: usize = 0;
    for (id, 0..) |ch, index| {
        if (ch == '-') {
            if (index == 0 or index + 1 == id.len) return false;
            if (separator != 0) return false;
            separator = index;
            continue;
        }
        const digit = (ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f');
        if (!digit) return false;
    }
    return separator != 0;
}

/// 分页游标：`after` 之后最多 `limit` 条（默认 `default_page_limit`）。
pub fn pageLimit(q: Query) usize {
    return q.limit orelse default_page_limit;
}

/// 日志原始字节总预算（默认 `default_log_budget`）。
pub fn logBudget(q: Query) usize {
    return q.limit orelse default_log_budget;
}

/// 服务回调集合。`context` 由实现方决定，生命周期与实现方一致。
pub const Service = struct {
    context: *anyopaque,
    start_fn: *const fn (context: *anyopaque, a: std.mem.Allocator, start: Start, cancel: *const Cancellation) anyerror!Result,
    control_fn: *const fn (context: *anyopaque, a: std.mem.Allocator, query: Query, cancel: *const Cancellation) anyerror!Result,
    check_fn: *const fn (context: *anyopaque) anyerror!void,
    command_fn: ?*const fn (context: *anyopaque, id: []const u8) ?@import("background_status.zig").Command = null,
    caption_fn: ?*const fn (context: *anyopaque, raw: []const u8) @import("background_status.zig").Command = null,

    pub fn caption(self: Service, raw: []const u8) @import("background_status.zig").Command {
        const callback = self.caption_fn orelse return @import("background_status.zig").Command.from(raw);
        return callback(self.context, raw);
    }

    pub fn command(self: Service, id: []const u8) ?@import("background_status.zig").Command {
        const callback = self.command_fn orelse return null;
        return callback(self.context, id);
    }

    pub fn start(self: Service, a: std.mem.Allocator, start_args: Start, cancel: *const Cancellation) anyerror!Result {
        return self.start_fn(self.context, a, start_args, cancel);
    }

    pub fn control(self: Service, a: std.mem.Allocator, query: Query, cancel: *const Cancellation) anyerror!Result {
        return self.control_fn(self.context, a, query, cancel);
    }

    /// 已交接服务的健康检查：异步清理失败必须让本轮失败，不停止已交接服务。
    pub fn checkReady(self: Service) anyerror!void {
        return self.check_fn(self.context);
    }
};
