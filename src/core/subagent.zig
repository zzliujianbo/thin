//! Root-scoped child execution contract. No filesystem, transport or authorization authority.
const std = @import("std");
const p = @import("protocol.zig");
const cfg = @import("config.zig");

pub const max_model_bytes = 64 + 1 + 1024;
pub const max_id_bytes = 20;
pub const Request = struct {
    task: []const u8,
    name: ?[]const u8 = null,
    context: ?[]const u8 = null,
    model: ?[]const u8 = null,
    effort: ?[]const u8 = null,
};
pub const Query = struct { id: []const u8, wait: bool = true };
pub const Send = struct { id: []const u8, message: []const u8 };
pub const Cancel = struct { id: []const u8 };
pub const Target = union(enum) { start: Request, child: []const u8 };
pub const Result = struct {
    agent: ?@import("subagent_status.zig").Caption = null,
    /// Encoded JSON. Owned by the callback allocator except static cancellation fallbacks.
    text: []const u8,
    /// Only a complete explicit terminal report carries a commit acknowledgment.
    collection_id: ?u64 = null,
    is_error: bool = false,
    canceled: bool = false,
    truncated: bool = false,
    cleanup_failed: bool = false,
};
fn textOk(text: []const u8) bool {
    return std.unicode.utf8ValidateSlice(text) and std.mem.findScalar(u8, text, 0) == null;
}
fn nonblank(text: []const u8) bool {
    return textOk(text) and std.mem.trim(u8, text, " \t\r\n").len != 0;
}
pub fn validate(req: Request) !void {
    if (!nonblank(req.task)) return error.InvalidSubagentTask;
    if (req.name) |s| if (!nonblank(s)) return error.InvalidSubagentName;
    if (req.context) |s| if (!textOk(s)) return error.InvalidSubagentContext;
    if (req.model) |s| {
        if (!textOk(s) or s.len > max_model_bytes) return error.InvalidSubagentModel;
        _ = cfg.splitDefault(s) catch return error.InvalidSubagentModel;
    }
    if (req.effort) |s| if (@import("../presentation/activity.zig").ReasoningEffort.fromName(s).name() == null) return error.InvalidSubagentEffort;
}
pub fn validateId(id: []const u8) !void {
    if (id.len == 0 or id.len > max_id_bytes or id[0] == '0') return error.InvalidSubagentId;
    for (id) |b| if (!std.ascii.isDigit(b)) return error.InvalidSubagentId;
    _ = std.fmt.parseInt(u64, id, 10) catch return error.InvalidSubagentId;
}
pub fn validateQuery(q: Query) !void {
    try validateId(q.id);
}
pub fn validateSend(s: Send) !void {
    try validateId(s.id);
    if (!nonblank(s.message)) return error.InvalidSubagentMessage;
}
pub fn validateCancel(c: Cancel) !void {
    try validateId(c.id);
}

pub const Service = struct {
    context: *anyopaque,
    run_fn: Callback(Request),
    caption_fn: ?*const fn (*anyopaque, Target) @import("subagent_status.zig").Text = null,
    status_fn: ?Callback(Query) = null,
    get_fn: ?Callback(Query) = null,
    acknowledge_fn: ?*const fn (*anyopaque, u64) void = null,
    send_fn: ?Callback(Send) = null,
    cancel_fn: ?Callback(Cancel) = null,
    begin_task_fn: ?*const fn (*anyopaque, *const p.Cancellation) void = null,
    check_fn: ?*const fn (*anyopaque) anyerror!void = null,
    take_completed_fn: ?ReportsFn = null,
    before_finish_fn: ?ReportsFn = null,
    end_task_fn: ?*const fn (*anyopaque, *const p.Cancellation) anyerror!void = null,
    const ReportsFn = *const fn (*anyopaque, std.mem.Allocator, *const p.Cancellation, @import("subagent_report.zig").Sink) anyerror!void;
    fn Callback(comptime T: type) type {
        return *const fn (*anyopaque, std.mem.Allocator, T, *const p.Cancellation) anyerror!Result;
    }
    fn checked(result: Result) Result {
        var out = result;
        if (out.cleanup_failed) out.is_error = true;
        return out;
    }
    pub fn checkReady(s: Service) !void {
        if (s.check_fn) |f| try f(s.context);
    }
    pub fn beginTask(s: Service, token: *const p.Cancellation) void {
        if (s.begin_task_fn) |f| f(s.context, token);
    }
    pub fn endTask(s: Service, token: *const p.Cancellation) !void {
        if (s.end_task_fn) |f| try f(s.context, token);
    }
    pub fn takeCompleted(s: Service, a: std.mem.Allocator, token: *const p.Cancellation, sink: @import("subagent_report.zig").Sink) !void {
        if (s.take_completed_fn) |f| try f(s.context, a, token, sink);
    }
    pub fn beforeFinish(s: Service, a: std.mem.Allocator, token: *const p.Cancellation, sink: @import("subagent_report.zig").Sink) !void {
        if (s.before_finish_fn) |f| try f(s.context, a, token, sink);
    }
    pub fn run(s: Service, a: std.mem.Allocator, req: Request, token: *const p.Cancellation) !Result {
        try validate(req);
        return checked(try s.run_fn(s.context, a, req, token));
    }
    pub fn status(s: Service, a: std.mem.Allocator, req: Query, token: *const p.Cancellation) !Result {
        try validateQuery(req);
        return checked(try (s.status_fn orelse return error.SubagentUnavailable)(s.context, a, req, token));
    }
    pub fn get(s: Service, a: std.mem.Allocator, req: Query, token: *const p.Cancellation) !Result {
        try validateQuery(req);
        return checked(try (s.get_fn orelse return error.SubagentUnavailable)(s.context, a, req, token));
    }
    pub fn acknowledge(s: Service, id: u64) void {
        if (s.acknowledge_fn) |f| f(s.context, id);
    }
    pub fn send(s: Service, a: std.mem.Allocator, req: Send, token: *const p.Cancellation) !Result {
        try validateSend(req);
        return checked(try (s.send_fn orelse return error.SubagentUnavailable)(s.context, a, req, token));
    }
    pub fn cancel(s: Service, a: std.mem.Allocator, req: Cancel, token: *const p.Cancellation) !Result {
        try validateCancel(req);
        return checked(try (s.cancel_fn orelse return error.SubagentUnavailable)(s.context, a, req, token));
    }
};
