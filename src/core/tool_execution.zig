//! Tool contracts, preparation, bounded batch progress and cancellation. Only the owner delivers events.
const std = @import("std");
const p = @import("protocol.zig");
const Io = std.Io;
const write_preview = @import("write_preview.zig");
const ReportSink = @import("subagent_report.zig").Sink;

/// 单次工具执行的结果，由 Executor.execute_fn 返回或由 executeBatch 合成。
pub const Execution = struct {
    agent: ?@import("subagent_status.zig").Caption = null,
    /// 返回给模型的结果文本（成功输出或错误信息）。
    text: []const u8,
    /// 工具失败；回填历史时以 is_error 标记。
    is_error: bool = false,
    /// Authorization returned deny; distinct from errors in tools that ran.
    denied: bool = false,
    /// 工具因取消而中止；结果仍会回填，保证 tool_call 有对应结果。
    canceled: bool = false,
    /// Receipt for a full explicit child report; never present on recovery placeholders.
    collection_id: ?u64 = null,
    /// The executor reports whether its own result is incomplete.
    truncated: bool = false,
    /// 进程组清理失败：会使 Runtime poisoned，之后拒绝继续运行。
    cleanup_failed: bool = false,
    /// Single shell commands need a launch receipt. Batch launches use BatchUpdates.
    command_started: bool = false,
    /// Observed by the executor, including a timeout of any batch item.
    command_timed_out: bool = false,
    /// Only for a foreground test command with an observed exit status.
    test_passed: ?bool = null,
    /// Display-only observations, separate from the tool's result body.
    search_count: ?u64 = null,
    edit_preview: ?@import("../util/tool_observations.zig").Edit = null,
    /// Optional measured file observations, copied by value across Host/Bridge.
    /// No content/authority; absent remains unknown, including synthetic errors.
    file_stats: ?@import("../util/line_stats.zig").File = null,
    /// Monotonic dispatch-through-cleanup time, excluding permission/model waits
    /// and result rendering. Null for calls that never started.
    duration_ms: ?u64 = null,
    /// Legacy display metadata accepted from older workers.
    progress: ?p.StageProgress = null,
    display: ?@import("background_status.zig").Caption = null,

    /// Display only. Recognize the complete host receipt in live and saved results.
    pub fn interruption(self: *const Execution) ?p.ToolResult.Interruption {
        if (!self.is_error or self.denied or self.cleanup_failed or self.truncated) return null;
        const state = p.ToolResult.interruptionText(self.text) orelse return null;
        // A pre-canceled executor can have a dispatch timer. The recovery
        // placeholders created by executeBatch cannot.
        if (std.mem.eql(u8, self.text, p.ToolResult.canceled_before_execution))
            return if (self.canceled) .not_started else null;
        if (self.duration_ms != null or (state == .skipped and self.canceled)) return null;
        return state;
    }
};

/// Fixed write-once FIFO for one validated bash batch. A job can publish only
/// a start and a finish. Commands are borrowed from immutable prepared input
/// until all jobs have joined and the Runtime owner has drained the last event.
/// Workers never call the Host/observer or use the Runtime's allocator.
pub const BatchUpdates = struct {
    pub const Command = struct { command: []const u8, timeout_ms: ?u32 = null };
    commands: []const Command,
    io: Io,
    id: u64 = 0,
    mutex: Io.Mutex = .init,
    entries: [p.BatchProgress.max_commands * 2]p.BatchProgress = undefined,
    /// Written by the executor in input order and read only after join.
    /// Excludes volatile display timings from the repetition detector.
    output_key: ?u64 = null,
    written: usize = 0,
    consumed: usize = 0,

    pub fn event(self: *const BatchUpdates, index: usize, phase: p.BatchProgress.Phase) p.BatchProgress {
        const cmd = self.commands[index].command;
        var end = @min(cmd.len, 512);
        while (end < cmd.len and end > 0 and (cmd[end] & 0xc0) == 0x80) end -= 1;
        return .{ .id = self.id, .index = @intCast(index), .total = @intCast(self.commands.len), .command = cmd[0..end], .phase = phase };
    }

    pub fn publish(self: *BatchUpdates, update: p.BatchProgress) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.entries[self.written] = update;
        self.written += 1;
    }

    fn take(self: *BatchUpdates) ?p.BatchProgress {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.consumed == self.written) return null;
        defer self.consumed += 1;
        return self.entries[self.consumed];
    }
};

/// prepare_fn 的产物：只解析与校验参数、不产生副作用，供授权与执行阶段使用。
pub const Prepared = struct {
    todo_update: ?*const @import("todo.zig").List = null,
    memory_change: bool = false,
    /// Borrowed only during execution to correlate a failed check with a rerun.
    command: ?[]const u8 = null,
    /// Local repetition detection only. Never used to dispatch or skip a call.
    observation_key: ?u64 = null,
    agent: ?@import("subagent_status.zig").Text = null,
    /// 执行器私有数据，生命周期与单次 executeBatch 的临时 arena 相同。
    payload: *anyopaque,
    batch_updates: ?*BatchUpdates = null,
    /// Terminal prepare outcome, never eligible for approval or execution.
    batch_rejection: ?p.BatchRejection = null,
    /// 展示给用户的操作描述（权限询问时显示）。
    description: []const u8,
    /// 非空：本次必须人工批准；批准只放行这一次，之后的非空调用仍会询问。
    /// 审批被拒绝时，这段文案作为工具错误回给模型。
    explicit_denial: ?[]const u8 = null,
    /// Observation only: the file this call will create or replace, if
    /// any. Borrowed from the prepare arena; never a path check or authority.
    edited_path: ?[]const u8 = null,
    display: ?@import("background_status.zig").Caption = null,
};

/// 工具执行器接口（上下文指针 + 函数指针），由宿主注入；Runtime 不关心具体工具。
pub const Executor = struct {
    /// 执行器的上下文指针，由宿主保证在 run 期间有效。
    context: *anyopaque,
    /// 发给模型的工具 schema，同时参与 token 估算。
    schemas: []const p.ToolSchema,
    /// 第一阶段：解析参数并生成 Prepared；失败会作为 is_error 结果回传模型。
    prepare_fn: *const fn (*anyopaque, std.mem.Allocator, p.ToolCall) anyerror!Prepared,
    /// 第二阶段：实际执行，必须响应传入的 cancellation。
    execute_fn: *const fn (*anyopaque, std.mem.Allocator, Prepared, *const p.Cancellation) anyerror!Execution,
    acknowledge_collection_fn: ?*const fn (*anyopaque, u64) void = null,
    /// Bound by the root only. Rejected Busy calls must not disturb existing jobs.
    begin_task_fn: ?*const fn (*anyopaque, *const p.Cancellation) void = null,
    /// Nonblocking after a complete tool batch; never issue inference merely to poll.
    before_round_fn: ?ChildReportsFn = null,
    /// At normal stop, wait cancelably and deliver pending reports together.
    /// Neither hook calls the sink when nothing is ready.
    before_finish_fn: ?ChildReportsFn = null,
    /// End-of-accepted-task hook. Called on every exit path before Memory
    /// finalization. The host checks instance-owned background health here;
    /// a failure poisons the parent.
    end_task_fn: ?*const fn (*anyopaque, *const p.Cancellation) anyerror!void = null,
    /// Optional display-only pre-write snapshot. It must never create or alter
    /// the target and any failure degrades only the provisional UI.
    preview_write_fn: ?*const fn (*anyopaque, std.mem.Allocator, []const u8, *const p.Cancellation) anyerror!?write_preview.Baseline = null,
    /// Optional start-of-batch hook: called once per assistant tool batch (and
    /// for a local command batch of one). Hosts reset per-batch accounting here,
    /// such as the output budget shared by every call in the batch.
    begin_batch_fn: ?*const fn (*anyopaque) void = null,

    pub const ChildReportsFn = *const fn (*anyopaque, std.mem.Allocator, *const p.Cancellation, ReportSink) anyerror!void;
};

pub fn toolErrorText(a: std.mem.Allocator, name: []const u8, operation: enum { bash_prepare, bash_execute }, err: anyerror) []const u8 {
    if (!std.mem.eql(u8, name, "bash")) return @errorName(err);
    // No command or arguments: only the actual boundary and host error.
    return std.json.Stringify.valueAlloc(a, .{ .operation = @tagName(operation), .@"error" = @errorName(err) }, .{}) catch @errorName(err);
}

pub const Preparation = union(enum) { ready: Prepared, failure: Execution };

pub fn prepareCall(executor: Executor, a: std.mem.Allocator, call: p.ToolCall) Preparation {
    const ready = executor.prepare_fn(executor.context, a, call) catch |err| return .{
        .failure = .{ .text = toolErrorText(a, call.name, .bash_prepare, err), .is_error = true, .cleanup_failed = err == error.CleanupFailed },
    };
    if (ready.batch_rejection) |blocked| return .{ .failure = .{
        .is_error = true,
        .text = std.json.Stringify.valueAlloc(a, .{ .operation = "bash_prepare", .@"error" = "HighRiskBatch", .blocked_index = blocked.blocked_index, .risk = @tagName(blocked.risk) }, .{}) catch "{\"operation\":\"bash_prepare\",\"error\":\"HighRiskBatch\"}",
    } };
    return .{ .ready = ready };
}

/// 在并发任务中运行工具；done 供主线程轮询，避免直接阻塞在 await 上无法响应取消。
const ToolJob = struct {
    executor: Executor,
    allocator: std.mem.Allocator,
    prepared: Prepared,
    cancel: *const p.Cancellation,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *ToolJob) !Execution {
        defer self.done.store(true, .release);
        if (self.cancel.isRequested()) return error.Canceled;
        return self.executor.execute_fn(self.executor.context, self.allocator, self.prepared, self.cancel);
    }
};

pub const BatchDelivery = struct {
    context: *anyopaque,
    emit_fn: *const fn (*anyopaque, p.BatchProgress, *const p.Cancellation) anyerror!void,
    parent: *const p.Cancellation,
    local: p.Cancellation,
    terminal: [p.BatchProgress.max_commands]bool = @splat(false),
    cleanup_failed: bool = false,
    failure: ?anyerror = null,

    fn send(self: *BatchDelivery, event: p.BatchProgress) void {
        if (event.phase != .running and event.phase != .queued) self.terminal[event.index] = true;
        if (event.phase == .cleanup_failed) self.cleanup_failed = true;
        self.emit_fn(self.context, event, self.parent) catch |err| {
            self.failure = self.failure orelse err;
            self.local.cancel();
        };
    }

    fn drain(self: *BatchDelivery, updates: *BatchUpdates) void {
        while (updates.take()) |event| self.send(event);
    }

    fn finish(self: *BatchDelivery, updates: *BatchUpdates) void {
        // After the join every BatchJob that entered process.run has a real
        // finish. Unstarted slots include canceled/unscheduled later waves.
        self.drain(updates);
        for (0..updates.commands.len) |i| if (!self.terminal[i]) self.send(updates.event(i, .skipped));
    }
};

/// 在并发任务中执行工具并轮询取消。取消后先给清理路径 20ms 宽限，超时则强制 cancel 任务。
pub fn executeCancelable(io: Io, executor: Executor, a: std.mem.Allocator, prepared: Prepared, host_id: u64, delivery: *BatchDelivery) !Execution {
    const cancel = if (prepared.batch_updates != null) &delivery.local else delivery.parent;
    if (prepared.batch_updates) |updates| {
        updates.id = host_id;
        for (0..updates.commands.len) |i| delivery.send(updates.event(i, .queued));
    }
    defer if (prepared.batch_updates) |updates| delivery.finish(updates);
    if (cancel.isRequested()) return error.Canceled;
    var job = ToolJob{ .executor = executor, .allocator = a, .prepared = prepared, .cancel = cancel };
    var future = try Io.concurrent(io, ToolJob.run, .{&job});

    // 兜底：函数返回前确保任务被取消或回收。
    defer _ = future.cancel(io) catch {};
    errdefer delivery.local.cancel();

    while (!job.done.load(.acquire)) {
        if (prepared.batch_updates) |updates| delivery.drain(updates);
        if (cancel.isRequested()) {
            // First allow the explicit process-group cleanup path to run;
            // file/lock operations are interrupted if they remain blocked.
            const began = Io.Clock.awake.now(io);
            while (!job.done.load(.acquire) and began.untilNow(io, .awake).toMilliseconds() < 20)
                try Io.sleep(io, .fromMilliseconds(2), .awake);

            // 宽限期内完成则返回真实结果（包括清理后的结果）。
            if (job.done.load(.acquire)) return future.await(io);
            return future.cancel(io) catch |err| return err;
        }
        try Io.sleep(io, .fromMilliseconds(2), .awake);
    }

    return future.await(io);
}
