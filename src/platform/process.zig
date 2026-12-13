//! 子进程执行器（Linux/Darwin + libc）：通过 /bin/bash -c 运行脚本，按需捕获 stdout/stderr，
//! 并以进程组为单位做 TERM -> KILL 的有界清理，保证取消或超时后不遗留后台进程。

const std = @import("std");
const p = @import("../core/protocol.zig");
const spawn = @import("spawn.zig");
// libc 与 Linux 系统调用接口。
const c = std.c;
const linux = std.os.linux;
const builtin = @import("builtin");
const darwin = @import("process_darwin.zig");

// 查询 pid 所属进程组；用于判断子进程是否为自己进程组的组长。
extern "c" fn getpgid(pid: c.pid_t) c.pid_t;

/// Signal numbers vary by target. Unnamed values retain just their number.
pub fn signalName(sig: std.posix.SIG) ?[]const u8 {
    inline for (@typeInfo(std.posix.SIG).@"enum".field_names) |name| {
        if (sig == @field(std.posix.SIG, name)) return "SIG" ++ name;
    }
    return null;
}

/// Borrowed synchronous stdout consumer, called on the run thread with the
/// current drain chunk (valid only until write_fn returns). No reader is spawned.
/// output_bytes bounds retained output, not sink traffic. Keep callbacks bounded
/// so run can continue checking cancellation/deadlines; do not re-enter run.
pub const OutputSink = struct {
    context: *anyopaque,
    write_fn: *const fn (*anyopaque, []const u8) anyerror!void,
};

/// 已验证启动握手的通知内容：`launched` 为 true 表示 exec 成功且进程组归本模块所有。
pub const LaunchNotice = struct {
    /// Zero only for a synchronous Darwin spawn failure (no child ownership).
    pid: c.pid_t,
    /// exec 成功（Linux CLOEXEC 握手 / Darwin posix_spawn）；false 表示启动失败。
    launched: bool,
    /// 子进程确为自己进程组的组长，可用 -pid 对整组发信号。
    group_owned: bool,
};

/// Borrowed, non-allocating launch notification.
pub const LaunchNotify = struct {
    context: *anyopaque,
    notify_fn: *const fn (*anyopaque, LaunchNotice) void,
};

/// Passive bounded copy of raw foreground output, in addition to the usual
/// preview. Its receiver cannot fail a command or change pipe draining.
pub const OutputTap = struct {
    context: *anyopaque,
    append_fn: *const fn (*anyopaque, bool, []const u8) void, // true for stderr
};

/// 子进程运行参数（超时、输出预算、清理时间预算）。
pub const Options = struct {
    /// 命令 deadline；null 仅关闭此 deadline，取消和有界清理始终有效。
    timeout_ms: ?u32 = 300000,
    /// Persistent session workers keep both pipes open while idle. Pipe
    /// readiness wakes poll immediately. Bound cancellation checks to 20 ms.
    session_worker: bool = false,
    /// null captures both streams completely; a finite shared budget retains
    /// head/tail, and zero discards capture while still draining both pipes.
    output_bytes: ?usize = null,
    output_tap: ?OutputTap = null,
    /// Raw incremental stdout. With a sink stdout is
    /// counted/drained but never retained; Result.stdout is empty. stderr keeps
    /// its usual half of output_bytes. First callback error stops delivery and
    /// triggers bounded cleanup before returning that error; cleanup_failed takes
    /// precedence and is reported in Result.
    stdout_sink: ?OutputSink = null,
    /// Raw incremental stderr, independent of captured stderr. With a sink
    /// stderr is counted/drained but never retained; Result.stderr is empty and
    /// no stderr capture buffer is allocated. Same failure/cancellation rules as
    /// stdout_sink; after cleanup both sinks are checked (stdout first).
    stderr_sink: ?OutputSink = null,
    /// Internal, for passive bounded log collectors only (background jobs).
    /// Cancellation still triggers bounded TERM/KILL cleanup, but cleanup output
    /// keeps reaching the sinks instead of being dropped, so the collector's raw
    /// totals stay truthful.
    /// Only valid when both callbacks are non-blocking passive appends that cannot
    /// observe or act on cancellation. Otherwise no bytes are delivered once
    /// cancellation begins. A callback error always stops delivery.
    continue_sinks_on_cancel: bool = false,
    /// Bounded launch-handshake notification, delivered at most once, on the run
    /// thread, as soon as the exec handshake resolves and before the next drain
    /// batch. The callback must not allocate unboundedly, block, or re-enter run.
    on_launch: ?LaunchNotify = null,
    /// 发送 TERM 后的宽限时间（毫秒），到期升级为 KILL。
    term_grace_ms: u32 = 1000,
    /// 清理阶段的总时间预算（毫秒），耗尽后报告 cleanup_failed。
    cleanup_timeout_ms: u32 = 5000,
    /// Anchor command cwd to the opened startup directory, not a replaceable path.
    cwd_dir: ?std.Io.Dir = null,
    /// Borrowed until run returns; consumed from its current, shared offset.
    /// null keeps stdin connected to /dev/null.
    stdin_file: ?std.Io.File = null,
    /// Borrow open FDs > 2 until run returns; preserve descriptor numbers and
    /// parent flags/ownership. Darwin exec allowlist (besides stdio). Pass only
    /// the dedicated owner-lifetime READ end to a worker, never its writer.
    inherited_fds: []const c.fd_t = &.{},
};

/// Isolated child environment. Wipe completed entries also if cloning stops partway.
pub fn cloneEnvironment(a: std.mem.Allocator, source: *const std.process.Environ.Map) !std.process.Environ.Map {
    var owned = std.process.Environ.Map.init(a);
    errdefer deinitEnvironmentWiped(&owned);
    var it = source.iterator();
    while (it.next()) |entry| try owned.put(entry.key_ptr.*, entry.value_ptr.*);
    return owned;
}

pub fn deinitEnvironmentWiped(env: *std.process.Environ.Map) void {
    var it = env.iterator();
    while (it.next()) |entry| {
        std.crypto.secureZero(u8, @constCast(entry.key_ptr.*));
        std.crypto.secureZero(u8, @constCast(entry.value_ptr.*));
    }
    env.deinit();
}

/// Scalar-only result published across worker threads; no borrowed output.
pub const JobOutcome = struct {
    term: ?std.process.Child.Term = null,
    cleanup_failed: bool = false,
    canceled: bool = false,
    timed_out: bool = false,
    truncated: bool = false,
    unreaped_pid: ?c.pid_t = null,
    exit_error: ?anyerror = null,
    stdout_bytes: u64 = 0,
    stderr_bytes: u64 = 0,
};

/// 运行结果。stdout/stderr 捕获为安全文本，由调用方释放。
pub const Result = struct {
    /// stdout（按预算截断）。
    /// stdout_sink 非空时始终为空，原始字节只交给 callback。
    stdout: []const u8,
    /// stderr，采用与 stdout 相同的输出模式。
    stderr: []const u8,
    /// 原始 stdout 字节总数（截断前）。
    stdout_bytes: u64,
    /// 原始 stderr 字节总数（截断前）。
    stderr_bytes: u64,
    /// 输出被截断、未读到 EOF，或清理失败时为 true。
    truncated: bool,
    /// 子进程退出状态；为 null 表示未能回收或未正常结束。
    term: ?std.process.Child.Term = null,
    /// 因超时而终止。
    timed_out: bool = false,
    /// 因取消（调用方取消或 Io 取消）而终止。
    canceled: bool = false,
    /// 清理未能确认成功（进程可能仍存活或未回收）；调用方不得将其视为成功终止。
    cleanup_failed: bool = false,
    /// Still-owned direct child, for diagnostics/reaping only; never signal a
    /// cached PID after this module has reaped it. Null if ownership was lost.
    unreaped_pid: ?c.pid_t = null,

    /// Consume the owned output buffers after draining; keep exact process facts.
    pub fn finishJob(self: Result, a: std.mem.Allocator) JobOutcome {
        a.free(self.stdout);
        a.free(self.stderr);
        return .{ .term = self.term, .cleanup_failed = self.cleanup_failed, .canceled = self.canceled, .timed_out = self.timed_out, .truncated = self.truncated, .unreaped_pid = self.unreaped_pid, .stdout_bytes = self.stdout_bytes, .stderr_bytes = self.stderr_bytes };
    }
};

// Keep raw prefix + rolling suffix. Preserve valid UTF-8, newlines and tabs;
// escape invalid bytes, terminal controls and directional-format controls.
// Sanitization is performed after draining, so split UTF-8 reads are harmless.
// Rendered head/marker/tail together fit the configured byte budget.
// 中文：渲染后的 head + 省略标记 + tail 合计不超过配置的字节预算。
/// 有界捕获器：前半缓冲保存输出前缀（head），后半作为环形缓冲保存最近输出（tail）。
const Capture = struct {
    /// 固定容量缓冲区，由调用方分配。
    data: []u8,
    allocator: std.mem.Allocator = undefined,
    unlimited: bool = false,
    dynamic: std.ArrayList(u8) = .empty,
    /// 收到的原始字节总数（饱和累加），用于统计真实输出量。
    total: u64 = 0,
    /// tail 环形缓冲的下一个写入位置。
    tail_next: usize = 0,
    /// tail 中当前有效字节数，最大为 tail 容量。
    tail_len: usize = 0,
    /// 对应管道是否已读到 EOF。
    eof: bool = false,
    /// 输出是否因超预算或中间字节被丢弃而需要省略。
    omitted: bool = false,

    /// head 区长度：data 的前半部分（向上取整）。
    fn headSize(self: Capture) usize {
        return (self.data.len + 1) / 2;
    }

    /// 追加字节：前 headSize 个原始字节进入 head；之后的字节写入 tail 环形缓冲，覆盖最旧数据。
    fn add(self: *Capture, bytes: []const u8) !void {
        if (self.unlimited) {
            try self.dynamic.appendSlice(self.allocator, bytes);
            self.total = std.math.add(u64, self.total, bytes.len) catch return error.OutputTooLarge;
            return;
        }
        const h = self.headSize();
        const tail = self.data[h..];
        for (bytes) |b| {
            // head 未满：按原始位置写入。
            if (self.total < h) {
                self.data[@intCast(self.total)] = b;
                // head 已满：写入 tail 环形区；tail_len 封顶为容量。
            } else if (tail.len != 0) {
                tail[self.tail_next] = b;
                self.tail_next = (self.tail_next + 1) % tail.len;
                self.tail_len = @min(self.tail_len + 1, tail.len);
            }
            // 饱和加，防止计数溢出。
            self.total +|= 1;
        }
    }

    /// 单个 token 的编码描述：raw 为消耗的原始字节数，width 为输出宽度，kind 为编码方式。默认值为转义，用于非法 UTF-8。
    const Token = struct { raw: usize = 1, width: usize = 4, kind: enum { plain, slash, escaped } = .escaped };
    /// 解析 bytes 开头的一个 token：决定它原样输出、反斜杠转义，还是转为 \xNN 形式。
    fn token(bytes: []const u8) Token {
        const b = bytes[0];
        // 反斜杠写成两个反斜杠，避免与转义序列混淆。
        if (b == '\\') return .{ .width = 2, .kind = .slash };
        // 普通换行、制表符与可打印 ASCII 原样保留。
        if (b == '\n' or b == '\t' or (b >= 32 and b <= 126)) return .{ .width = 1, .kind = .plain };

        // 非法首字节：按单字节转义（默认 Token）。
        const len = std.unicode.utf8ByteSequenceLength(b) catch return .{};
        if (b < 128 or bytes.len < len) return .{};
        const cp = std.unicode.utf8Decode(bytes[0..len]) catch return .{};
        // 不可见控制符、零宽字符、双向格式控制符等可能篡改终端显示，需要转义。
        const unsafe = (cp >= 0x80 and cp <= 0x9f) or cp == 0xad or cp == 0x61c or
            cp == 0x200b or cp == 0x200e or cp == 0x200f or
            (cp >= 0x2028 and cp <= 0x202e) or cp == 0x2060 or
            (cp >= 0x2066 and cp <= 0x2069) or cp == 0xfeff;
        // 不安全的多字节字符整体转义，每个字节输出为 \xNN（宽度为 len*4）。
        return .{ .raw = len, .width = if (unsafe) @as(usize, len) * 4 else len, .kind = if (unsafe) .escaped else .plain };
    }

    /// 按 token 类型把 bytes 编码到 dst（dst 空间由调用方保证足够）。
    fn encode(dst: []u8, bytes: []const u8, t: Token) void {
        switch (t.kind) {
            .plain => @memcpy(dst[0..t.width], bytes[0..t.raw]),
            .slash => @memcpy(dst[0..2], "\\\\"),
            .escaped => {
                const hex = "0123456789abcdef";
                for (bytes[0..t.raw], 0..) |b, i| {
                    const out = dst[i * 4 ..][0..4];
                    @memcpy(out[0..2], "\\x");
                    out[2] = hex[b >> 4];
                    out[3] = hex[b & 15];
                }
            },
        }
    }

    /// 尽量把 bytes 完整编码进 dst，返回已使用宽度。放不下的 token 整体停止，不切断转义序列或 UTF-8 字符。
    fn encodeSlice(dst: []u8, bytes: []const u8) usize {
        var offset: usize = 0;
        var used: usize = 0;
        while (offset < bytes.len) {
            const t = token(bytes[offset..]);
            if (used + t.width > dst.len) break;
            encode(dst[used..], bytes[offset..], t);
            offset += t.raw;
            used += t.width;
        }
        return used;
    }

    /// 从末尾向前挑选宽度不超过 budget 的完整 token，返回起始下标，用于保留最近的输出。
    fn suffixStart(bytes: []const u8, budget: usize) usize {
        var end = bytes.len;
        var used: usize = 0;
        while (end > 0) {
            var start = end - 1;
            // 回退跳过 UTF-8 续字节（10xxxxxx），找到字符起点，最多回退 4 字节。
            while (start > 0 and bytes[start] & 0xc0 == 0x80 and end - start < 4) start -= 1;
            var t = token(bytes[start..end]);
            // 若从字符起点解析的长度不一致，说明字符被切断，退回单字节处理。
            if (t.raw != end - start) {
                start = end - 1;
                t = token(bytes[start..end]);
            }
            if (used + t.width > budget) break;
            used += t.width;
            end = start;
        }
        return end;
    }

    /// 生成最终输出：未省略时编码全部保留内容；超预算或有丢弃时编码为 head + "[...]" + tail。返回值由 allocator 分配。
    fn render(self: *Capture, allocator: std.mem.Allocator) ![]const u8 {
        if (self.unlimited) return renderSafeText(allocator, self.dynamic.items);
        const h = self.headSize();
        const head_len: usize = @intCast(@min(self.total, h));
        const tail = self.data[h..][0..self.tail_len];
        // tail 环形缓冲已满时，把最旧字节旋转到开头，使 tail 按时间顺序排列。
        if (tail.len != 0 and self.tail_len == self.data.len - h) std.mem.rotate(u8, tail, self.tail_next);
        const kept = self.data[0 .. head_len + self.tail_len];

        var encoded: usize = 0;
        var offset: usize = 0;
        while (offset < kept.len) {
            const t = token(kept[offset..]);
            encoded += t.width;
            offset += t.raw;
        }
        // 原始字节数超过缓冲容量，说明中间有被丢弃的区间。
        const dropped_raw = self.total > self.data.len;
        // 有丢弃，或编码后超预算，都需要省略标记。
        self.omitted = dropped_raw or encoded > self.data.len;

        const dst = try allocator.alloc(u8, self.data.len);
        defer allocator.free(dst);

        var n: usize = 0;
        if (!self.omitted) {
            n = encodeSlice(dst, kept);
        } else {
            const marker = "\n[...]\n";
            // 预算极小，连完整标记都放不下时，只返回标记的前缀。
            if (dst.len < marker.len) return allocator.dupe(u8, marker[0..dst.len]);
            // 扣除标记后的预算平分：左侧为 head，右侧为 tail。
            const left = (dst.len - marker.len + 1) / 2;
            // Never decode a UTF-8 sequence across an omitted raw interval.
            const prefix = if (dropped_raw) kept[0..head_len] else kept;
            const suffix = if (dropped_raw) tail else kept;
            n = encodeSlice(dst[0..left], prefix);
            @memcpy(dst[n..][0..marker.len], marker);
            n += marker.len;
            // 尾部从完整字符边界开始，保证输出仍是合法 UTF-8。
            const start = suffixStart(suffix, dst.len - n);
            n += encodeSlice(dst[n..], suffix[start..]);
        }
        return allocator.dupe(u8, dst[0..n]);
    }
};

/// 与子进程输出完全相同规则（非法 UTF-8、终端控制、方向控制、反斜杠）的
/// 安全文本宽度，用于给任意已截断的原始字节分配恰好足够的输出空间。
pub fn safeTextWidth(bytes: []const u8) usize {
    var offset: usize = 0;
    var width: usize = 0;
    while (offset < bytes.len) {
        const t = Capture.token(bytes[offset..]);
        offset += t.raw;
        width += t.width;
    }
    return width;
}

/// 用与 `Capture.render` 相同的转义规则编码一段原始字节，返回 allocator 分配的文本。
/// 不截断输入；调用方负责先按预算切分（见 `safeTextFit`）。
pub fn renderSafeText(allocator: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    var width: usize = 0;
    var pos: usize = 0;
    while (pos < bytes.len) {
        const t = Capture.token(bytes[pos..]);
        width = std.math.add(usize, width, t.width) catch return error.OutputTooLarge;
        pos += t.raw;
    }
    const dst = try allocator.alloc(u8, width);
    errdefer allocator.free(dst);
    var offset: usize = 0;
    var used: usize = 0;
    while (offset < bytes.len) {
        const t = Capture.token(bytes[offset..]);
        Capture.encode(dst[used..], bytes[offset..], t);
        offset += t.raw;
        used += t.width;
    }
    return dst[0..used];
}

/// 能完整编码进 `budget` 字节的最大原始前缀（不切断 UTF-8 字符或转义序列）。
pub const TextFit = struct { raw: usize, width: usize };

pub fn safeTextFit(bytes: []const u8, budget: usize) TextFit {
    var offset: usize = 0;
    var width: usize = 0;
    while (offset < bytes.len) {
        const t = Capture.token(bytes[offset..]);
        if (width + t.width > budget) break;
        offset += t.raw;
        width += t.width;
    }
    return .{ .raw = offset, .width = width };
}

/// 将管道设为 O_NONBLOCK：无数据时 read 立即返回 EAGAIN，轮询循环不会被阻塞。
fn nonblocking(fd: c.fd_t) !void {
    const flags = c.fcntl(fd, c.F.GETFL);
    if (flags < 0) return error.PipeFlagsFailed;
    const nonblock: u32 = @bitCast(c.O{ .NONBLOCK = true });
    if (c.fcntl(fd, c.F.SETFL, flags | @as(c_int, @intCast(nonblock))) < 0)
        return error.PipeFlagsFailed;
}

// One bounded batch per stream: a hot stdout must not starve stderr, timeout,
// or cancellation. Raw nonblocking read returns 0 at EOF (Io.File would return
// error.EndOfStream). There are no pipe workers and no allocator concurrency.
// 中文：每次 drain 对每路最多读 8 批（每批 8KiB）后返回，保证 stdout 与 stderr 公平。无额外线程，因此无需同步。
// Callback failure is independent of read/cleanup failures and remains sticky.
const SinkState = struct {
    sink: OutputSink,
    io: std.Io,
    cancel: *const p.Cancellation,
    failure: ?anyerror = null,
    stopped: bool = false,
    canceled: bool = false,
    /// Bounded passive log callbacks keep receiving cleanup bytes after cancel.
    continue_on_cancel: bool = false,

    fn write(self: *SinkState, bytes: []const u8) void {
        if (self.stopped) return;
        // Check per chunk, including cancellation requested by the previous
        // callback. Never deliver later chunks while cancellation is cleaning up.
        self.io.checkCancel() catch {
            self.canceled = true;
        };
        self.canceled = self.canceled or self.cancel.isRequested();
        // Transports are silenced on cancel; passive log collectors must keep the
        // TERM/KILL cleanup bytes so their totals match the real stream.
        if (self.canceled and !self.continue_on_cancel) {
            self.stopped = true;
            return;
        }
        self.sink.write_fn(self.sink.context, bytes) catch |e| {
            self.failure = e;
            self.stopped = true;
        };
    }
};

/// Drain a bounded batch; sink mode counts without retaining stdout, including
/// after callback failure/cancellation. EOF and pipe errors keep their semantics.
fn drain(fd: c.fd_t, capture: *Capture, sink: ?*SinkState, tap: ?OutputTap, is_stderr: bool) !void {
    if (capture.eof) return;
    var buf: [8192]u8 = undefined;
    for (0..8) |_| {
        // n>0 收集数据；n==0 为 EOF（不是错误）；n<0 时按 errno 区分暂时无数据与真实错误。
        const n = c.read(fd, &buf, buf.len);
        if (n > 0) {
            const bytes = buf[0..@intCast(n)];
            if (sink) |state| {
                capture.total +|= bytes.len;
                state.write(bytes);
            } else {
                try capture.add(bytes);
                if (tap) |t| t.append_fn(t.context, is_stderr, bytes);
            }
        } else if (n == 0) {
            capture.eof = true;
            return;
        } else switch (std.posix.errno(n)) {
            .AGAIN, .INTR => return,
            else => return error.PipeReadFailed,
        }
    }
}

/// 非阻塞且不回收地检查子进程是否已退出（WNOWAIT）。返回 true 表示已退出；ECHILD 表示所有权已丢失。
fn observedExit(pid: c.pid_t) !bool {
    if (builtin.os.tag == .macos) return darwin.observedExit(pid);
    var info: linux.siginfo_t = std.mem.zeroes(linux.siginfo_t);
    const rc = linux.waitid(.PID, pid, &info, linux.W.EXITED | linux.W.NOHANG | linux.W.NOWAIT, null);
    // si_pid 非 0 表示子进程已可等待；WNOWAIT 让状态保留给之后的 waitpid 回收。
    return switch (linux.errno(rc)) {
        .SUCCESS => info.fields.common.first.piduid.pid != 0,
        .INTR => false,
        // 子进程已被他人回收，此后不得再对该 PID 发信号（它可能已被复用）。
        .CHILD => error.ChildOwnershipLost,
        else => error.WaitFailed,
    };
}

/// Linux retains its ESRCH behavior. Darwin ESRCH/EPERM never prove an empty
/// group: every actual failed signal is sticky cleanup_failed.
fn signal(pid: c.pid_t, sig: c.SIG) bool {
    const rc = c.kill(pid, sig);
    return rc == 0 or (builtin.os.tag == .linux and std.posix.errno(rc) == .SRCH);
}

fn reap(pid: c.pid_t, status: *c_int) c.pid_t {
    if (builtin.os.tag == .macos) return darwin.reap(pid, status);
    return c.waitpid(pid, status, linux.W.NOHANG);
}

// Darwin may reject kill(-pgid) for a zombie-only group. Avoid an unnecessary
// signal ONLY after an independent, complete dead-group proof. A failed
// delivery is not proof of a live group either: re-check with the remaining
// cleanup budget and report an empty group as cleaned. Failed queries stay
// fail-closed; no signal failure is ever reclassified without a complete proof.
fn signalOwned(io: std.Io, pid: c.pid_t, group_owned: bool, exited: bool, sig: c.SIG, since: std.Io.Timestamp, budget: u32) bool {
    if (builtin.os.tag == .macos and group_owned and exited) {
        // A pre-signal proof must not spend the TERM/KILL budget enumerating a
        // large or continuously forking group. The final confirmation below
        // may use the remaining full budget; this optional proof gets <=5ms.
        const age: u32 = @intCast(@min(@max(elapsed(io, since), 0), budget));
        const proof_budget = @min(budget, age +| 5);
        const alive = groupAlive(io, pid, since, proof_budget) catch true;
        if (!alive) return true;
    }
    if (signal(if (group_owned) -pid else pid, sig)) return true;
    if (builtin.os.tag == .macos and group_owned) {
        // EPERM/ESRCH on a zombie-only group is expected here. Only a complete
        // proof that no live member remains may turn this into success; a
        // deadline, short scan, or transient query error keeps the failure.
        const alive = groupAlive(io, pid, since, budget) catch return false;
        return !alive;
    }
    return false;
}

/// 自 start 起经过的毫秒数，基于 awake 时钟（不受系统挂起或时间调整影响）。
fn elapsed(io: std.Io, start: std.Io.Timestamp) i64 {
    return start.untilNow(io, .awake).toMilliseconds();
}

// Linux /proc must expose this PID namespace. Unlike kill(-pgid, 0), this
// distinguishes harmless orphan zombies from live descendants. No credentials
// or process environments are read. A failed/incomplete scan is NOT success.
// 中文：扫描失败或不完整时返回错误而不是 false，避免误判为“进程组已清空”。
/// 扫描 /proc，判断进程组 pgid 中是否仍有非僵尸进程。
fn groupAlive(io: std.Io, pgid: c.pid_t, start: std.Io.Timestamp, budget: u32) !bool {
    if (builtin.os.tag == .macos) {
        const age = elapsed(io, start);
        if (age >= budget) return error.CleanupDeadline;
        return darwin.groupAlive(pgid, budget - @as(u32, @intCast(@max(age, 0))));
    }
    const dir = c.opendir("/proc") orelse return error.ProcUnavailable;
    defer _ = c.closedir(dir);

    // 必须看到组长本身，否则 PID 命名空间可能不一致，结果不可信。
    var found_leader = false;
    while (true) {
        // 扫描同样受清理预算约束，超时即返回错误。
        if (elapsed(io, start) >= budget) return error.CleanupDeadline;
        // 清零 errno：readdir 返回 NULL 时需用 errno 区分“读完”与“出错”。
        c._errno().* = 0;
        const entry = c.readdir(dir) orelse {
            if (c._errno().* != 0) return error.ProcUnavailable;
            break;
        };
        const name = std.mem.sliceTo(&entry.name, 0);
        const pid = std.fmt.parseInt(c.pid_t, name, 10) catch continue;
        var path_buf: [64]u8 = undefined;
        const path = try std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/stat", .{pid}, 0);
        // 进程可能在 readdir 与 open 之间退出，NOENT 视为跳过。
        const fd = c.open(path, .{ .CLOEXEC = true });
        if (fd < 0) {
            if (std.posix.errno(fd) == .NOENT) continue;
            return error.ProcUnavailable;
        }
        var buf: [4096]u8 = undefined;
        const n = c.read(fd, &buf, buf.len);
        const read_errno = std.posix.errno(n);
        _ = c.close(fd);
        // 进程可能在 open 与 read 之间退出（ESRCH），跳过；其他失败视为 /proc 不可用。
        if (n <= 0) {
            // A process may disappear between readdir/open/read.
            if (n < 0 and read_errno == .SRCH) continue;
            return error.ProcUnavailable;
        }

        const stat = buf[0..@intCast(n)];

        // comm 字段可能含空格或括号，因此从最后一个 ')' 之后再解析其余字段。
        const close = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return error.BadProcStat;
        var fields = std.mem.tokenizeScalar(u8, stat[close + 1 ..], ' ');
        const state = fields.next() orelse return error.BadProcStat;
        _ = fields.next() orelse return error.BadProcStat; // ppid
        const group = try std.fmt.parseInt(c.pid_t, fields.next() orelse return error.BadProcStat, 10);

        // 记录组长是否在 /proc 中可见。
        if (pid == pgid and group == pgid) found_leader = true;

        // 只有非僵尸、非死亡进程才算存活；僵尸只占用 PID，不再产生 I/O 或子进程。
        if (group == pgid and !std.mem.eql(u8, state, "Z") and !std.mem.eql(u8, state, "X")) return true;
    }

    // 组长不可见说明命名空间不一致，结果不可信，返回错误。
    if (!found_leader) return error.ProcNamespaceMismatch;
    return false;
}

/// Linux/Darwin + libc implementation. Caller must not reap this child from another
/// thread or install SIGCHLD=SIG_IGN/SA_NOCLDWAIT. Escaped process groups are not
/// owned. Cleanup is bounded; cleanup_failed can mean an unreaped/still-live
/// child, and must not be presented as successful termination by the caller.
/// 中文：运行脚本并返回有界结果。调用方须保证不在其他线程回收该子进程，也不得设置 SIGCHLD 为忽略。
/// 逃逸出本进程组的后代不受管理。cleanup_failed 为真时，子进程可能仍存活或未被回收，不能视为成功终止。
pub fn run(allocator: std.mem.Allocator, io: std.Io, root: []const u8, script: []const u8, environ: *const std.process.Environ.Map, options: Options, cancel: *const p.Cancellation) !Result {
    return runExecutable(allocator, io, root, script, environ, options, cancel, .{});
}

// Private launch seam exercises execve failure and a stalled startup without
// replacing system binaries or changing the public shell execution contract.
const Launch = struct {
    executable: []const u8 = "/bin/bash",
    test_mode: spawn.TestMode = .none,
    test_cancel_after_fork: ?*p.Cancellation = null,
};

fn runExecutable(allocator: std.mem.Allocator, io: std.Io, root: []const u8, script: []const u8, environ: *const std.process.Environ.Map, options: Options, cancel: *const p.Cancellation, launch: Launch) !Result {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return error.UnsupportedPlatform;
    var result: Result = .{ .stdout = "", .stderr = "", .stdout_bytes = 0, .stderr_bytes = 0, .truncated = false };

    // 启动前已取消：不 spawn 任何进程，直接返回 canceled。
    if (cancel.isRequested()) {
        result.canceled = true;
        return result;
    }

    // Io 层取消同样视为未启动。
    io.checkCancel() catch {
        result.canceled = true;
        return result;
    };

    // 两路输出各占一半预算：stdout 向上取整，stderr 向下取整，合计恰为 output_bytes。
    // 有 sink 的一路不分配捕获缓冲，原始字节只交给 callback。
    var empty: [0]u8 = .{};
    var out_sink_state: ?SinkState = if (options.stdout_sink) |sink| .{
        .sink = sink,
        .io = io,
        .cancel = cancel,
        .continue_on_cancel = options.continue_sinks_on_cancel,
    } else null;
    var err_sink_state: ?SinkState = if (options.stderr_sink) |sink| .{
        .sink = sink,
        .io = io,
        .cancel = cancel,
        .continue_on_cancel = options.continue_sinks_on_cancel,
    } else null;
    const stdout_sink: ?*SinkState = if (out_sink_state) |*state| state else null;
    const stderr_sink: ?*SinkState = if (err_sink_state) |*state| state else null;
    const out_limit: usize = if (stdout_sink != null) 0 else if (options.output_bytes) |n| n / 2 + n % 2 else 0;
    const err_limit: usize = if (stderr_sink != null) 0 else if (options.output_bytes) |n| n / 2 else 0;
    var out: Capture = .{ .data = if (out_limit == 0) empty[0..] else try allocator.alloc(u8, out_limit), .allocator = allocator, .unlimited = stdout_sink == null and options.output_bytes == null };
    defer if (out_limit != 0) allocator.free(out.data);
    defer out.dynamic.deinit(allocator);
    var err: Capture = .{ .data = if (err_limit == 0) empty[0..] else try allocator.alloc(u8, err_limit), .allocator = allocator, .unlimited = stderr_sink == null and options.output_bytes == null };
    defer if (err_limit != 0) allocator.free(err.data);
    defer err.dynamic.deinit(allocator);

    // 计时起点，用于超时与清理期限（spawn 之前记录）。
    const start = std.Io.Clock.awake.now(io);
    // pgid=0：子进程成为新进程组的组长，之后可对 -pid 整组发信号。
    // Default stdin is /dev/null; private callers may supply an owned input source.
    // Linux fork 后始终转交 PID；Darwin posix_spawn 失败不产生可转交的子 PID。
    const child = spawn.startWithFds(allocator, root, options.cwd_dir, launch.executable, script, environ, launch.test_mode, options.stdin_file, options.inherited_fds) catch |e| {
        // posix_spawn can fail synchronously without creating/transferring a
        // child. A failed launch still notifies once, with no owned PID/group.
        if (builtin.os.tag == .macos) {
            if (options.on_launch) |notify| notify.notify_fn(notify.context, .{ .pid = 0, .launched = false, .group_owned = false });
        }
        return e;
    };

    // Never call Child.wait/kill: canceled wait can erase ownership; kill uses
    // TERM and an unbounded wait. Hold the PID until the LAST group signal.
    // 中文：不要调用 Child.wait/kill：取消中的 wait 可能丢失所有权，kill 也是无界等待。这里持有 PID，直到最后一次进程组信号发出为止。
    const pid = child.pid;
    // 无论从哪个分支返回，都关闭管道读端（包括启动错误管道）。
    defer child.close();
    if (comptime @import("builtin").is_test) {
        if (launch.test_cancel_after_fork) |token| token.cancel();
    }

    // PID 0 或 1 发信号会影响整个进程组或 init 进程，必须拒绝。
    // Linux fork 在父进程中只会返回 >1 的子 PID；启动层不转交 0/-1。
    std.debug.assert(pid > 1);

    // 仅当子进程确为自己进程组的组长时，才能安全地对整组（-pid）发信号；否则只对单个 PID 发信号，并视为清理未验证。
    const group_owned = getpgid(pid) == pid;

    // 记录首个错误；清理结束后再统一返回。
    var failure: ?anyerror = if (group_owned) null else error.UnverifiedProcessGroup;
    if (!group_owned) result.cleanup_failed = true;
    if (child.signal_restore_failed) {
        failure = error.SpawnSignalFailed;
        result.cleanup_failed = true;
    }

    var out_ready = true;
    var err_ready = true;

    // 管道设为非阻塞；设置失败则停止读取该管道，但仍继续完成清理。
    nonblocking(child.stdout) catch |e| {
        failure = e;
        out_ready = false;
    };
    nonblocking(child.stderr) catch |e| {
        failure = e;
        err_ready = false;
    };

    // 非 null 表示已进入清理阶段，并记录清理开始时刻。
    var cleaning: ?std.Io.Timestamp = null;
    var exited = false;
    var killed = false;
    // 进程组存活性检查的最近一次失败原因。只在最终清理失败时打印：子进程
    // 刚退出时 proc_listpgrppids 短暂返回 ESRCH 很常见，下一次轮询即恢复，
    // 不能把它当成故障刷屏。
    var last_check_error: ?anyerror = null;
    var last_check_errno: c_int = 0;

    // ownership=false 表示 PID 所有权已丢失（被他人回收），此后绝不再发信号。
    var ownership = true;
    var launch_status: spawn.Status = .pending;
    var launch_notified = false;

    while (true) {
        // 启动握手与输出共享同一有界循环，不在 exec 错误管道上同步等待。
        if (launch_status == .pending) {
            launch_status = spawn.status(child.exec_error) catch |e| blk: {
                if (failure == null) failure = e;
                break :blk .failed;
            };
            if (launch_status == .failed and failure == null) failure = error.SpawnFailed;
        }
        // 握手一旦有结果，最多通知一次；调用方据此完成交接，本函数继续接管清理。
        if (!launch_notified and launch_status != .pending) {
            launch_notified = true;
            if (options.on_launch) |notify| notify.notify_fn(notify.context, .{
                .pid = pid,
                // 只有 exec 确实且无早期错误（含 signal 恢复失败）才是可交接的启动。
                .launched = launch_status == .executed and failure == null,
                .group_owned = group_owned,
            });
        }
        // 每轮先排空两路管道，避免子进程因管道写满而阻塞。
        if (out_ready) drain(child.stdout, &out, stdout_sink, options.output_tap, false) catch |e| {
            if (failure == null) failure = e;
            out_ready = false;
        };
        if (err_ready) drain(child.stderr, &err, stderr_sink, options.output_tap, true) catch |e| {
            if (failure == null) failure = e;
            err_ready = false;
        };

        // 非阻塞检查退出；出错时记录，所有权丢失则停止。
        if (!exited) exited = observedExit(pid) catch |e| blk: {
            if (failure == null) failure = e;
            if (e == error.ChildOwnershipLost) ownership = false;
            break :blk false;
        };

        if (!ownership) {
            result.cleanup_failed = true;
            break; // Never signal an ID after ownership has been lost.
        }

        // 取消不立即返回，而是进入有界清理流程。
        io.checkCancel() catch {
            result.canceled = true;
        };
        result.canceled = result.canceled or cancel.isRequested();
        for ([_]?*SinkState{ stdout_sink, stderr_sink }) |maybe_state| {
            if (maybe_state) |state| result.canceled = result.canceled or state.canceled;
        }

        // 进入清理的条件：已退出（需收拾残留后代）、出错、被取消或超时。先发 TERM，请求优雅退出。
        if (cleaning == null) {
            result.timed_out = !exited and if (options.timeout_ms) |limit| elapsed(io, start) >= limit else false;
            const sink_failed = if (stdout_sink) |state| state.failure != null else false;
            const err_sink_failed = if (stderr_sink) |state| state.failure != null else false;
            if (exited or failure != null or sink_failed or err_sink_failed or result.canceled or result.timed_out) {
                cleaning = std.Io.Clock.awake.now(io);
                if (!signalOwned(io, pid, group_owned, exited, .TERM, cleaning.?, options.cleanup_timeout_ms)) result.cleanup_failed = true;
            }
        }

        // Only passive log collectors continue receiving cleanup output.
        if ((result.canceled or result.timed_out) and !options.continue_sinks_on_cancel) {
            for ([_]?*SinkState{ stdout_sink, stderr_sink }) |maybe_state| {
                if (maybe_state) |state| state.stopped = true;
            }
        }

        // 清理阶段：超过宽限期后升级为 KILL；cleanup 预算需为 KILL 预留时间。
        if (cleaning) |since| {
            const age = elapsed(io, since);
            // Reserve time after KILL even when grace exceeds cleanup budget.
            if (!killed and age >= @min(options.term_grace_ms, options.cleanup_timeout_ms / 2)) {
                if (!signalOwned(io, pid, group_owned, exited, .KILL, since, options.cleanup_timeout_ms)) result.cleanup_failed = true;
                killed = true;
            }
            // 子进程已退出且管道已 EOF（或不再读）时，检查进程组是否还有残留后代；全部消失才结束循环。
            if (exited and launch_status != .pending and group_owned and (out.eof or !out_ready) and (err.eof or !err_ready)) {
                if (groupAlive(io, pid, since, options.cleanup_timeout_ms)) |alive| {
                    last_check_error = null;
                    if (!alive) break;
                } else |check_err| {
                    // 无法确认时保守地视为仍存活，继续等待直到预算耗尽。
                    last_check_error = check_err;
                    if (comptime builtin.os.tag == .macos) last_check_errno = c._errno().*;
                }
            }
            // 清理预算耗尽：补发 KILL，报告 cleanup_failed，并放弃等待。
            if (age >= options.cleanup_timeout_ms) {
                if (!killed and !signalOwned(io, pid, group_owned, exited, .KILL, since, options.cleanup_timeout_ms)) result.cleanup_failed = true;
                result.cleanup_failed = true;
                // 只有真正放弃时才记录原因：区分"有活着的后代"和"查不清"。
                if (last_check_error) |check_err| {
                    if (comptime builtin.os.tag == .macos) {
                        std.debug.print("thin: process group {d} liveness unconfirmed ({s}, errno={d})\n", .{ pid, @errorName(check_err), last_check_errno });
                    } else {
                        std.debug.print("thin: process group {d} liveness unconfirmed ({s})\n", .{ pid, @errorName(check_err) });
                    }
                }
                break;
            }
        }

        // 已 EOF 或已停用的管道用 fd=-1 表示，poll 会忽略它。
        var fds = [_]c.pollfd{
            .{ .fd = if (out_ready and !out.eof) child.stdout else -1, .events = c.POLL.IN, .revents = 0 },
            .{ .fd = if (err_ready and !err.eof) child.stderr else -1, .events = c.POLL.IN, .revents = 0 },
            .{ .fd = if (launch_status == .pending) child.exec_error else -1, .events = c.POLL.IN, .revents = 0 },
        };

        // Bounded libc poll is deliberately not an Io cancellation point.
        // Keep the short interval for launch, ordinary tools and cleanup.
        const running_worker = options.session_worker and options.timeout_ms == null and
            launch_status == .executed and cleaning == null;
        const rc = c.poll(&fds, fds.len, if (running_worker) 20 else 5);
        if (rc < 0 and std.posix.errno(rc) != .INTR and failure == null) failure = error.PollFailed;
    }

    // No group signals below this line, including error/defer paths.
    // 中文：此行之后不再发送任何进程组信号（包括错误路径）。
    if (ownership) {
        var status: c_int = 0;
        // 非阻塞回收；EINTR 在清理预算内重试。
        var rc = reap(pid, &status);
        while (rc < 0 and std.posix.errno(rc) == .INTR and elapsed(io, cleaning.?) < options.cleanup_timeout_ms)
            rc = reap(pid, &status);
        // 回收成功：记录真实退出状态。
        if (rc == pid) {
            result.term = std.Io.Threaded.statusToTerm(@bitCast(status));
        } else {
            result.cleanup_failed = true;
            // 未能回收：rc==0 表示仍在运行，EINTR 亦然；此时保留 PID 供调用方诊断。
            if (rc == 0 or (rc < 0 and std.posix.errno(rc) != .CHILD)) result.unreaped_pid = pid;
        }
    }

    result.stdout_bytes = out.total;
    result.stderr_bytes = err.total;

    // Do not allow an allocation error while formatting output to mask a live
    // or unreaped child. This failure path performs no further allocations.
    if (result.cleanup_failed) {
        result.truncated = true;
        return result;
    }

    // 清理确认成功后，才把之前记录的 I/O 或轮询错误返回。
    // Callback failure is sticky and separate from later pipe/poll/cleanup
    // errors. Never return it before TERM/KILL/reap or mask cleanup_failed.
    // A failed dynamic capture must not be hidden by a concurrent sink error.
    if (failure) |e| if (e == error.OutOfMemory) return e;
    if (stdout_sink) |state| {
        if (state.failure) |e| return e;
    }
    if (stderr_sink) |state| {
        if (state.failure) |e| return e;
    }
    if (failure) |e| return e;

    // Sink bytes are intentionally not retained, not truncated capture bytes.
    result.stdout = if (stdout_sink != null) try allocator.dupe(u8, "") else try out.render(allocator);
    errdefer allocator.free(result.stdout);
    result.stderr = if (stderr_sink != null) try allocator.dupe(u8, "") else try err.render(allocator);

    // 发生省略或未读到 EOF，都说明输出不完整。
    result.truncated = out.omitted or err.omitted or !out.eof or !err.eof;
    return result;
}

// 双路 sink 探针：记录两路字节、调用次数与启动握手通知。

// Owned sink fixtures: the child cannot finish until its first chunk has been
// observed and acknowledged by the callback. No timing/sleep-based inference.

// 测试上下文：临时目录、根路径，以及最小环境变量映射。

// 释放测试中 run 返回的 stdout 与 stderr。

// 测试统一使用较短的超时与清理预算，加快测试速度。

// 验证退出码、工作目录、stdin 被忽略，以及环境变量过滤。

// Only inspect our own descriptors/direct children; never reap an unspecified
// PID or scan/signals unrelated processes to repair a failed launch.

// 验证两路大输出：首尾得以保留，且原始字节数精确统计。

// 验证启动前取消：即使 cwd 不存在也不会 spawn。

// 轮询等待 ready 文件出现（最多约 1 秒），用于确认子进程已启动。

// 等待子进程就绪后触发取消，用于测试运行中取消。

// 验证运行中取消会终止子进程。

// 验证超时：普通进程被 TERM 结束，忽略 TERM 的进程需要 KILL 升级。

// 验证 shell 正常退出后，仍持有管道的后台后代（包括忽略 TERM 的）也会被清理。

// 验证外层 Io 取消时仍能完成有界清理。

// 验证后代已关闭管道但仍存活时，正常退出同样会清理它们。

// 验证清理预算耗尽时明确报告失败，且测试自身负责回收子进程。

// 验证 output_bytes=0 时仍完整排空两路管道。

// 验证任意切分的 UTF-8 与换行在渲染后保持正确，且不产生终端控制序列。

// 验证 cwd_dir 锚定的目录不会跟随被替换的路径。

// 验证二进制输出被转义，且渲染结果严格不超过字节预算。
