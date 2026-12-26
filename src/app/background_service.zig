//! 实例内后台命令管理器：Job 所有权、完整日志、状态/停止与退出收敛。
//!
//! 每个 Job 独立持有 root 目录描述符、精简环境副本、命令、自有取消令牌、
//! 日志环与 worker Future；worker 不访问父配置、Runtime 或注册表。数量不设
//! 配额；cleanup_failed 保留完整 Job 并让实例拒绝新的后台启动（poison）。

const std = @import("std");
const builtin = @import("builtin");
const bg = @import("../core/background.zig");
const status = @import("../core/background_status.zig");
const p = @import("../core/protocol.zig");
const fs = @import("../platform/filesystem.zig");
const process = @import("../platform/process.zig");

/// 由 App 初始化一次；不重置已有注册表，也不重建已启动的 Job。
pub const Dependencies = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    root: *const fs.Root,
    environment: *const std.process.Environ.Map,
    secret_guard: ?SecretGuard = null,
};

pub const SecretGuard = struct {
    context: *anyopaque,
    contains_fn: *const fn (*anyopaque, []const u8) bool,
    stream_prefix_fn: ?*const fn (*anyopaque, []const u8) usize = null,
    /// If absent the guard may change at any time: recheck rather than reuse text.
    revision: ?*const std.atomic.Value(u64) = null,
};

/// worker 返回值：只含标量，安全跨线程复制。
pub const Outcome = process.JobOutcome;

/// 短临界区自旋锁：只包日志环的定长拷贝，不跨阻塞调用持有。
const Spin = struct {
    locked: std.atomic.Value(bool) = .init(false),

    fn lock(self: *Spin) void {
        var spins: usize = 0;
        while (self.locked.swap(true, .acquire)) {
            spins +%= 1;
            std.atomic.spinLoopHint();
            if (spins % 1024 == 0) std.Thread.yield() catch {};
        }
    }

    fn unlock(self: *Spin) void {
        self.locked.store(false, .release);
    }
};

/// 按需增长、按原始字节游标读取的日志。
const Ring = struct {
    buf: std.ArrayList(u8) = .empty,
    allocator: std.mem.Allocator,
    /// 收到过的原始字节总数（饱和累加）。
    total: u64 = 0,

    fn append(self: *Ring, bytes: []const u8) !void {
        const total = std.math.add(u64, self.total, bytes.len) catch return error.OutputTooLarge;
        try self.buf.appendSlice(self.allocator, bytes);
        self.total = total;
    }

    const Read = struct {
        start: u64 = 0,
        end: u64 = 0,
        lost: u64 = 0,
        len: usize = 0,
        /// 快照时刻的总量与最旧可用游标，和本次拷贝取自同一临界区。
        total_bytes: u64 = 0,
        available_from: u64 = 0,
    };

    /// 从绝对游标 `offset` 读取至多 `dst.len` 原始字节；早于 `available_from`
    /// 的部分记为 lost，并以 available_from 为真实起点。
    fn readInto(self: *const Ring, offset: u64, dst: []u8) Read {
        const total = self.total;
        const start = offset;
        if (start >= total or dst.len == 0)
            return .{ .start = start, .end = start, .total_bytes = total };
        const len: usize = @intCast(@min(total - start, dst.len));
        const index: usize = @intCast(start);
        @memcpy(dst[0..len], self.buf.items[index..][0..len]);
        return .{ .start = start, .end = start + len, .len = len, .total_bytes = total };
    }

    fn deinitWiped(self: *Ring, a: std.mem.Allocator) void {
        std.crypto.secureZero(u8, self.buf.items);
        self.buf.deinit(a);
        self.* = undefined;
    }
};

const Logs = struct {
    mutex: Spin = .{},
    streams: [2]Ring,

    /// 每路独立保存完整输出。
    fn init(a: std.mem.Allocator) Logs {
        return .{ .streams = .{ .{ .allocator = a }, .{ .allocator = a } } };
    }

    fn append(self: *Logs, which: usize, bytes: []const u8) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.streams[which].append(bytes);
    }

    fn read(self: *Logs, which: usize, offset: u64, dst: []u8) Ring.Read {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.streams[which].readInto(offset, dst);
    }

    fn totals(self: *Logs) [2]u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return .{ self.streams[0].total, self.streams[1].total };
    }

    fn deinitWiped(self: *Logs, a: std.mem.Allocator) void {
        for (&self.streams) |*stream| stream.deinitWiped(a);
        self.* = undefined;
    }
};

/// 一个稳定、独立分配的后台任务；终态与日志保留到实例退出。
const Job = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    id: []u8,
    command: []u8,
    title: ?[]u8,
    root: fs.Root,
    env: std.process.Environ.Map,
    /// Job 自己的取消令牌：不持有 root/父令牌指针，也不受其影响。
    cancel: p.Cancellation = .{},
    logs: Logs,
    term_grace_ms: u32,
    cleanup_timeout_ms: u32,
    /// 真实启动时刻（awake 单调时钟）。
    started: std.Io.Timestamp,
    duration_ms: u64 = 0,
    activity_owner: *BackgroundService,
    handed_off: bool = false,
    ui_notified: std.atomic.Value(bool) = .init(false),

    /// 启动握手：0 未决、1 成功、2 失败。由 worker 线程写入。
    launch: std.atomic.Value(u8) = .init(0),
    launched_pid: std.atomic.Value(i32) = .init(0),
    done: std.atomic.Value(bool) = .init(false),
    stop_requested: std.atomic.Value(bool) = .init(false),
    /// worker 完成时先写 outcome，再以 release 置 done；只有 acquire 读到
    /// done==true 后读取它才是安全的。
    outcome: Outcome = .{},
    future: ?std.Io.Future(Outcome) = null,

    fn publish(self: *Job, out: Outcome, started: std.Io.Timestamp) void {
        self.duration_ms = elapsedMs(self.io, started);
        self.outcome = out;
        // A completion admitted from done must see the invalidation. Conversely
        // a view that sees the new revision takes this lock in running() before
        // scanning, so it cannot cache the previous membership under that token.
        const owner = self.activity_owner;
        owner.index_mutex.lock();
        _ = owner.activity_revision.fetchAdd(1, .release);
        self.done.store(true, .release);
        owner.index_mutex.unlock();
    }

    fn destroy(self: *Job) void {
        const a = self.allocator;
        std.crypto.secureZero(u8, self.command);
        a.free(self.command);
        if (self.title) |title| {
            std.crypto.secureZero(u8, title);
            a.free(title);
        }
        a.free(self.id);
        process.deinitEnvironmentWiped(&self.env);
        self.logs.deinitWiped(a);
        self.root.deinit();
        a.destroy(self);
    }
};

fn elapsedMs(io: std.Io, since: std.Io.Timestamp) u64 {
    const ms = since.untilNow(io, .awake).toMilliseconds();
    return if (ms <= 0) 0 else @intCast(ms);
}

fn stateName(job: *Job, out: Outcome, running: bool) []const u8 {
    if (out.cleanup_failed) return "cleanup_failed";
    if (running) return if (job.launch.load(.acquire) == 0) "starting" else "running";
    if (out.exit_error != null) return "failed";
    if (job.stop_requested.load(.acquire)) return "stopped";
    return "exited";
}

/// 沙箱外的实例级后台服务管理器；只由 App 持有。
pub const BackgroundService = struct {
    /// 默认 `.{}` 空可析构（此时断言没有任何 Job）。
    deps: ?Dependencies = null,
    mutex: Spin = .{},
    /// Append only after handoff (or unconfirmed cleanup). Published pointers
    /// stay valid until close. Readers never take the process-management lock.
    index_mutex: Spin = .{},
    entries: std.ArrayList(*Job) = .empty,
    activity_revision: std.atomic.Value(u64) = .init(0),
    // Allocated once, before the first possible handoff, at a stable address.
    // Only the session owner writes rows/cached fields; producers just invalidate.
    row_storage: ?*[status.max_preview_rows]status.Job = null,
    cached: status.View = .{},
    sampled_activity: u64 = 0,
    sampled_keys: u64 = 0,
    /// Earliest registry position that might still owe the UI a notification.
    /// Protected by index_mutex; never skip a still-running handed-off job.
    completion_floor: usize = 0,
    /// close is exclusive (owner has retired all concurrent borrowers). After
    /// a partial close only joined, unconfirmed jobs remain, never running jobs.
    close_failed: bool = false,
    /// 128 位随机实例前缀（32 位小写十六进制），拒绝跨实例 ID。
    prefix: [32]u8 = undefined,
    prefix_ready: bool = false,
    next_seq: u64 = 0,
    /// 任何已观察到的 cleanup_failed 都使实例不再接受新的后台启动。
    poison: std.atomic.Value(bool) = .init(false),
    /// 仅测试使用（`builtin.is_test` 下才生效）：模拟慢启动，生产恒为 0。
    test_hold_handshake_ms: u64 = 0,

    /// 单个 Job 日志环总量上限（内存合理边界，不是任务数量配额）。
    pub fn service(self: *BackgroundService) bg.Service {
        return .{ .context = self, .start_fn = startFn, .control_fn = controlFn, .check_fn = checkFn, .command_fn = commandFn, .caption_fn = captionFn };
    }

    fn startFn(context: *anyopaque, a: std.mem.Allocator, args: bg.Start, cancel: *const p.Cancellation) anyerror!bg.Result {
        return @as(*BackgroundService, @ptrCast(@alignCast(context))).start(a, args, cancel);
    }

    fn controlFn(context: *anyopaque, a: std.mem.Allocator, query: bg.Query, cancel: *const p.Cancellation) anyerror!bg.Result {
        return @as(*BackgroundService, @ptrCast(@alignCast(context))).control(a, query, cancel);
    }

    fn checkFn(context: *anyopaque) anyerror!void {
        const self: *BackgroundService = @ptrCast(@alignCast(context));
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.unhealthy()) return error.CleanupFailed;
    }

    fn commandFn(context: *anyopaque, id: []const u8) ?status.Command {
        const self: *BackgroundService = @ptrCast(@alignCast(context));
        return self.command(id);
    }

    fn captionFn(context: *anyopaque, raw: []const u8) status.Command {
        const self: *BackgroundService = @ptrCast(@alignCast(context));
        return self.caption(raw);
    }

    // Call outside the registry lock: Journal has its own lock. Test the full
    // original before clipping, and the sanitized text as well.
    fn guardedCaption(self: *BackgroundService, raw: []const u8) ?status.Command {
        const guard = if (self.deps) |deps| deps.secret_guard else null;
        if (guard) |g| if (g.contains_fn(g.context, raw)) return null;
        const value = status.Command.from(raw);
        if (guard) |g| if (g.contains_fn(g.context, value.slice())) return null;
        return value;
    }

    const hidden = status.Command.from("[command hidden]");

    pub fn caption(self: *BackgroundService, raw: []const u8) status.Command {
        return self.guardedCaption(raw) orelse hidden;
    }

    pub fn command(self: *BackgroundService, id: []const u8) ?status.Command {
        self.mutex.lock();
        const job = self.resolve(id);
        self.mutex.unlock();
        // Jobs remain owned until deinit; callers retire borrowers first.
        return self.caption((job orelse return null).command);
    }

    /// Exclusive registry position, not a running-list offset: completion or
    /// new handoff never shifts the unread part of a page.
    pub const Running = struct {
        service_: *BackgroundService,
        before: usize,
        batch: [64]*Job = undefined,
        remaining: usize = 0,

        fn nextRaw(it: *Running) ?*Job {
            // A new page or a cached batch resumed after exclusive close is
            // exhausted, even if compaction destroyed some of its old pointers.
            if (it.service_.close_failed or it.service_.deps == null) {
                it.before = 0;
                it.remaining = 0;
                return null;
            }
            while (it.before != 0) {
                if (it.remaining == 0) {
                    it.remaining = @min(it.before, it.batch.len);
                    const s = it.service_;
                    s.index_mutex.lock();
                    @memcpy(it.batch[0..it.remaining], s.entries.items[it.before - it.remaining .. it.before]);
                    s.index_mutex.unlock();
                }
                it.remaining -= 1;
                it.before -= 1;
                const job = it.batch[it.remaining];
                if (job.handed_off and !job.done.load(.acquire)) return job;
            }
            return null;
        }

        pub fn next(it: *Running) ?status.Job {
            return it.service_.describe(it.nextRaw() orelse return null, .command);
        }
    };

    pub fn running(self: *BackgroundService, before: ?usize) Running {
        self.index_mutex.lock();
        defer self.index_mutex.unlock();
        const end = self.entries.items.len;
        return .{ .service_ = self, .before = @min(before orelse end, end) };
    }

    fn residentCaption(self: *BackgroundService, job: *const Job) status.Command {
        const safe = self.guardedCaption(job.command) orelse return hidden;
        return if (job.title) |title| self.caption(title) else status.summary(job.command, safe);
    }

    fn describe(self: *BackgroundService, job: *const Job, projection: enum { command, resident }) status.Job {
        // An innocuous title must not override a hidden command. /jobs never
        // consults the title, even when that title is itself sensitive.
        const text = if (projection == .resident) self.residentCaption(job) else self.caption(job.command);
        return .{ .id = status.Id.from(job.id), .command = text, .started_ms = @intCast(@max(0, job.started.toMilliseconds())) };
    }

    /// Owner-only sample; rows borrow stable storage until the next changed
    /// sample or exclusive close. Never move/copy a viewport on a quiet tick.
    pub fn view(self: *BackgroundService) status.View {
        const deps = self.deps orelse return .{};
        if (self.close_failed) return .{};
        const revision = self.activity_revision.load(.acquire);
        const keys: ?u64 = if (deps.secret_guard) |g| (if (g.revision) |v| v.load(.acquire) else null) else 0;
        if (keys != null and self.sampled_activity == revision and self.sampled_keys == keys.?) return self.cached;
        // Remember the generation *before* scanning. A racing completion/key
        // registration cannot be swallowed: its generation is sampled next time.
        self.sampled_activity = revision;
        self.sampled_keys = keys orelse 0;
        var it = self.running(null);
        var result: status.View = .{ .revision = self.cached.revision };
        // The /jobs cursor visits newest first. Retain only the oldest N pointers;
        // guard their full commands outside the index lock, not all running commands.
        var oldest: [status.max_preview_rows]*Job = undefined;
        var newest: ?*Job = null;
        while (it.nextRaw()) |job| {
            if (newest == null) newest = job;
            oldest[result.active_count % oldest.len] = job;
            result.active_count += 1;
        }
        var changed = self.cached.active_count != result.active_count;
        if (newest) |last| {
            const n = @min(result.active_count, oldest.len);
            const rows = self.row_storage.?[0..n];
            for (rows, 0..) |*row, i| {
                const current_row = self.describe(oldest[(result.active_count - 1 - i) % oldest.len], .resident);
                if (!changed and !std.meta.eql(row.*, current_row)) changed = true;
                row.* = current_row;
            }
            const latest = if (n == result.active_count) rows[n - 1] else self.describe(last, .resident);
            result.preview = rows;
            result.latest = latest;
            changed = changed or !std.meta.eql(self.cached.latest, result.latest);
        }
        if (changed) result.revision +%= 1;
        self.cached = result;
        return self.cached;
    }

    pub fn jobs(self: *BackgroundService, a: std.mem.Allocator) ![]status.Job {
        var it = self.running(null);
        var rows: std.ArrayList(status.Job) = .empty;
        errdefer rows.deinit(a);
        while (it.next()) |row| try rows.append(a, row);
        return rows.toOwnedSlice(a);
    }

    /// Peek is deliberately non-consuming (admission may fail). Only the
    /// instance's local UI OR SessionHost admits events, never both; repeated
    /// observers may peek the same result. take is idempotent by exact ID.
    fn firstCompletion(self: *BackgroundService) ?*Job {
        self.index_mutex.lock();
        var at = self.completion_floor;
        const end = self.entries.items.len;
        self.index_mutex.unlock();
        const original_floor = at;
        var floor = original_floor;
        defer if (floor > original_floor) {
            self.index_mutex.lock();
            self.completion_floor = @max(self.completion_floor, floor);
            self.index_mutex.unlock();
        };
        var batch: [64]*Job = undefined;
        while (at < end) {
            const n = @min(end - at, batch.len);
            self.index_mutex.lock();
            @memcpy(batch[0..n], self.entries.items[at..][0..n]);
            self.index_mutex.unlock();
            for (batch[0..n], at..) |job, index| {
                if (!job.handed_off or job.ui_notified.load(.acquire)) {
                    if (floor == index) floor += 1;
                } else if (job.done.load(.acquire)) return job;
            }
            at += n;
        }
        return null;
    }

    pub fn peekCompletion(self: *BackgroundService) ?status.Terminal {
        const job = self.firstCompletion() orelse return null;
        const out = job.outcome;
        var terminal: status.Terminal = .{
            .id = status.Id.from(job.id),
            .command = self.residentCaption(job),
            .result = .failed,
            .duration_ms = job.duration_ms,
        };
        if (out.cleanup_failed or out.unreaped_pid != null) {
            terminal.failure = .cleanup;
        } else if (out.timed_out) {
            terminal.failure = .timeout;
        } else if (out.canceled) {
            terminal.result = .canceled;
        } else if (out.exit_error != null) {
            terminal.failure = if (job.launch.load(.acquire) == 1) .io else .spawn;
        } else if (out.term) |term| switch (term) {
            .exited => |code| {
                terminal.exit_code = code;
                if (code == 0) terminal.result = .success else terminal.failure = .exit;
            },
            .signal => |sig| {
                terminal.signal = @backingInt(sig);
                terminal.failure = .signal;
            },
            else => terminal.failure = .io,
        } else {
            terminal.failure = .io;
        }
        return terminal;
    }

    pub fn takeCompletion(self: *BackgroundService, id: status.Id) void {
        self.index_mutex.lock();
        defer self.index_mutex.unlock();
        const index = self.indexOf(id.slice()) orelse return;
        const job = self.entries.items[index];
        if (job.handed_off and job.done.load(.acquire)) {
            job.ui_notified.store(true, .release);
            if (index == self.completion_floor) self.completion_floor += 1;
        }
    }

    /// 启动校验：拒绝 0 启动窗口、0 清理预算与非法命令。
    pub fn validateStart(args: bg.Start) !void {
        if (args.command.len == 0) return error.InvalidCommand;
        if (std.mem.indexOfScalar(u8, args.command, 0) != null) return error.InvalidCommand;
        if (!std.unicode.utf8ValidateSlice(args.command)) return error.InvalidCommand;
        if (args.title) |title| try bg.validateTitle(title);
        if (args.startup_timeout_ms == 0) return error.InvalidStartupTimeout;
        if (args.cleanup_timeout_ms == 0) return error.InvalidCleanupTimeout;
    }

    fn depsOrFail(self: *BackgroundService) !Dependencies {
        return self.deps orelse error.BackgroundUnavailable;
    }

    fn ensurePrefix(self: *BackgroundService, deps: Dependencies) !void {
        if (self.prefix_ready) return;
        var raw: [16]u8 = undefined;
        try deps.io.randomSecure(&raw);
        const hex = "0123456789abcdef";
        for (raw, 0..) |byte, i| {
            self.prefix[i * 2] = hex[byte >> 4];
            self.prefix[i * 2 + 1] = hex[byte & 15];
        }
        self.prefix_ready = true;
    }

    /// All entries share one prefix and a strictly increasing, unpadded
    /// decimal suffix. Length then byte order is exact numeric registration
    /// order even across failed starts (gaps) and stable close compaction.
    /// Caller holds either the management lock (all writers) or index_mutex.
    fn indexOf(self: *BackgroundService, id: []const u8) ?usize {
        var lo: usize = 0;
        var hi = self.entries.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const key = self.entries.items[mid].id;
            const order = if (key.len == id.len) std.mem.order(u8, key, id) else std.math.order(key.len, id.len);
            switch (order) {
                .lt => lo = mid + 1,
                .gt => hi = mid,
                .eq => return mid,
            }
        }
        return null;
    }

    fn resolve(self: *BackgroundService, id: []const u8) ?*Job {
        return self.entries.items[self.indexOf(id) orelse return null];
    }

    fn reserveEntry(self: *BackgroundService, a: std.mem.Allocator) !void {
        // start() serializes reservations. No reader touches this buffer until
        // it has observed a handed-off entry under index_mutex.
        if (self.row_storage == null) self.row_storage = try a.create([status.max_preview_rows]status.Job);
        self.index_mutex.lock();
        defer self.index_mutex.unlock();
        try self.entries.ensureUnusedCapacity(a, 1);
    }

    fn publishEntry(self: *BackgroundService, job: *Job) void {
        self.index_mutex.lock();
        defer self.index_mutex.unlock();
        self.entries.appendAssumeCapacity(job);
        _ = self.activity_revision.fetchAdd(1, .release);
    }

    /// 只有 done（acquire）后才有权读取 outcome；仍在运行的 Job 返回零值快照。
    fn observed(self: *BackgroundService, job: *Job) Outcome {
        if (!job.done.load(.acquire)) return .{};
        return self.join(job);
    }

    fn join(self: *BackgroundService, job: *Job) Outcome {
        var future = job.future orelse return job.outcome;
        job.future = null;
        const out = future.await(job.io);
        if (out.cleanup_failed or out.unreaped_pid != null) self.poison.store(true, .release);
        return out;
    }

    /// 异步观察到的清理失败也必须让本轮失败：扫描已完成 Job 的真实终态。
    fn unhealthy(self: *BackgroundService) bool {
        if (self.poison.load(.acquire)) return true;
        for (self.entries.items) |job| {
            if (!job.done.load(.acquire)) continue;
            const out = job.outcome;
            if (out.cleanup_failed or out.unreaped_pid != null) {
                self.poison.store(true, .release);
                return true;
            }
        }
        return false;
    }

    /// 构造 Job：内部 errdefer 只在失败时撤销已取得的资源，成功即返回单一 owner。
    fn createJob(self: *BackgroundService, deps: Dependencies, id: []u8, args: bg.Start) !*Job {
        const a = deps.allocator;
        const job = try a.create(Job);
        errdefer a.destroy(job);
        const command_bytes = try a.dupe(u8, args.command);
        errdefer {
            std.crypto.secureZero(u8, command_bytes);
            a.free(command_bytes);
        }
        const title = if (args.title) |raw| try a.dupe(u8, raw) else null;
        errdefer if (title) |bytes| {
            std.crypto.secureZero(u8, bytes);
            a.free(bytes);
        };
        var root = try deps.root.duplicate();
        errdefer root.deinit();
        var logs = Logs.init(a);
        errdefer logs.deinitWiped(a);
        job.* = .{
            .allocator = a,
            .io = deps.io,
            .id = id,
            .command = command_bytes,
            .title = title,
            .root = root,
            .env = try process.cloneEnvironment(a, deps.environment),
            .logs = logs,
            .term_grace_ms = args.term_grace_ms,
            .cleanup_timeout_ms = args.cleanup_timeout_ms,
            .started = std.Io.Clock.awake.now(deps.io),
            .activity_owner = self,
        };
        return job;
    }

    fn formatId(self: *BackgroundService, a: std.mem.Allocator) ![]u8 {
        if (self.next_seq == std.math.maxInt(u64)) return error.SequenceExhausted;
        const seq = self.next_seq;
        self.next_seq += 1;
        return std.fmt.allocPrint(a, "{s}-{d}", .{ self.prefix[0..], seq });
    }

    const Requested = enum { none, canceled, timed_out };

    /// 有界等待启动握手；取消/超时优先于握手结果判定。
    fn waitHandshake(self: *BackgroundService, job: *Job, budget_ms: u32, cancel: *const p.Cancellation) Requested {
        const io = job.io;
        const since = std.Io.Clock.awake.now(io);
        const hold: u64 = if (builtin.is_test) self.test_hold_handshake_ms else 0;
        while (true) {
            if (cancel.isRequested()) return .canceled;
            io.checkCancel() catch return .canceled;
            if (elapsedMs(io, since) >= budget_ms) return .timed_out;
            const held = elapsedMs(io, since) < hold;
            if (!held and (job.launch.load(.acquire) != 0 or job.done.load(.acquire))) return .none;
            std.Io.sleep(io, .fromMilliseconds(1), .awake) catch return .canceled;
        }
    }

    fn canceledResult(a: std.mem.Allocator, id: []const u8, reason: []const u8) !bg.Result {
        return .{
            .text = try std.fmt.allocPrint(a, "{{\"id\":\"{s}\",\"state\":\"failed\",\"reason\":\"{s}\"}}", .{ id, reason }),
            .is_error = true,
            .canceled = true,
        };
    }

    pub fn start(self: *BackgroundService, a: std.mem.Allocator, args: bg.Start, cancel: *const p.Cancellation) !bg.Result {
        self.mutex.lock();
        defer self.mutex.unlock();
        const deps = try self.depsOrFail();
        if (self.unhealthy()) return error.BackgroundUnavailable;
        try validateStart(args);
        // 预取消不 spawn，也不申请资源。
        if (cancel.isRequested()) return canceledResult(a, "none", "canceled before spawn");
        deps.io.checkCancel() catch return canceledResult(a, "none", "canceled before spawn");

        try self.ensurePrefix(deps);
        // 登记容量在分配 ID 与 spawn 前预留：容量不足时不泄漏已分配的 ID。
        try self.reserveEntry(deps.allocator);
        const id = try self.formatId(deps.allocator);
        const job = self.createJob(deps, id, args) catch |e| {
            deps.allocator.free(id);
            return e;
        };
        // 创建成功前 Job 的唯一 owner 是这个 defer；worker 起来后由 Job 自己拥有。
        var worker_started = false;
        defer if (!worker_started) job.destroy();

        var receipt: ?[]u8 = try std.fmt.allocPrint(a, "{{\"id\":\"{s}\",\"state\":\"started\"}}", .{id});
        defer if (receipt) |text| a.free(text);
        job.future = try std.Io.concurrent(deps.io, worker, .{job});
        worker_started = true;

        const reason = self.waitHandshake(job, args.startup_timeout_ms, cancel);
        // 交接前的最后检查：握手成功也可能刚收到取消。
        const launched = job.launch.load(.acquire) == 1;
        var caller_canceled = reason == .canceled;
        if (reason == .none and launched) {
            if (cancel.isRequested()) caller_canceled = true;
            deps.io.checkCancel() catch {
                caller_canceled = true;
            };
        }

        if (reason != .none or !launched or caller_canceled) {
            job.cancel.cancel();
            const out = self.join(job);
            if (out.cleanup_failed or out.unreaped_pid != null) {
                self.publishEntry(job);
                // 原地保留完整 Job（含 owned/unreaped PID），实例不再接受新启动。
                self.poison.store(true, .release);
                // 已知 cleanup_failed：状态编码失败也必须升级为该错误，不让 OOM 覆盖。
                const text = statusText(a, job.io, job, out) catch return error.CleanupFailed;
                return .{
                    .text = text,
                    .is_error = true,
                    .cleanup_failed = true,
                    .launched = job.launch.load(.acquire) == 1,
                    .canceled = caller_canceled,
                };
            }
            // Never published: even if encoding fails we still release it.
            defer job.destroy();
            const failure_text = try std.fmt.allocPrint(a, "{{\"id\":\"{s}\",\"state\":\"failed\",\"reason\":\"{s}\"}}", .{
                job.id,
                if (caller_canceled) "canceled before handoff" else if (reason == .timed_out) "startup timed out" else "startup failed",
            });
            return .{ .text = failure_text, .is_error = true, .launched = job.launch.load(.acquire) == 1, .canceled = caller_canceled };
        }

        job.handed_off = true;
        self.publishEntry(job);
        const text = receipt.?;
        receipt = null;
        return .{ .text = text, .launched = true };
    }

    pub fn control(self: *BackgroundService, a: std.mem.Allocator, query: bg.Query, cancel: *const p.Cancellation) !bg.Result {
        self.mutex.lock();
        defer self.mutex.unlock();
        _ = try self.depsOrFail();
        bg.validateQuery(query) catch return bg.Result.failed(try invalidArguments(a));
        switch (query.action) {
            .list => return .{ .text = try self.listText(a, query, cancel), .canceled = cancel.isRequested() },
            .status => {
                const job = self.resolve(query.id.?) orelse return try unknownId(a, query.id.?);
                const out = self.observed(job);
                // 已知 cleanup_failed：状态编码失败升级为该错误，不让 OOM 覆盖。
                const text = statusText(a, job.io, job, out) catch |e|
                    return if (out.cleanup_failed or out.unreaped_pid != null) error.CleanupFailed else e;
                return .{ .text = text, .cleanup_failed = out.cleanup_failed };
            },
            .logs => {
                const job = self.resolve(query.id.?) orelse return try unknownId(a, query.id.?);
                return logsResult(a, job, query);
            },
            .stop => {
                const job = self.resolve(query.id.?) orelse return try unknownId(a, query.id.?);
                // 先收取已自然结束的 Job 终态，避免 stop 把保留终态改写成 stopped。
                var out = self.observed(job);
                // 重复 stop 只查询保留记录：future 已消费后不再发信号。
                if (job.future != null) {
                    job.stop_requested.store(true, .release);
                    job.cancel.cancel();
                    out = self.join(job);
                }
                const text = statusText(a, job.io, job, out) catch |e|
                    return if (out.cleanup_failed or out.unreaped_pid != null) error.CleanupFailed else e;
                return .{ .text = text, .cleanup_failed = out.cleanup_failed };
            },
        }
    }

    fn invalidArguments(a: std.mem.Allocator) ![]const u8 {
        return a.dupe(u8, "{\"error\":\"invalid background arguments\"}");
    }

    /// 未知 ID 的结果文本同样由调用方分配器拥有，OOM 必须向上传播。
    fn unknownId(a: std.mem.Allocator, id: []const u8) !bg.Result {
        return .{
            .text = try std.fmt.allocPrint(a, "{{\"error\":\"unknown background id\",\"id\":\"{s}\"}}", .{id}),
            .is_error = true,
        };
    }

    fn listText(self: *BackgroundService, a: std.mem.Allocator, query: bg.Query, cancel: *const p.Cancellation) ![]const u8 {
        const io = self.deps.?.io;
        const after = query.after orelse 0;
        const limit: u64 = bg.pageLimit(query);
        const total: u64 = self.entries.items.len;
        const first: usize = @intCast(@min(after, total));

        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        const w = &out.writer;
        try w.print("{{\"action\":\"list\",\"total\":{d},\"after\":{d},\"services\":[", .{ total, after });
        var listed: u64 = 0;
        var i = first;
        while (i < self.entries.items.len and listed < limit) : (i += 1) {
            if (cancel.isRequested()) break;
            io.checkCancel() catch break;
            const job = self.entries.items[i];
            const out_state = self.observed(job);
            if (listed != 0) try w.writeByte(',');
            try writeJobObject(w, io, job, out_state);
            listed += 1;
        }
        const next = @min(after +| listed, total);
        try w.print("],\"next\":{d},\"has_more\":{s}}}", .{ next, if (next < total) "true" else "false" });
        return out.toOwnedSlice() catch return error.WriteFailed;
    }

    /// 每路的 total_bytes/available_from/游标都来自同一临界区快照。
    fn logsResult(a: std.mem.Allocator, job: *Job, query: bg.Query) !bg.Result {
        const budget = bg.logBudget(query);
        const out_offset = query.stdout_offset orelse 0;
        const err_offset = query.stderr_offset orelse 0;
        const totals = job.logs.totals();
        const out_budget: usize = @intCast(@min(budget / 2 + budget % 2, totals[0] - @min(totals[0], out_offset)));
        const err_budget: usize = @intCast(@min(budget / 2, totals[1] - @min(totals[1], err_offset)));
        const raw_out = try a.alloc(u8, out_budget);
        defer a.free(raw_out);
        const raw_err = try a.alloc(u8, err_budget);
        defer a.free(raw_err);
        const out_read = job.logs.read(0, out_offset, raw_out[0..out_budget]);
        const err_read = job.logs.read(1, err_offset, raw_err[0..err_budget]);
        if (out_offset > out_read.total_bytes or err_offset > err_read.total_bytes)
            return .{ .text = try std.fmt.allocPrint(a, "{{\"error\":\"invalid log offset\",\"id\":\"{s}\"}}", .{job.id}), .is_error = true };

        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        const w = &out.writer;
        try w.print("{{\"action\":\"logs\",\"id\":", .{});
        try writeString(w, job.id);
        try w.print(",\"budget\":{d},\"stdout\":", .{budget});
        try writeStreamLog(w, a, out_read, raw_out[0..out_read.len]);
        try w.print(",\"stderr\":", .{});
        try writeStreamLog(w, a, err_read, raw_err[0..err_read.len]);
        const truncated = out_read.lost != 0 or err_read.lost != 0 or
            out_read.end < out_read.total_bytes or err_read.end < err_read.total_bytes;
        try w.print(",\"truncated\":{s}}}", .{if (truncated) "true" else "false"});
        return .{ .text = out.toOwnedSlice() catch return error.WriteFailed, .truncated = truncated };
    }

    /// 退出：先对所有 Job 请求取消，再统一 join。无法确认收敛时保留完整 Job
    /// （含 owned/unreaped PID），返回 error.CleanupUnconfirmed，由调用方报告并
    /// 决定退出码；这里不得 abort 整个进程（会把整个测试二进制一起带走）。
    pub fn close(self: *BackgroundService) !void {
        const deps = self.deps orelse {
            std.debug.assert(self.entries.items.len == 0);
            self.* = .{};
            return;
        };
        for (self.entries.items) |job| job.cancel.cancel();
        // Exclusive shutdown: no producer/reader may overlap destruction. Keep
        // only unconfirmed owners, in original ID order, without allocating.
        var kept: usize = 0;
        for (self.entries.items) |job| {
            const out = self.join(job);
            if (out.cleanup_failed or out.unreaped_pid != null) {
                self.entries.items[kept] = job;
                kept += 1;
            } else job.destroy();
        }
        self.entries.items.len = kept;
        if (kept != 0) {
            self.close_failed = true;
            self.poison.store(true, .release);
            self.completion_floor = 0;
            std.debug.print("thin: background cleanup unconfirmed for {s}; owned children were not released\n", .{self.entries.items[0].id});
            return error.CleanupUnconfirmed;
        }
        self.entries.deinit(deps.allocator);
        if (self.row_storage) |rows| deps.allocator.destroy(rows);
        self.* = .{};
    }

    /// defer/teardown 用的收尾：close() 已经打印具体 Job；这里只保证不发生 panic。
    /// 需要错误语义的调用方（例如 SessionHost.shutdown）应使用 close()。
    pub fn deinit(self: *BackgroundService) void {
        self.close() catch {};
    }
};

/// worker 线程：只通过 Job 自己的 token/root/env/log 运行；无命令 deadline。
fn worker(job: *Job) Outcome {
    const execution_started = std.Io.Clock.awake.now(job.io);
    const options: process.Options = .{
        .timeout_ms = null,
        .output_bytes = 0,
        .term_grace_ms = job.term_grace_ms,
        .cleanup_timeout_ms = job.cleanup_timeout_ms,
        .cwd_dir = job.root.dir,
        .stdout_sink = .{ .context = job, .write_fn = stdoutSink },
        .stderr_sink = .{ .context = job, .write_fn = stderrSink },
        // Log sinks are passive bounded appends: keep draining TERM cleanup.
        .continue_sinks_on_cancel = true,
        .on_launch = .{ .context = job, .notify_fn = launchNotify },
    };
    const result = process.run(job.allocator, job.io, job.root.path, job.command, &job.env, options, &job.cancel) catch |e| {
        // process.run 只在 fork 前失败或清理已成功后才返回错误：如实记录，不伪造 cleanup_failed。
        const out: Outcome = .{ .exit_error = e };
        job.publish(out, execution_started);
        return out;
    };
    const out = result.finishJob(job.allocator);
    job.publish(out, execution_started);
    return out;
}

fn stdoutSink(context: *anyopaque, bytes: []const u8) anyerror!void {
    const job: *Job = @ptrCast(@alignCast(context));
    try job.logs.append(0, bytes);
}

fn stderrSink(context: *anyopaque, bytes: []const u8) anyerror!void {
    const job: *Job = @ptrCast(@alignCast(context));
    try job.logs.append(1, bytes);
}

/// 只有 exec 成功且确认进程组归属，才算可交接的启动。
fn launchNotify(context: *anyopaque, notice: process.LaunchNotice) void {
    const job: *Job = @ptrCast(@alignCast(context));
    job.launched_pid.store(@intCast(notice.pid), .release);
    job.launch.store(if (notice.launched and notice.group_owned) 1 else 2, .release);
}

fn writeString(w: *std.Io.Writer, text: []const u8) !void {
    try std.json.Stringify.value(text, .{}, w);
}

fn writeStreamLog(w: *std.Io.Writer, a: std.mem.Allocator, read: Ring.Read, raw: []const u8) !void {
    const text = try process.renderSafeText(a, raw);
    defer a.free(text);
    try w.print("{{\"offset\":{d},\"next_offset\":{d},\"available_from\":{d},\"total_bytes\":{d},\"lost_bytes\":{d},\"text\":", .{
        read.start, read.end, read.available_from, read.total_bytes, read.lost,
    });
    try writeString(w, text);
    try w.writeAll("}");
}

fn writeJobObject(w: *std.Io.Writer, io: std.Io, job: *Job, out: Outcome) !void {
    // observed() 完成时已 join 并把 future 置空，这里不再二次读 done，避免快照错位。
    const running = job.future != null;
    const totals = job.logs.totals();
    try w.writeAll("{\"id\":");
    try writeString(w, job.id);
    try w.print(",\"state\":\"{s}\"", .{stateName(job, out, running)});
    try w.print(",\"pid\":{d}", .{job.launched_pid.load(.acquire)});
    try w.print(",\"started_ms\":{d},\"elapsed_ms\":{d}", .{
        job.started.toMilliseconds(), if (running) elapsedMs(io, job.started) else job.duration_ms,
    });
    if (out.term) |term| switch (term) {
        .exited => |code| try w.print(",\"exit_code\":{d}", .{code}),
        .signal => |sig| {
            try w.print(",\"signal\":{d}", .{@backingInt(sig)});
            if (process.signalName(sig)) |name| try w.print(",\"signal_name\":\"{s}\"", .{name});
        },
        .stopped => |sig| try w.print(",\"stopped_signal\":{d}", .{sig}),
        .unknown => |code| try w.print(",\"unknown_status\":{d}", .{code}),
    };
    if (out.unreaped_pid) |pid| try w.print(",\"unreaped_pid\":{d}", .{pid});
    try w.print(",\"canceled\":{s},\"timed_out\":{s},\"cleanup_failed\":{s}", .{
        if (out.canceled) "true" else "false",
        if (out.timed_out) "true" else "false",
        if (out.cleanup_failed) "true" else "false",
    });
    if (out.exit_error) |err| try w.print(",\"error\":\"{s}\"", .{@errorName(err)});
    try w.print(",\"stdout_bytes\":{d},\"stderr_bytes\":{d}}}", .{ totals[0], totals[1] });
}

fn statusText(a: std.mem.Allocator, io: std.Io, job: *Job, out: Outcome) ![]const u8 {
    var out_writer: std.Io.Writer.Allocating = .init(a);
    defer out_writer.deinit();
    const w = &out_writer.writer;
    try w.print("{{\"action\":\"status\",\"service\":", .{});
    try writeJobObject(w, io, job, out);
    try w.writeAll("}");
    return out_writer.toOwnedSlice() catch return error.WriteFailed;
}
